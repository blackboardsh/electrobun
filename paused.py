#!/usr/bin/env python3
"""Measure CSS animation-play-state in real packaged native Spark apps.

Run from an Electrobun checkout. Only the diagnostic's temporary bundles change.
The checkout's packaged Studio harness provides all timing and OS samplers.
"""
import argparse
from contextlib import ExitStack
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import selectors
import statistics
import subprocess
import sys
import tempfile
import time

MAIN = b'''import { window, size } from "electrobun"

export function start(): void {
  window("Spark animation probe")
  size(420, 300)
}
'''
VIEW = b'<div id="box"></div>\n'
# The element is visible and fully opaque at the initial sample. Preserve the
# same keyframe definition in every condition, including the unbound control.
BASE = b'''body { margin: 0; background: #f5f5f5; }
@keyframes fade { from { opacity: 1; } to { opacity: 0.25; } }
#box { width: 320px; height: 200px; background: #1267c1; opacity: 1;'''
CSS = {
    "static": BASE + b' }\n',
    "paused": BASE + b' animation: fade 4s linear infinite paused; }\n',
    "running": BASE + b' animation: fade 4s linear infinite; }\n',
}
PUBLISHED = """
import {pathToFileURL} from "node:url";
const [work, file, version] = process.argv.slice(1);
const {stage} = await import(pathToFileURL(file));
const {platform, arch} = process;
const target = (platform === "darwin" ? "macos" : "linux") + "-" + arch;
const staged = await stage(work, version, {platform, arch, target});
console.log(JSON.stringify(staged));
"""


def check(value, message):
    if not value:
        raise RuntimeError(message)


def kit_paths(args, harness, work, target, arch):
    """Stage each exact release once. Local devkits come from the caller."""
    published, kits, receipts = {}, {}, {}
    for role, path, version in [("baseline", args.baseline_devkit, args.baseline_version),
                                ("candidate", args.devkit, args.version)]:
        if version:
            if version not in published:
                command = ["node", "--input-type=module", "-e", PUBLISHED,
                           work, harness / "published.mjs", version]
                published[version] = json.loads(subprocess.check_output(command, timeout=1500))
            staged = published[version]
            path = Path(staged["kit"])
        if not path:
            check(role == "baseline", "Missing candidate devkit")
            continue
        kit = path.expanduser().resolve()
        raw = (kit / "native-devkit.json").read_bytes()
        manifest = json.loads(raw)
        check(manifest["target"]["os"] == target and manifest["target"]["arch"] == arch,
              f"Expected {target}-{arch} {role} devkit")
        product = manifest["product"]
        check(product["name"] == "electrobun" and product["version"] and
              (not version or version == product["version"]), "Unexpected devkit product")
        kits[role] = kit
        receipts[role] = {"version": product["version"], "manifestSha256": hashlib.sha256(raw).hexdigest(),
                          "source": "published" if version else "staged"}
        if version:
            receipts[role]["release"] = staged["receipt"]
    return kits, receipts


