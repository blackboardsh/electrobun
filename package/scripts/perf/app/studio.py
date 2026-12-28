#!/usr/bin/env python3
"""Measure the packaged Component Studio Spark child on desktop. See README.md."""
import argparse
from contextlib import ExitStack
import ctypes
import gzip
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import random
import re
import selectors
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time

import metal


PACKAGE = Path(__file__).resolve().parents[3]
TEMPLATE = PACKAGE.parent / "templates/spark-ui-kitchen-sink"
MODES = ("releaseSmall", "releaseFast")
SETTLE_SECONDS = 1.5
INPUT = Path(__file__).resolve().parent / "input"
EDITOR = INPUT.parent / "editor"
INPUT_SEQUENCE = list(range(1, 22))  # Initial acknowledgement plus 20 steady inputs.


def editor_document():
    # Keep the document and insertion point aligned with ui/bench.zig.
    return "".join("const entry_%d = { name: 'Electrobun', status: 'pending' };\n" % line
                   for line in range(2000))


class Usage(ctypes.Structure):
    # Darwin sys/resource.h, rusage_info_v0. CPU is in mach_absolute_time ticks.
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64) for name in (
            "user", "system", "package_wakeups", "interrupt_wakeups", "pageins",
            "wired", "resident", "footprint", "start", "exit")
    ]


class Sampler:
    def __init__(self):
        self.lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        ratio = (ctypes.c_uint32 * 2)()
        if ctypes.CDLL("/usr/lib/libSystem.B.dylib").mach_timebase_info(ctypes.byref(ratio)):
            raise RuntimeError("Cannot determine mach timebase")
        self.seconds_per_tick = ratio[0] / ratio[1] / 1e9

    def read(self, pid):
        usage = Usage()
        if self.lib.proc_pid_rusage(pid, 0, ctypes.byref(usage)):
            raise OSError(ctypes.get_errno(), "Could not sample Spark child")
        return usage

    def measure(self, pid, seconds):
        before = self.read(pid)
        start = time.monotonic()
        time.sleep(seconds)
        after = self.read(pid)
        elapsed = time.monotonic() - start
        if before.start != after.start or after.exit:
            raise RuntimeError("Spark child exited during the idle interval")
        ticks = after.user + after.system - before.user - before.system
        return {
            "cpu_percent": 100 * ticks * self.seconds_per_tick / elapsed,
            "interrupt_wakeups_per_s": (after.interrupt_wakeups - before.interrupt_wakeups) / elapsed,
            "rss_bytes": after.resident,
            "footprint_bytes": after.footprint,
        }


def install_input_driver(app, editor=False, metal_timing=False):
    # Link a test-only shim in the scratch bundle. Re-export the real wrapper
    # with a distinct install name so dyld resolves the original implementation.
    folder = app / "Contents/MacOS"
    wrapper = folder / "libNativeWrapper.dylib"
    original = wrapper.rename(folder / "PerfOriginal.dylib")
    flags = []
    if metal_timing:
        flags.extend(["-DINPUT_METAL_TIMING", "-framework", "QuartzCore"])
    if editor:
        caret = editor_document().index("const entry_1000 = ")
        flags.append(f"-DEDITOR_CARET={caret}")
    for command in (
        ["xcrun", "install_name_tool", "-id", "@loader_path/PerfOriginal.dylib", original],
        ["codesign", "--force", "--sign", "-", original],
        ["xcrun", "clang", "-O2", "-dynamiclib", "-fobjc-arc", "-framework", "AppKit",
         *flags, INPUT / "driver.m", "-install_name", "@executable_path/libNativeWrapper.dylib",
         "-Xlinker", "-reexport_library", "-Xlinker", original, "-o", wrapper],
    ):
        subprocess.run(command, check=True, stdout=sys.stderr, timeout=60)


