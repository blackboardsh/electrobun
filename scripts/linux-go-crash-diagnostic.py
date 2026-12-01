#!/usr/bin/env python3
"""Run unmodified Go Kitchen under GDB and retain fatal-signal evidence."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys

source = Path(sys.argv[1]).resolve()
evidence = Path(os.environ['RUNNER_TEMP']) / 'linux-go-gdb'
evidence.mkdir(parents=True, exist_ok=True)
expected_sha = os.environ['DIAGNOSTIC_SOURCE_SHA']
actual_sha = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=source, text=True).strip()
if actual_sha != expected_sha:
    raise SystemExit(f'Source mismatch: {actual_sha}')
executables = [p for p in (source / 'kitchen/build/matrix/go-native').rglob('main') if p.is_file() and p.parent.name == 'bin']
if len(executables) != 1:
    raise SystemExit(f'Expected one built Linux Go executable, found {executables}')
executable = executables[0].resolve()
(evidence / 'executable.txt').write_text(str(executable) + '\n')
subprocess.run(['file', str(executable)], check=True)
subprocess.run(['ldd', str(executable)], check=True)
base_environment = dict(os.environ)
base_environment.update({
    'AUTO_RUN': '1',
    'ELECTROBUN_KITCHEN_MAIN_PROCESS': 'go',
    'ELECTROBUN_KITCHEN_RENDERER': 'native',
    'LD_LIBRARY_PATH': str(executable.parent) + (':' + os.environ['LD_LIBRARY_PATH'] if os.environ.get('LD_LIBRARY_PATH') else ''),
    'GOTRACEBACK': 'crash',
})
base_environment.pop('AUTO_RUN_TEST_NAME', None)
results = []
for attempt in range(1, 21):
    attempt_dir = evidence / f'attempt-{attempt:02d}'
    attempt_dir.mkdir()
    environment = dict(base_environment, DIAGNOSTIC_ATTEMPT_DIR=str(attempt_dir))
    script = attempt_dir / 'capture.gdb'
    script.write_text('''set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
set disable-randomization off
set follow-fork-mode parent
handle SIGPIPE nostop noprint pass
handle SIGURG nostop noprint pass
handle SIGSEGV stop print pass
handle SIGABRT stop print pass
python
import gdb, json, os
from pathlib import Path
root = Path(os.environ['DIAGNOSTIC_ATTEMPT_DIR'])
state = {'exit_code': None, 'exited': False, 'signals': []}
def on_exit(event):
    state['exited'] = True
    state['exit_code'] = getattr(event, 'exit_code', None)
def on_stop(event):
    if isinstance(event, gdb.SignalEvent):
        state['signals'].append(event.stop_signal)
gdb.events.exited.connect(on_exit)
gdb.events.stop.connect(on_stop)
try:
    gdb.execute('run')
    for index in range(6):
        inferior = gdb.selected_inferior()
        if not inferior.pid:
            break
        signal_name = state['signals'][-1] if state['signals'] else 'unknown-stop'
        capture = root / ('signal-%02d-%s' % (index + 1, signal_name))
        capture.mkdir(exist_ok=True)
        (capture / 'pid.txt').write_text(str(inferior.pid) + '\\n')
        for name in ['maps', 'status']:
            try:
                (capture / name).write_text(Path('/proc/%d/%s' % (inferior.pid, name)).read_text())
            except OSError as error:
                (capture / (name + '.error')).write_text(str(error))
        for name, command in [('backtrace.txt', 'thread apply all bt full'), ('libraries.txt', 'info sharedlibrary'), ('mappings.txt', 'info proc mappings'), ('registers.txt', 'info registers'), ('instructions.txt', 'x/24i $pc-32')]:
            try:
                (capture / name).write_text(gdb.execute(command, to_string=True))
            except gdb.error as error:
                (capture / name).write_text(str(error))
        if index == 0:
            try:
                gdb.execute('generate-core-file ' + str(capture / 'core'))
            except gdb.error as error:
                (capture / 'core.error').write_text(str(error))
        # Deliver the original signal to Go/WebKit. A normal exit distinguishes
        # a handled signal from the fatal native failure reported by release CI.
        gdb.execute('continue')
    if gdb.selected_inferior().pid:
        state['stopped_after_signal_limit'] = True
except gdb.error as error:
    state['gdb_error'] = str(error)
finally:
    (root / 'outcome.json').write_text(json.dumps(state, indent=2) + '\\n')
end
quit
''')
    print(f'ATTEMPT {attempt}: full unmodified Go Kitchen suite', flush=True)
    with (attempt_dir / 'gdb.log').open('w') as output:
        process = subprocess.Popen(['gdb', '-q', '-batch', '-x', str(script), '--args', str(executable)], cwd=executable.parent, env=environment, stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            process.wait(timeout=180)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
            result = {'attempt': attempt, 'timeout': True}
        else:
            outcome = attempt_dir / 'outcome.json'
            result = json.loads(outcome.read_text()) if outcome.exists() else {'missing_outcome': True, 'gdb_exit_code': process.returncode}
            result['attempt'] = attempt
    results.append(result)
    (evidence / 'summary.json').write_text(json.dumps({'source_sha': actual_sha, 'executable': str(executable), 'attempts': results}, indent=2) + '\n')
    print(json.dumps(result), flush=True)
    log = (attempt_dir / 'gdb.log').read_text(errors='replace')
    print('\n'.join(log.splitlines()[-45:]), flush=True)
    if result.get('signals') and result.get('exited') and result.get('exit_code') != 0:
        print('FATAL_SIGNAL_REPRODUCED: retained native stack, mappings, and core.', flush=True)
        raise SystemExit(1)
    if result.get('exit_code') != 0 or not result.get('exited'):
        print('UNSUCCESSFUL_DIAGNOSTIC_ATTEMPT: inspect retained log.', flush=True)
        raise SystemExit(1)
print('All 20 full Go suites passed under GDB; a non-reproduction does not explain the original crash.', flush=True)
