"""Diagnostic comparison of two packaged Bun apps with native WebKitGTK RPC."""
import argparse
import json
import math
import os
from pathlib import Path
import platform
import select
import signal
import statistics
import subprocess
import sys
import tempfile
import time

import bundles
from bundles import check
import tree

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "app"))
import linux
import studio

ROLES = ("baseline", "candidate")
MODE = "bun"
BACKEND = "webkitgtk-native"
MARKER = b"BUNVIEW "


def validate(message, expected, pid=None):
    data = message["packet"]
    check(data["kind"] != "error", f"Page reported {data}")
    check(message["sequence"] == expected, f"Unexpected Bun sequence: {message}")
    if expected == 0:
        check(data["kind"] == "ready" and "AppleWebKit/" in data["userAgent"], "No WebKit readiness")
        check(type(message["pid"]) is int and message["pid"] > 1, "Missing Bun PID")
        return
    check(message["pid"] == pid and data["kind"] == "click" and data["id"] == expected
          and data["text"] == f"Value {17 * expected + 3}", f"Unexpected button response: {message}")
    duration = data["eventToDomMs"]
    check(type(duration) in (int, float) and math.isfinite(duration) and duration >= 0, "Invalid DOM time")


class Receipts:
    def __init__(self, stdout):
        self.pipe = stdout.fileno()
        self.buffer = self.tail = b""

    def read(self, timeout):
        deadline = time.monotonic() + timeout
        while True:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                if MARKER in line:
                    return time.monotonic(), json.loads(line.split(MARKER, 1)[1])
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.pipe], [], [], left)[0]:
                break
            chunk = os.read(self.pipe, 65536)
            if not chunk:
                break
            self.tail = (self.tail + chunk)[-4096:]
            self.buffer += chunk
            check(len(self.buffer) <= 1024 * 1024, "Unterminated app log")
        raise RuntimeError("Missing receipt. Last app output:\n" + self.tail.decode(errors="replace"))