def compile_fixture(kit, work, template, env, *, windows_hit_test=False):
    resources = work / "resources"
    resources.mkdir()
    for name in ("view.html", "style.css"):
        shutil.copyfile(template / name, resources / name)
    if template == EDITOR:
        # Opening braces introduce template expressions. Let Spark insert
        # the literal character at mount, before the first text edit.
        view = resources / "view.html"
        html = view.read_text().replace("DOCUMENT", editor_document().replace("{", "{openBrace}"))
        view.write_bytes(html.encode("utf-8"))  # Keep the caret byte offset independent of host newlines.
    entry = template / "main.ts"
    if windows_hit_test:
        # Automatic Windows kits can report mount before the first layout.
        # Record a positive hit on the actual control before its single click
        # or caret setup. Both kits share this compiled guest and its markup.
        view = resources / "view.html"
        element = {INPUT: "<button ", EDITOR: "<textarea "}[template]
        markup = view.read_text(encoding="utf-8")
        if markup.count(element) != 1:
            raise ValueError("Expected one Windows input target")
        view.write_bytes(markup.replace(element, element + "onpointermove={probeHit} ").encode())
        guest = entry.read_text(encoding="utf-8")
        entry = work / "main.ts"
        entry.write_bytes((guest + """
let probeReady = false
export function probeHit(): void {
  if (probeReady || count != 0) return
  probeReady = true
  setTitle("Spark pointer ready")
}
""").encode())
    subprocess.run(["node", kit / "hop-compiler.mjs", entry, resources / "main.wasm"],
                   check=True, stdout=sys.stderr, env=env, timeout=120)
    return resources


def bundle_sizes(app):
    """Estimate transfer sizes after timing. Never modify or execute stripped files."""
    rows = {}
    with tempfile.TemporaryDirectory(prefix="studio-strip-") as scratch:
        stripped = Path(scratch) / "binary"
        for path in sorted(app.rglob("*")):
            if not path.is_file():
                continue
            original = path.read_bytes()
            payload = original
            # Only Mach-O files in the app's executable directory. Preserve all resources.
            if path.parent == app / "Contents/MacOS" and original[:4] in (
                    bytes.fromhex("cffaedfe"), bytes.fromhex("cafebabe"), bytes.fromhex("cafebabf")):
                subprocess.run(["xcrun", "strip", "-S", "-x", "-o", stripped, path],
                               timeout=60, check=True, stdout=sys.stderr)
                payload = stripped.read_bytes()
                stripped.unlink()
            rows[path.relative_to(app).as_posix()] = {
                "bytes": len(original), "gzipBytes": len(gzip.compress(original, compresslevel=6, mtime=0)),
                "strippedBytes": len(payload),
                "strippedGzipBytes": len(gzip.compress(payload, compresslevel=6, mtime=0)),
            }
    totals = {key: sum(row[key] for row in rows.values()) for key in next(iter(rows.values()), {})}
    return {"totals": totals, "files": rows}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build(kit, work, modes, resources, workload, env, instrument, metal_timing=False, target="macos"):
    work.mkdir()
    apps = {}
    for mode in modes:
        config = work / (mode + ".json")
        config.write_text(json.dumps({
            "name": "PerfStudio", "version": "1.0.0", "identifier": "dev.electrobun.perfprobe",
            "optimize": mode, "thunder": False,
        }))
        subprocess.run(["node", kit / "spark-bundle.mjs", kit, resources, work / mode, config],
                       check=True, stdout=sys.stderr, env=env, timeout=300)
        apps[mode] = work / mode / ("PerfStudio.app" if target == "macos" else "PerfStudio")
        root = apps[mode] / "Contents" if target == "macos" else apps[mode]
        for name, expected in workload.items():
            if mode == "releaseFast" and name == "main.wasm":
                continue  # Compiled into the native guest by this devkit.
            if digest(root / "Resources" / name) != expected:
                raise RuntimeError(f"Bundler changed {name} for {mode} in {work}")
        if instrument and target == "macos":
            install_input_driver(apps[mode], instrument == EDITOR, metal_timing)
    return apps


def percentiles(name, samples):
    return {
        f"{name}_p50_ms": statistics.median(samples),
        f"{name}_p95_ms": sorted(samples)[math.ceil(0.95 * len(samples)) - 1],
    }


def ack_metrics(first_ms, input_ms):
    if len(input_ms) != len(INPUT_SEQUENCE) - 1:
        raise RuntimeError("Unexpected input sample count")
    return {"first_interactive_ms": first_ms, **percentiles("input", input_ms)}


