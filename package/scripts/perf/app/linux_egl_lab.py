"""Disposable Linux UI presenter A/B. Run from the repository root in CI."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

import linux
import studio

ROOT = Path.cwd()
KIT = ROOT / 'kit'
OUT = ROOT / 'results'
NATIVE = Path('package/src/hop/native')
RELEASE = ROOT / 'release-source'
BASE = '2f4a96395af59a530a86f173bc5895f80b59bbb6'
VERSION = '2.0.9-beta.62'
ROLES = ('baseline', 'candidate')
RUNNERS = {'releaseSmall': 'hop-ui', 'releaseFast': 'hop-ui-fast'}
SHARED = ('launcher', 'libNativeWrapper.so', 'libElectrobunCore.so', 'hop-compiler.mjs', 'spark-bundle.mjs')


def revision(path):
    return subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=path, text=True).strip()


def write(name, data):
    (OUT / name).write_text(json.dumps(data, indent=2, allow_nan=False))


def build():
    manifest = json.loads((KIT / 'native-devkit.json').read_text())
    assert revision(RELEASE) == BASE and manifest['product']['version'] == VERSION
    shaders = KIT / manifest['layout']['sdks']['zig']['root'] / 'spark-native/shaders'
    assert shaders.is_dir()
    hashes = {'base': BASE, 'head': revision(ROOT), 'shared': {f: studio.digest(KIT / f) for f in SHARED},
              'publicRunners': {f: studio.digest(KIT / f) for f in RUNNERS.values()}}
    # Use the pinned build script's own checkout, object generation and flags.
    # Stop before the first scene build. Only the two UI executables change.
    source = RELEASE / NATIVE / 'build-target.py'
    spec = importlib.util.spec_from_file_location('target', source)
    target = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(target)
    invoke = target.run
    command = {}

    class Ready(Exception):
        pass

    def prepare(*args, **kwargs):
        if args[:2] == (target.ZIG, 'build'):
            command.update(directory=kwargs['cwd'], sdk=args[4:], target=args[2])
            raise Ready
        if 'component_linux.cpp' in args:
            command['component'] = args
        invoke(*args, **kwargs)

    target.run = prepare
    sys.argv = [str(source), '--stage-devkit', str(KIT), '--ui-shaders', str(shaders),
                '--out', str(ROOT / 'build')]
    with contextlib.suppress(Ready):
        target.main()
    dest = command['directory']
    assert '-Dcomponent-ui=true' in command['sdk']
    for role in ROLES:
        tree = RELEASE if role == 'baseline' else ROOT
        presenter = tree / NATIVE / 'component_linux.cpp'
        if role == 'candidate':
            invoke(*(presenter if arg == 'component_linux.cpp' else arg for arg in command['component']))
        stage = ROOT / role
        shutil.copytree(KIT, stage)
        assert all(studio.digest(stage / f) == sha for f, sha in hashes['shared'].items())
        data = hashes[role] = {'source': studio.digest(presenter), 'object': studio.digest(dest / 'component.o'),
                               'thunder': studio.digest(dest / 'thunder.o')}
        for mode, name in RUNNERS.items():
            option = '-Dwith-worker=true' if mode == 'releaseSmall' else '-Daot=true'
            invoke(target.ZIG, 'build', command['target'], '-Doptimize=R' + mode[1:],
                   '-Dbundle-thunder=false', option, *command['sdk'], cwd=dest)
            binary = stage / name
            shutil.copy2(dest / 'zig-out/bin' / name, binary)
            with binary.open('rb') as stream:
                header = stream.read(20)
            assert header[:6] == b'\x7fELF\x02\x01'
            assert int.from_bytes(header[18:20], 'little') == {'arm64': 183, 'x64': 62}[manifest['target']['arch']]
            data[mode] = studio.digest(binary)
            print(role, mode, binary.stat().st_size, data[mode], flush=True)
    write('binaries.json', hashes)
    assert hashes['baseline']['thunder'] == hashes['candidate']['thunder']
    for key in ('source', 'object', *RUNNERS):
        assert hashes['baseline'][key] != hashes['candidate'][key], key


def measure(suite):
    assert suite in ('startup', 'input', 'probe')
    probe = suite == 'probe'
    hashes = json.loads((OUT / 'binaries.json').read_text())
    samples = 2 if probe else 8
    verify = linux.verify_child

    class PrivateRunner(linux.Runner):
        def __enter__(self):
            super().__enter__()
            assert self.env['LIBGL_ALWAYS_SOFTWARE'] == '1'
            if probe:
                # Only the negative control collects loader traces. They never
                # enter the measured comparison or leave the temporary folder.
                del self.env['LIBGL_ALWAYS_SOFTWARE']
                self.env.update(LD_DEBUG='libs', LD_DEBUG_OUTPUT=str(self.work / 'loader'))
            return self

        def run(self, app, cpu, seconds, input_ms, evidence):
            assert not cpu
            first = True

            def checked(process, pid, binary):
                nonlocal first
                stamp = verify(process, pid, binary)
                if first:
                    first = False
                    return stamp
                # Check the actual Spark child after the last timed operation.
                proc = Path('/proc') / str(pid)
                env = (proc / 'environ').read_bytes().split(b'\0')
                assert b'HOP_FORCE_CPU=0' in env and b'VK_DRIVER_FILES=/nonexistent' in env
                libgl = [item for item in env if item.startswith(b'LIBGL_ALWAYS_SOFTWARE=')]
                assert libgl == ([] if probe else [b'LIBGL_ALWAYS_SOFTWARE=1']), libgl
                evidence['libglAlwaysSoftware'] = None if probe else '1'
                evidence['mesaMappings'] = sorted({Path(line.split()[-1]).name
                    for line in (proc / 'maps').read_text().splitlines()
                    if any(k in line for k in ('libEGL_mesa', 'libgallium', 'libLLVM', 'swrast_dri'))})
                if probe:
                    trace = (self.work / f'loader.{pid}').read_text()
                    evidence['mesaProbe'] = any('calling init:' in line and 'libEGL_mesa.so' in line
                                                for line in trace.splitlines())
                return stamp

            linux.verify_child = checked
            try:
                return super().run(app, cpu, seconds, input_ms, evidence)
            finally:
                linux.verify_child = verify

    linux.Runner = PrivateRunner
    sys.argv = ['studio.py', '--devkit', 'candidate', '--baseline-devkit', 'baseline', '--mode', 'both',
                '--samples', str(samples), '--order', 'abba', '--warmups', '1',
                '--idle-seconds', '0.5']
    if suite == 'input':
        sys.argv.append('--input')
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        studio.main()
    report = json.loads(buf.getvalue())
    write(suite + '.json', report)
    assert report['requestedRenderer'] == 'auto' and report['order'] == 'abba'
    for role in ROLES:
        group = report['baseline'] if role == 'baseline' else report
        assert group['devkitVersion'] == VERSION
        for mode in RUNNERS:
            binary = group['binarySha256'][mode]
            assert binary['spark'] == hashes[role][mode]
            for name in ('libNativeWrapper.so', 'libElectrobunCore.so', 'launcher'):
                assert binary[name] == hashes['shared'][name]
            rows = [r for r in group['samples'] if r['mode'] == mode]
            assert len(rows) == samples
            for row in rows:
                e, v = row['evidence'], row['values']
                assert e['marker'] == 'Thunder CPU UI' and e['renderer'] == 'software'
                assert e['vkDriverFiles'] == '/nonexistent' and 'libglAlwaysSoftware' in e
                assert v['bitmap_submit_ms'] > 0 and v['mount_ms'] > 0
                if suite == 'input':
                    assert v['first_interactive_ms'] > 0 and len(row['inputMs']) == 20
                else:
                    assert v['rss_bytes'] >= v['pss_bytes'] > 0
                if probe:
                    assert e['mesaProbe'], e
            print(suite, role, mode, samples, rows[0]['evidence']['mesaMappings'])
    for name, stats in report['balancedDeltas'].items():
        if name.endswith(('mount_ms', 'bitmap_submit_ms', 'rss_bytes', 'pss_bytes', 'first_interactive_ms')):
            assert stats['blocks'] == samples // 2 and not stats['missingPairs']
            print(suite, name, json.dumps(stats))


if __name__ == '__main__':
    if sys.argv[1] == 'build':
        build()
    else:
        measure(sys.argv[1])