def target(display, pid):
    from Xlib import X, Xatom
    from Xlib.ext import xtest
    owner = display.intern_atom("_NET_WM_PID")
    root = display.screen().root
    candidates = []
    for window in root.query_tree().children:
        if window.get_attributes().map_state != X.IsViewable:
            continue
        prop = window.get_full_property(owner, Xatom.CARDINAL)
        if prop and list(prop.value) == [pid] and linux.title_of(window) == "BunViewProbe":
            candidates.append(window)
    check(len(candidates) == 1, "Expected one mapped BunViewProbe window for the Bun PID")
    window, = candidates
    geometry = window.get_geometry()
    # XTest is used only on the runner's newly created private Xvfb server.
    xtest.fake_input(display, X.MotionNotify, root=root.id,
                     x=geometry.x + geometry.width // 2, y=geometry.y + geometry.height // 2)
    display.sync()
    check(root.query_pointer().child == window, "Button window does not own the target point")


def measure_clicks(display, receipts, pid, start):
    from Xlib import X
    from Xlib.ext import xtest
    raw = []
    for n in studio.INPUT_SEQUENCE:
        if n > 1:
            time.sleep(0.05)
        sent = time.monotonic()
        xtest.fake_input(display, X.ButtonPress, 1)
        xtest.fake_input(display, X.ButtonRelease, 1)
        display.flush()
        received, message = receipts.read(10)
        validate(message, n, pid)
        if n == 1:
            first = (received - start) * 1000
        raw.append(dict(dispatchToReceiptMs=(received - sent) * 1000, **message["packet"]))
    values = {"launch_to_first_receipt_ms": first, "first_dispatch_to_receipt_ms": raw[0]["dispatchToReceiptMs"]}
    for metric, field in [("dispatch_to_receipt", "dispatchToReceiptMs"), ("event_to_dom", "eventToDomMs")]:
        durations = [click[field] for click in raw[1:]]
        values[metric + "_p50_ms"] = statistics.median(durations)
        values[metric + "_p95_ms"] = sorted(durations)[math.ceil(0.95 * len(durations)) - 1]
    return values, raw


def run(desktop, app, home, seconds):
    check(desktop.server.poll() is None, "Private display exited")
    home.mkdir(mode=0o700)
    env = dict(desktop.env, HOME=str(home), XDG_RUNTIME_DIR=str(home),
               XDG_CONFIG_HOME=str(home / "config"), XDG_DATA_HOME=str(home / "data"),
               XDG_CACHE_HOME=str(home / "cache"), WEBKIT_DISABLE_DMABUF_RENDERER="1")
    folder = app / "bin"
    start = time.monotonic()
    process = subprocess.Popen([folder / "launcher"], cwd=folder, env=env, start_new_session=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
    try:
        receipts = Receipts(process.stdout)
        ready, message = receipts.read(40)
        validate(message, 0)
        pid = message["pid"]
        stamp = linux.verify_child(process, pid, folder / "bun")
        target(desktop.display, pid)
        values, clicks = measure_clicks(desktop.display, receipts, pid, start)
        values["launch_to_ready_message_ms"] = (ready - start) * 1000
        idle = None
        if seconds:
            time.sleep(studio.SETTLE_SECONDS)
            metrics, idle = tree.sample(process.pid, pid, seconds)
            values.update(metrics)
        check(linux.verify_child(process, pid, folder / "bun") == stamp and desktop.server.poll() is None,
              "Lost Bun or display identity")
        return dict(mode=MODE, values=values, clicks=clicks, idle=idle,
                    userAgent=message["packet"]["userAgent"], launcherPid=process.pid, bunPid=pid)
    finally:
        studio.stop_group(process)


def comparison(samples):
    expected = list(ROLES + ROLES[::-1]) * (len(samples) // 4)
    check([row["role"] for row in samples] == expected and
          [row["launchIndex"] for row in samples] == list(range(len(samples))) and
          len({row["userAgent"] for row in samples}) == 1,
          "Invalid ABBA order or changed WebKit")
    groups = [[row for row in samples if row["role"] == role] for role in ROLES]
    balanced = {}
    pairs = studio.paired_deltas(groups[1], groups[0], BACKEND, balanced=balanced)
    return dict(candidateMinusBaseline=pairs, balancedBlocks=balanced)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-devkit", type=Path, required=True)
    parser.add_argument("--devkit", type=Path, required=True)
    parser.add_argument("--hutch", type=Path, required=True)
    parser.add_argument("--baseline-hutch", type=Path)
    parser.add_argument("--baseline-version", default="2.0.9-beta.59")
    parser.add_argument("--version", default="2.0.9-beta.62")
    parser.add_argument("--blocks", type=int, default=4)
    parser.add_argument("--idle-seconds", type=int, default=5)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    arch = {"x86_64": "x64", "aarch64": "arm64"}.get(platform.machine())
    check(sys.platform == "linux" and arch, "Requires x64 or arm64 Linux")
    check(args.blocks >= 4 and args.idle_seconds >= 1, "Require at least four blocks and positive idle time")
    report = dict(schemaVersion=1, suite="bun-system-webview", arch=arch, kernel=platform.release(),
                  runId=os.environ.get("GITHUB_RUN_ID"), revision=os.environ.get("GITHUB_SHA"),
                  order="ABBA", blocks=args.blocks, settleSeconds=studio.SETTLE_SECONDS,
                  idleSeconds=args.idle_seconds, display="Xvfb", renderer="native", rpcTransport="native",
                  workloadSha256={p.name: bundles.digest(p) for p in sorted(bundles.FIXTURE.iterdir())},
                  artifacts={}, warmups=[], samples=[], status="running")
    args.output.parent.mkdir(parents=True, exist_ok=True)

    def save():
        args.output.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n")

    try:
        with tempfile.TemporaryDirectory(prefix="bun-view-") as tmp:
            work = Path(tmp)
            apps = {}
            for role, kit, version, hutch in (
                ("baseline", args.baseline_devkit, args.baseline_version, args.baseline_hutch or args.hutch),
                ("candidate", args.devkit, args.version, args.hutch),
            ):
                apps[role], report["artifacts"][role] = bundles.prepare(
                    work / role, kit.resolve(), version, arch, hutch.resolve(strict=True))
                save()
            kits = list(report["artifacts"].values())
            check(kits[0]["bunSha256"] == kits[1]["bunSha256"], "Different packaged Bun runtimes")
            with linux.Runner(work, None) as desktop:
                for role in ROLES:
                    report["warmups"].append(dict(role=role, **run(desktop, apps[role], work / role / "warm", 0)))
                    save()
                order = studio.schedule([MODE], ROLES, args.blocks * 2, "abba", None)
                for index, (role, _) in enumerate(order):
                    print(f"Launch {index + 1}/{args.blocks * 4} ({role})", file=sys.stderr, flush=True)
                    row = run(desktop, apps[role], work / str(index), args.idle_seconds)
                    report["samples"].append(dict(launchIndex=index, role=role, **row))
                    save()
            report.update(comparison(report["samples"]), status="passed")
    except Exception as error:
        report.update(status="failed", error=str(error))
        raise
    finally:
        save()


if __name__ == "__main__":
    def cancel(number, frame):
        raise InterruptedError(f"Interrupted by signal {number}")

    signal.signal(signal.SIGTERM, cancel)
    main()
