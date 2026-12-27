#!/usr/bin/env python3
"""Measure the packaged Component Studio Spark child on macOS. See README.md."""
import argparse
import ctypes
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import selectors
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time


PACKAGE = Path(__file__).resolve().parents[3]
TEMPLATE = PACKAGE.parent / "templates/spark-ui-kitchen-sink"
MODES = ("releaseSmall", "releaseFast")
SETTLE_SECONDS = 1.5
INPUT = Path(__file__).resolve().parent / "input"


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


def install_input_driver(app):
    # Link a test-only shim in the scratch bundle. Re-export the real wrapper
    # with a distinct install name so dyld resolves the original implementation.
    folder = app / "Contents/MacOS"
    wrapper = folder / "libNativeWrapper.dylib"
    original = wrapper.rename(folder / "PerfOriginal.dylib")
    for command in (
        ["xcrun", "install_name_tool", "-id", "@loader_path/PerfOriginal.dylib", original],
        ["codesign", "--force", "--sign", "-", original],
        ["xcrun", "clang", "-O2", "-dynamiclib", "-fobjc-arc", "-framework", "AppKit",
         INPUT / "driver.m", "-install_name", "@executable_path/libNativeWrapper.dylib",
         "-Xlinker", "-reexport_library", "-Xlinker", original, "-o", wrapper],
    ):
        subprocess.run(command, check=True, stdout=sys.stderr, timeout=60)


def build(kit, work, modes, template=TEMPLATE):
    resources = work / "resources"
    resources.mkdir()
    for name in ("view.html", "style.css"):
        shutil.copyfile(template / name, resources / name)
    env = os.environ.copy()
    if "ZIG" not in env and (PACKAGE / "vendors/zig/zig").is_file():
        env["ZIG"] = str(PACKAGE / "vendors/zig/zig")
    subprocess.run(["node", kit / "hop-compiler.mjs", template / "main.ts", resources / "main.wasm"],
                   check=True, stdout=sys.stderr, env=env, timeout=120)
    apps = {}
    for mode in modes:
        config = work / (mode + ".json")
        config.write_text(json.dumps({
            "name": "PerfStudio", "version": "1.0.0", "identifier": "dev.electrobun.perfprobe",
            "optimize": mode, "thunder": False,
        }))
        subprocess.run(["node", kit / "spark-bundle.mjs", kit, resources, work / mode, config],
                       check=True, stdout=sys.stderr, env=env, timeout=300)
        apps[mode] = work / mode / "PerfStudio.app"
        if template == INPUT:
            install_input_driver(apps[mode])
    return apps


def await_mount(stream, start, cpu, timeout=20, input_ms=None):
    # Pipe reads can split the PID or combine multiple markers in a single read.
    log = bytearray()
    times = {}
    with selectors.DefaultSelector() as selector:
        selector.register(stream, selectors.EVENT_READ)
        while True:
            remaining = start + timeout - time.monotonic()
            if remaining <= 0 or not selector.select(remaining):
                break
            data = os.read(stream.fileno(), 65536)
            stamp = (time.monotonic() - start) * 1000
            if not data:
                break
            if len(log) + len(data) > 1024 * 1024:
                raise RuntimeError("Spark launch output exceeded 1 MiB before all markers arrived")
            log.extend(data)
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
                if len(replies) < 21:
                    continue
                if [int(n) for n, ns in replies] != list(range(1, 22)):
                    raise RuntimeError("Unexpected input response sequence")
                input_ms[:] = [int(ns) / 1e6 for n, ns in replies[1:]]
                times["input_p50_ms"] = statistics.median(input_ms)
                times["input_p95_ms"] = sorted(input_ms)[math.ceil(0.95 * len(input_ms)) - 1]
            if pid and "mount_ms" in times and (not cpu or "bitmap_submit_ms" in times):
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


def run(app, sampler, cpu, seconds, input_ms=None):
    env = dict(os.environ, HOP_FORCE_CPU="1" if cpu else "0")
    binary = app / "Contents/MacOS/launcher"
    start = time.monotonic()
    process = subprocess.Popen([binary], cwd=binary.parent, start_new_session=True,
                               env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        pid, values = await_mount(process.stdout, start, cpu, input_ms=input_ms)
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--devkit", type=Path,
                        default=Path(os.environ.get("HUTCH_ELECTROBUN_DEVKIT_ROOT", PACKAGE / "dist")))
    parser.add_argument("--samples", type=int, default=5)
    parser.add_argument("--idle-seconds", type=float, default=5)
    parser.add_argument("--mode", choices=(*MODES, "both"), default="both")
    parser.add_argument("--cpu", action="store_true")
    parser.add_argument("--input", action="store_true",
                        help="Use an instrumented button app instead of idle Component Studio")
    args = parser.parse_args()
    if args.input:
        args.idle_seconds = 0
    if args.samples < 1 or not math.isfinite(args.idle_seconds) or args.idle_seconds < 0:
        parser.error("Require positive samples and a nonnegative finite idle duration")
    if sys.platform != "darwin":
        parser.error("Component Studio process sampling requires a macOS desktop")
    kit = args.devkit.resolve()
    manifest = json.loads((kit / "native-devkit.json").read_text())
    target = manifest["target"]
    arch = {"arm64": "arm64", "x86_64": "x64"}.get(platform.machine())
    if target["os"] != "macos" or not arch or target["arch"] != arch:
        parser.error(f"Expected macos-{arch} devkit")
    modes = MODES if args.mode == "both" else (args.mode,)
    sampler = Sampler()
    backend = "cpu" if args.cpu else "auto"
    samples = []
    with tempfile.TemporaryDirectory(prefix="spark-studio-") as folder:
        apps = build(kit, Path(folder).resolve(), modes, INPUT if args.input else TEMPLATE)
        sizes = {mode: sum(f.stat().st_size for f in app.rglob("*") if f.is_file())
                 for mode, app in apps.items()}
        for app in apps.values():
            run(app, sampler, args.cpu, 0, [] if args.input else None)  # excluded warmup
        for index in range(args.samples):
            for mode in (modes if index % 2 == 0 else reversed(modes)):
                durations = [] if args.input else None
                values = run(apps[mode], sampler, args.cpu, args.idle_seconds, durations)
                row = {"mode": mode, "values": values}
                if args.input:
                    row["inputMs"] = durations
                else:
                    values["bundle_bytes"] = sizes[mode]
                samples.append(row)
        # Identify the measured copies even if the devkit was rebuilt in place.
        binaries = {
            mode: {f.name: hashlib.sha256(f.read_bytes()).hexdigest()
                   for f in sorted((app / "Contents/MacOS").iterdir()) if f.is_file()}
            for mode, app in apps.items()
        }
    print(json.dumps({
        "schemaVersion": 1, "suite": "spark-input" if args.input else "spark-studio", "macOS": platform.mac_ver()[0],
        "arch": arch, "devkitVersion": manifest["product"]["version"],
        "coreSha256": binaries[modes[0]]["libElectrobunCore.dylib"], "binarySha256": binaries,
        "requestedRenderer": backend, "idleSeconds": args.idle_seconds,
        "settleSeconds": 0 if args.input else SETTLE_SECONDS, "samples": samples, "metrics": summarize(samples, backend),
    }, allow_nan=False))


if __name__ == "__main__":
    main()