def appkit_edit_metrics(log, replies, evidence):
    """Split the verified dispatch-to-ack times using the same nanosecond clock."""
    inserts = re.findall(rb"Studio insert (\d+) (\d+)\n", log)
    if [int(n) for n, _ in inserts] != INPUT_SEQUENCE:
        raise RuntimeError("Unexpected AppKit insertion sequence")
    before, after = [], []
    for (_, elapsed), (_, synchronous) in zip(replies, inserts):
        remaining = int(elapsed) - int(synchronous)
        if remaining < 0:
            raise RuntimeError("AppKit insertion exceeds its acknowledgement time")
        before.append(int(synchronous) / 1e6)
        after.append(remaining / 1e6)
    # The initial insertion also sets the caret. Only steady edits contribute
    # to the percentiles and follow the same indexing as editAckMs.
    evidence.update(firstInsertTextMs=before[0], firstPostInsertAckMs=after[0],
                    insertTextMs=before[1:], postInsertAckMs=after[1:])
    return {**percentiles("edit_insert_text", before[1:]), **percentiles("edit_post_insert_ack", after[1:])}


def parse_input_frames(log, pacing=None):
    if b"Thunder CPU UI" in log:
        raise RuntimeError("Metal timing unavailable after a software fallback")
    events = re.findall(rb"Studio dispatch (\d+|end) (\S+)\n", log)
    if [n for n, _ in events] != [str(i).encode() for i in INPUT_SEQUENCE] + [b"end"]:
        raise RuntimeError("Unexpected Metal dispatch sequence")
    # Exclude a partial line at the drain deadline.
    lines = log.rpartition(b"\n")[0].decode("utf-8", "replace").splitlines()
    return list(metal.input_frames(lines, [float(stamp) for _, stamp in events], pacing=pacing))


def await_mount(stream, start, cpu, timeout=20, input_ms=None, input_frames=None, pacing=None, appkit_edits=None):
    # Pipe reads can split the PID or combine multiple markers in a single read.
    log = bytearray()
    times = {}
    deadline = start + timeout
    draining = False
    with selectors.DefaultSelector() as selector:
        selector.register(stream, selectors.EVENT_READ)
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not selector.select(remaining):
                break
            data = os.read(stream.fileno(), 65536)
            stamp = (time.monotonic() - start) * 1000
            if not data:
                break
            if len(log) + len(data) > 1024 * 1024:
                raise RuntimeError("Spark launch output exceeded 1 MiB before all markers arrived")
            log.extend(data)
            if draining:
                continue
            pid = re.search(rb"Child process spawned with PID (\d+)\r?\n", log)
            if pid:
                times.setdefault("spawn_ms", stamp)
            if b"Hop ready\n" in log:
                times.setdefault("mount_ms", stamp)
            if cpu and b"Thunder CPU UI\n" in log:
                times.setdefault("bitmap_submit_ms", stamp)
            if input_ms is not None:
                if b"Studio input failed" in log or b"Studio input timeout" in log:
                    break
                replies = re.findall(rb"Studio input (\d+) (\d+)\n", log)
                if replies:
                    times.setdefault("first_interactive_ms", stamp)
                if len(replies) < len(INPUT_SEQUENCE):
                    continue
                if [int(n) for n, _ in replies] != INPUT_SEQUENCE:
                    raise RuntimeError("Unexpected input response sequence")
                input_ms[:] = [int(ns) / 1e6 for n, ns in replies[1:]]
                times.update(ack_metrics(times["first_interactive_ms"], input_ms))
                if appkit_edits is not None:
                    times.update(appkit_edit_metrics(log, replies, appkit_edits))
            if pid and "mount_ms" in times and (not cpu or "bitmap_submit_ms" in times):
                if input_frames is None:
                    return int(pid[1]), times
                if re.search(rb"Studio dispatch end \S+\n", log):
                    # Completion and presentation callbacks can lag the input
                    # stream. Keep reading without waiting on missing callbacks.
                    draining = True
                    deadline = min(deadline, time.monotonic() + 0.25)
    if draining:
        input_frames.extend(parse_input_frames(log, pacing))
        return int(pid[1]), times
    raise RuntimeError(f"Missing Spark launch markers. Last output {log[-1024:]!r}")


def stop_group(process):
    # Only our newly created launcher session, never another Spark app.
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        process.communicate(timeout=5)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.communicate(timeout=5)
        raise RuntimeError("Spark failed to stop on SIGTERM")