def plan(modes, roles, conditions, samples):
    """Reverse the entire sequence on alternate rounds, keeping A and B adjacent."""
    for block in range(samples // 2):
        forward = [(mode, condition, role)
                   for mode in (modes if block % 2 == 0 else modes[::-1])
                   for condition in (conditions if block % 2 == 0 else conditions[::-1])
                   for role in roles]
        for reverse, sequence in enumerate([forward, forward[::-1]]):
            for mode, condition, role in sequence:
                yield {"block": block, "round": block * 2 + reverse,
                       "mode": mode, "condition": condition, "role": role}


def compile_apps(studio, work, kits, target, env):
    template = work / "fixture"
    template.mkdir()
    for name, data in [("main.ts", MAIN), ("view.html", VIEW), ("style.css", CSS["static"])]:
        (template / name).write_bytes(data)
    compiler = kits.get("baseline", kits["candidate"])
    resources = studio.compile_fixture(compiler, work, template, env)
    workload = {name: studio.digest(resources / name) for name in ("view.html", "style.css", "main.wasm")}
    apps, binaries = {}, {}
    for role, kit in kits.items():
        # Build each kit/mode once, from exactly the same guest. Each launch
        # re-reads style.css from its private unpacked development bundle.
        bundles = studio.build(kit, work / role, studio.MODES, resources, workload, env, None, target=target)
        binaries[role] = {}
        for mode, bundle in bundles.items():
            root = bundle / "Contents" if target == "macos" else bundle
            folder = root / ("MacOS" if target == "macos" else "bin")
            apps[role, mode] = (bundle, root / "Resources/style.css", folder)
            binaries[role][mode] = {f.name: studio.digest(f) for f in sorted(folder.iterdir()) if f.is_file()}
    return apps, {
        "sourceSha256": hashlib.sha256(MAIN).hexdigest(), "viewSha256": workload["view.html"],
        "mainWasmSha256": workload["main.wasm"],
        "styleSha256": {key: hashlib.sha256(data).hexdigest() for key, data in CSS.items()},
        "compilerSha256": studio.digest(compiler / "hop-compiler.mjs"), "binarySha256": binaries,
    }


def select_app(apps, row):
    bundle, sheet, folder = apps[row["role"], row["mode"]]
    css = CSS[row["condition"]]
    check(not sheet.is_symlink() and sheet.is_file(), "Expected a private bundled stylesheet")
    sheet.write_bytes(css)
    check(sheet.read_bytes() == css, "Stylesheet staging failed")
    return bundle, folder


def counters(output):
    """Keep complete host intervals only. A quiet window can stop reporting."""
    records = []
    for line in output.rpartition(b"\n")[0].splitlines():
        if b"[hop-ui]" not in line:
            continue
        fields = dict(re.findall(r"(\w+)=([^\s]+)", line.decode("utf-8", "replace")))
        if "period_ms" not in fields:
            continue
        parsed = {key: int(fields[key]) for key in
                  ("id", "requests", "callbacks", "draws", "changed", "failed", "cpu")}
        parsed.update(period_ms=float(fields["period_ms"]), activity=fields["activity"])
        check(parsed["failed"] == 0, "Host draw failure in profiled launch")
        records.append(parsed)
    check(len({r["id"] for r in records}) <= 1, "Expected one profiled view")
    # Never synthesize a zero from a missing counter or a silent reporter.
    after = records[1:]
    aggregate = None
    if after:
        aggregate = {name: sum(r[name] for r in after)
                     for name in ("period_ms", "requests", "callbacks", "draws", "changed", "cpu")}
    return {"intervals": records, "afterFirstInterval": aggregate}


def profile(studio, linux, runner, folder, seconds):
    # Fresh, untimed run. The optional reporter schedules its own wakeups, so
    # neither its counters nor process samples belong in the idle measurements.
    env = dict(runner.env if runner else os.environ, HOP_FORCE_CPU="1", HOP_UI_PROFILE="1")
    process = subprocess.Popen([folder / "launcher"], cwd=folder, env=env, start_new_session=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        pid, _ = studio.await_mount(process.stdout, time.monotonic(), cpu=True, timeout=40)
        if linux:
            stamp = linux.verify_child(process, pid, folder / "spark")
        else:
            check(pid > 0 and pid != process.pid and os.getpgid(pid) == process.pid, "Unexpected child")
        output = bytearray()
        end = time.monotonic() + seconds
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            while True:
                remaining = end - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    break
                data = os.read(process.stdout.fileno(), 65536)
                check(data, "Unexpected profile stream EOF")
                output.extend(data)
                check(len(output) < 1024 * 1024, "Excessive profile output")
        check(process.poll() is None, "Launcher exited early")
        if linux:
            check(linux.verify_child(process, pid, folder / "spark") == stamp, "Child changed during trace")
        else:
            check(os.getpgid(pid) == process.pid, "Child changed during trace")
        return counters(bytes(output))
    finally:
        studio.stop_group(process)


def summary(studio, rows, roles, conditions, samples):
    """Balance within each mirrored block before comparing the two workloads."""
    output = {}
    expected = list(plan(studio.MODES, roles, conditions, samples))
    check(len(expected) == len(rows) and all(
        all(row[key] == value for key, value in spec.items()) for spec, row in zip(expected, rows)
    ), "Incomplete or reordered paired launches")
    by_key = {(r["mode"], r["condition"], r["role"], r["round"]): r["values"] for r in rows}
    for mode in studio.MODES:
        result = output[mode] = {}
        metrics = rows[0]["values"].keys()
        check(all(row["values"].keys() == metrics for row in rows), "Inconsistent per-launch metrics")
        for name in metrics:
            medians, paired = {}, {}
            for role in roles:
                medians[role] = {}
                for condition in conditions:
                    values = [by_key[mode, condition, role, i][name] for i in range(samples)]
                    medians[role][condition] = statistics.median(values)
            for first in range(0, samples, 2):
                def at(role, condition):
                    return statistics.mean(by_key[mode, condition, role, i][name]
                                           for i in (first, first + 1))
                for role in roles:
                    paired.setdefault(role + "PausedMinusStatic", []).append(at(role, "paused") - at(role, "static"))
                if "baseline" in roles:
                    changes = {c: at("candidate", c) - at("baseline", c) for c in conditions}
                    for condition, value in changes.items():
                        paired.setdefault(condition + "CandidateMinusBaseline", []).append(value)
                    paired.setdefault("pausedChangeMinusStaticChange", []).append(changes["paused"] - changes["static"])
            result[name] = {"medians": medians, "balanced": {
                key: {"blocks": values, **studio.change_stats(values)} for key, values in paired.items()
            }}
    return output


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--repo", type=Path, default=Path.cwd())
    choice = p.add_mutually_exclusive_group(required=True)
    choice.add_argument("--version")
    choice.add_argument("--devkit", type=Path)
    before = p.add_mutually_exclusive_group()
    before.add_argument("--baseline-version")
    before.add_argument("--baseline-devkit", type=Path)
    p.add_argument("--samples", type=int, default=4, help="Even number per kit, condition and mode")
    p.add_argument("--idle-seconds", type=float, default=60)
    p.add_argument("--profile-seconds", type=float, default=4.25, help="Separate counter run, 0 to disable")
    p.add_argument("--include-running", action="store_true", help="Also time the running control")
    p.add_argument("--output", type=Path, required=True)
    args = p.parse_args()
    if (args.samples < 2 or args.samples % 2 or not math.isfinite(args.idle_seconds) or args.idle_seconds <= 0
            or not math.isfinite(args.profile_seconds) or (args.profile_seconds != 0 and args.profile_seconds < 3)):
        p.error("Require even samples >=2, positive idle time and profile time >=3 s or 0")
    harness = args.repo.resolve() / "package/scripts/perf/app"
    check((harness / "studio.py").is_file(), "Run in the Electrobun checkout or provide --repo")
    sys.path.insert(0, str(harness))
    import studio
    target = {"darwin": "macos", "linux": "linux"}.get(sys.platform)
    arch = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "x64", "amd64": "x64"}.get(platform.machine().lower())
    check(target and arch, "Requires native macOS or Linux")
    linux = None
    if target == "linux":
        import linux
    for key in ["HOP_UI_PROFILE", "HOP_UI_METAL_TIMING"]:
        os.environ.pop(key, None)
    env = dict(os.environ)
    zig = studio.PACKAGE / "vendors/zig/zig"
    if zig.is_file():
        env.setdefault("ZIG", str(zig))
    conditions = list(CSS) if args.include_running else ["static", "paused"]
    rows, profiles, warmup = [], [], []
    with tempfile.TemporaryDirectory(prefix="spark-paused-") as scratch, ExitStack() as stack:
        work = Path(scratch).resolve()
        kits, receipts = kit_paths(args, harness, work, target, arch)
        roles = list(kits)
        apps, workload = compile_apps(studio, work, kits, target, env)
        runner = stack.enter_context(linux.Runner(work, None)) if linux else None
        sampler = None if linux else studio.Sampler()

        def launch(row, seconds):
            app, _ = select_app(apps, row)
            evidence = {}
            if runner:
                values = runner.run(app, True, seconds, None, evidence)
            else:
                values = studio.run(app, sampler, True, seconds)
            if seconds:
                required = {"cpu_percent", "rss_bytes", "bitmap_submit_ms",
                            "context_switches_per_s" if linux else "interrupt_wakeups_per_s"}
                check(required <= values.keys() and all(math.isfinite(n) and n >= 0 for n in values.values()),
                      "Missing or invalid native measurements")
            return dict(row, values=values, evidence=evidence)

        for role in roles:
            for mode in studio.MODES:
                for condition in conditions:
                    warmup.append(launch(dict(role=role, mode=mode, condition=condition), 0))
        for index, row in enumerate(plan(studio.MODES, roles, conditions, args.samples)):
            record = launch(dict(row, launchIndex=index), args.idle_seconds)
            rows.append(record)
            print(index, row["role"], row["mode"], row["condition"], "CPU %", record["values"]["cpu_percent"],
                  file=sys.stderr, flush=True)
        totals = summary(studio, rows, roles, conditions, args.samples)
        report = dict(schemaVersion=1, suite="spark-paused-keyframes", platform=target, arch=arch,
                      harnessSha256=studio.digest(harness / "studio.py"), probeSha256=studio.digest(Path(__file__)),
                      revision=subprocess.check_output(["git", "-C", args.repo, "rev-parse", "HEAD"], text=True).strip(),
                      osVersion=platform.platform(), processor=platform.processor(), kits=receipts,
                      renderer="cpu", samplesPerCell=args.samples, idleSeconds=args.idle_seconds,
                      settleSeconds=studio.SETTLE_SECONDS, fixture=workload, warmups=warmup,
                      samples=rows, summary=totals, profileSeconds=args.profile_seconds, separateProfiles=profiles)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, allow_nan=False, indent=2) + "\n")
        for mode, metrics in totals.items():
            for name in ("cpu_percent", "interrupt_wakeups_per_s", "context_switches_per_s", "rss_bytes"):
                if name in metrics:
                    print(mode, name, json.dumps(metrics[name]["medians"]), flush=True)
        if args.profile_seconds:
            for mode in studio.MODES:
                for condition in CSS:
                    for role in roles:
                        item = dict(role=role, mode=mode, condition=condition)
                        _, folder = select_app(apps, item)
                        trace = profile(studio, linux, runner, folder, args.profile_seconds)
                        profiles.append(dict(item, **trace))
                        print("Profile", role, mode, condition, "after first interval", trace["afterFirstInterval"], flush=True)
                        args.output.write_text(json.dumps(report, allow_nan=False, indent=2) + "\n")


if __name__ == "__main__":
    main()