def run(app, sampler, cpu, seconds, input_ms=None, input_frames=None, pacing=None, appkit_edits=None):
    env = dict(os.environ, HOP_FORCE_CPU="1" if cpu else "0")
    if input_frames is not None:
        env["HOP_UI_METAL_TIMING"] = "1"
    binary = app / "Contents/MacOS/launcher"
    start = time.monotonic()
    process = subprocess.Popen([binary], cwd=binary.parent, start_new_session=True,
                               env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        pid, values = await_mount(process.stdout, start, cpu, input_ms=input_ms, input_frames=input_frames,
                                  pacing=pacing, appkit_edits=appkit_edits)
        if pid <= 0 or os.getpgid(pid) != process.pid or pid == process.pid:
            raise RuntimeError("Unexpected Spark child process")
        if input_ms is None:
            time.sleep(SETTLE_SECONDS)
        if seconds:
            values.update(sampler.measure(pid, seconds))
        if process.poll() is not None:
            raise RuntimeError("Unexpected launcher exit")
        return values
    finally:
        stop_group(process)


def summarize(rows, backend):
    metrics = {}
    for mode in sorted({r["mode"] for r in rows}):
        samples = [r["values"] for r in rows if r["mode"] == mode]
        for name in samples[0]:
            metrics[f"{mode}.{backend}.{name}"] = statistics.median(s[name] for s in samples)
    return metrics


def launch_metrics(row):
    """Omit sparse timing estimates from comparisons without dropping the launch."""
    if "inputFrames" not in row:
        return row["values"]
    values = dict(row["values"])
    timing = metal.summarize_inputs([row["inputFrames"]])
    for key in metal.INPUT_METRICS:
        complete = timing[key]["samples"] == len(INPUT_SEQUENCE) - 1
        for percentile in ("p50", "p95"):
            name = f"metal_{key[:-3]}_{percentile}_ms"
            values[name] = timing[key][percentile] if complete else None
    # One first command per launch, independent of the input windows. Older
    # reports have no phase evidence and cannot contribute to these deltas.
    first = row.get("evidence", {}).get("metalPacing", {}).get("firstCommand", {})
    for key in metal.FIRST_COMMAND_METRICS:
        values["metal_first_command_" + key] = first.get(key) if first.get("status") == "observed" else None
    return values


def change_stats(values):
    if not values:
        return {}
    center = statistics.median(values)
    return {
        "median": center, "mad": statistics.median(abs(x - center) for x in values),
        "lower": sum(x < 0 for x in values), "higher": sum(x > 0 for x in values),
    }


def paired_deltas(candidate, baseline, backend, *, balanced=None):
    """Compare adjacent launches and, optionally, complete opposite-order blocks."""
    if len(candidate) != len(baseline):
        raise ValueError("Different launch counts")
    differences = {}
    names_by_mode = {}
    for index, (after, before) in enumerate(zip(candidate, baseline)):
        a, b = launch_metrics(after), launch_metrics(before)
        expected = names_by_mode.setdefault(after["mode"], a.keys())
        if (after["mode"] != before["mode"] or a.keys() != b.keys() or a.keys() != expected
                or {after["launchIndex"], before["launchIndex"]} != {2 * index, 2 * index + 1}):
            raise ValueError("Mismatched launch pair")
        first = before["launchIndex"] < after["launchIndex"]
        for name, value in a.items():
            key = f'{after["mode"]}.{backend}.{name}'
            delta = value - b[name] if value is not None and b[name] is not None else None
            differences.setdefault(key, []).append((first, delta, b[name]))
    result = {}
    for name, pairs in differences.items():
        values = [d for _, d, _ in pairs if d is not None]
        if values:
            result[name] = {"pairs": len(values), **change_stats(values)}
        if balanced is None:
            continue
        # Keep the original block boundaries. Compressing missing samples first
        # could join unrelated rounds or give one launch order more weight.
        blocks, controls = [], []
        for left, right in zip(pairs[::2], pairs[1::2]):
            if left[0] == right[0]:
                raise ValueError("Expected reversed launch order within a block")
            if left[1] is None or right[1] is None:
                continue
            blocks.append((left[1] + right[1]) / 2)
            controls.append((left[2] + right[2]) / 2)
        balanced[name] = {
            "blocks": len(blocks), "missingPairs": len(pairs) - len(values),
            "unmatchedPairs": len(values) - 2 * len(blocks), **change_stats(blocks),
        }
        if controls:
            balanced[name]["reference"] = statistics.median(controls)
    return result


def schedule(modes, roles, rounds, order, seed):
    """Keep a mode's two kits adjacent. Reverse every second round for balance."""
    rng = random.Random(seed) if order == "shuffle" else None
    for index in range(0, rounds, 2):
        sequence = []
        group = list(modes)
        if rng:
            rng.shuffle(group)
        for mode in group:
            pair = list(roles)
            if rng:
                rng.shuffle(pair)
            sequence.extend((role, mode) for role in pair)
        yield from sequence
        if index + 1 < rounds:
            yield from reversed(sequence)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--devkit", type=Path,
                        default=Path(os.environ.get("HUTCH_ELECTROBUN_DEVKIT_ROOT", PACKAGE / "dist")))
    parser.add_argument("--baseline-devkit", type=Path, help="Interleave baseline and candidate launches")
    parser.add_argument("--order", choices=("abba", "shuffle"), default="abba")
    parser.add_argument("--seed", type=int, help="Shuffle seed (default 0)")
    parser.add_argument("--warmups", type=int, default=1, help="Excluded rounds per kit and mode")
    parser.add_argument("--samples", type=int, default=5, help="Measured rounds per kit and mode")
    parser.add_argument("--idle-seconds", type=float, default=5)
    parser.add_argument("--mode", choices=(*MODES, "both"), default="both")
    parser.add_argument("--size-breakdown", action="store_true", help="Report per-file raw, stripped and gzip sizes")
    parser.add_argument("--cpu", action="store_true")
    parser.add_argument("--metal-timing", action="store_true", help="Observe Metal frames between input dispatches")
    fixtures = parser.add_mutually_exclusive_group()
    fixtures.add_argument("--input", action="store_true", help="Use an instrumented button app")
    fixtures.add_argument("--editor", action="store_true", help="Type into a 2,000-line code editor")
    args = parser.parse_args()
    if args.warmups < 1:
        parser.error("Require at least one warmup")
    if args.seed is not None and args.order != "shuffle":
        parser.error("--seed requires --order shuffle")
    if args.order == "shuffle" and args.seed is None:
        args.seed = 0
    instrument, suite = None, "spark-studio"
    if args.editor:
        instrument, suite = EDITOR, "spark-editor"
    elif args.input:
        instrument, suite = INPUT, "spark-input"
    if args.metal_timing and (not instrument or args.cpu):
        parser.error("--metal-timing requires --input or --editor and cannot be combined with --cpu")
    if instrument:
        args.idle_seconds = 0
    if args.samples < 1 or not math.isfinite(args.idle_seconds) or args.idle_seconds < 0:
        parser.error("Require positive samples and a nonnegative finite idle duration")
    target_os = {"darwin": "macos", "linux": "linux", "win32": "win"}.get(sys.platform)
    if not target_os:
        parser.error("Expected macOS, Linux or Windows")
    if target_os != "macos" and (args.metal_timing or args.size_breakdown):
        parser.error("--metal-timing and --size-breakdown require macOS")
    kits = {}
    if args.baseline_devkit:
        kits["baseline"] = args.baseline_devkit.expanduser().resolve()
    kits["candidate"] = args.devkit.expanduser().resolve()
    arch = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "x64", "amd64": "x64"}.get(platform.machine().lower())
    results = {}
    for role, kit in kits.items():
        manifest = json.loads((kit / "native-devkit.json").read_text())
        target = manifest["target"]
        if target["os"] != target_os or not arch or target["arch"] != arch:
            parser.error(f"Expected {target_os}-{arch} {role} devkit")
        results[role] = {"devkitVersion": manifest["product"]["version"], "samples": []}

    modes = MODES if args.mode == "both" else (args.mode,)
    sampler = Sampler() if target_os == "macos" else None
    bin_dir, core = {
        "macos": ("Contents/MacOS", "libElectrobunCore.dylib"),
        "linux": ("bin", "libElectrobunCore.so"),
        "win": ("bin", "ElectrobunCore.dll"),
    }[target_os]
    backend = "cpu" if args.cpu else "auto"
    env = os.environ.copy()
    zig = PACKAGE / "vendors/zig" / ("zig.exe" if target_os == "win" else "zig")
    if "ZIG" not in env and zig.is_file():
        env["ZIG"] = str(zig)
    with tempfile.TemporaryDirectory(prefix="spark-studio-") as folder, ExitStack() as stack:
        work = Path(folder).resolve()
        # Compile once to keep compiler changes out of runtime comparisons.
        compiler = kits.get("baseline", kits["candidate"])
        resources = compile_fixture(compiler, work, instrument or TEMPLATE, env,
                                    windows_hit_test=bool(target_os == "win" and instrument and not args.cpu))
        workload = {name: digest(resources / name) for name in ("main.wasm", "style.css", "view.html")}
        apps = {role: build(kit, work / role, modes, resources, workload, env, instrument, args.metal_timing, target_os)
                for role, kit in kits.items()}
        sizes = {(role, mode): sum(f.stat().st_size for f in app.rglob("*") if f.is_file())
                 for role in kits for mode, app in apps[role].items()}
        runner = None
        if target_os == "linux":
            from linux import Runner
            runner = stack.enter_context(Runner(work, instrument))
        elif target_os == "win":
            from windows import Runner
            runner = stack.enter_context(Runner(work, instrument))

        def launch(app, seconds, durations, nearby, evidence):
            if runner is not None:
                return runner.run(app, args.cpu, seconds, durations, evidence)
            diagnostics = {}
            if args.editor:
                diagnostics["appkit_edits"] = evidence["appKitEdits"] = {}
            if nearby is not None:
                diagnostics["pacing"] = evidence["metalPacing"] = {}
            return run(app, sampler, args.cpu, seconds, durations, nearby, **diagnostics)

        for role, mode in schedule(modes, kits, args.warmups, args.order, args.seed):
            launch(apps[role][mode], 0, [] if instrument else None, [] if args.metal_timing else None, {})
        launches = schedule(modes, kits, args.samples, args.order, args.seed)
        for index, (role, mode) in enumerate(launches):
            durations = [] if instrument else None
            nearby = [] if args.metal_timing else None
            evidence = {}
            values = launch(apps[role][mode], args.idle_seconds, durations, nearby, evidence)
            row = {"launchIndex": index, "mode": mode, "values": values}
            if evidence:
                row["evidence"] = evidence
            if nearby is not None:
                row["inputFrames"] = nearby
            if args.editor:
                row["editAckMs"] = durations
                values["first_edit_ack_ms"] = values.pop("first_interactive_ms")
                for percentile in ("p50", "p95"):
                    values[f"edit_ack_{percentile}_ms"] = values.pop(f"input_{percentile}_ms")
            elif args.input:
                row["inputMs"] = durations
            else:
                values["bundle_bytes"] = sizes[role, mode]
            results[role]["samples"].append(row)
        for role, result in results.items():
            if args.metal_timing:
                result["metalTiming"] = {
                    mode: metal.summarize_inputs(r["inputFrames"] for r in result["samples"] if r["mode"] == mode)
                    for mode in modes
                }
            if args.size_breakdown:
                result["bundleSizes"] = {mode: bundle_sizes(app) for mode, app in apps[role].items()}
            binaries = {
                mode: {f.name: digest(f) for f in sorted((app / bin_dir).iterdir()) if f.is_file()}
                for mode, app in apps[role].items()
            }
            result.update(binarySha256=binaries, coreSha256=binaries[modes[0]][core],
                          metrics=summarize(result["samples"], backend))
    report = {
        "schemaVersion": 1, "suite": suite,
        "arch": arch, "workloadSha256": workload,
        "order": args.order, "seed": args.seed, "warmups": args.warmups,
        "requestedRenderer": backend, "idleSeconds": args.idle_seconds,
        "settleSeconds": 0 if instrument else SETTLE_SECONDS, **results["candidate"],
    }
    if target_os == "macos":
        report["macOS"] = platform.mac_ver()[0]
    else:
        report.update(platform=target_os, osVersion=platform.release())
    if "baseline" in results:
        report["baseline"] = results["baseline"]
        report["balancedDeltas"] = {}
        report["pairedDeltas"] = paired_deltas(report["samples"], results["baseline"]["samples"], backend,
                                               balanced=report["balancedDeltas"])
    print(json.dumps(report, allow_nan=False))


if __name__ == "__main__":
    main()
