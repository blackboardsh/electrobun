#!/usr/bin/env python3
"""Paired no-helper Spark startup and inventory. Run at the Electrobun checkout root."""
import argparse
from contextlib import ExitStack
import ctypes
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import time

HARNESS = Path("package/scripts/perf/app").resolve()
sys.path.insert(0, str(HARNESS))
import studio

STAGE = """
import {pathToFileURL} from "node:url";
const [work, file, version] = process.argv.slice(1);
const {stage} = await import(pathToFileURL(file));
const {platform, arch} = process;
const target = (platform === "darwin" ? "macos" : "linux") + "-" + arch;
console.log(JSON.stringify(await stage(work, version, {platform, arch, target})));
"""


def require(condition, error):
    if not condition:
        raise RuntimeError(error)


def inventory(app, mode, mac, version):
    """Check the entire private bundle before any of its processes start."""
    folder = "MacOS" if mac else "bin"
    root = app / "Contents" if mac else app
    ext = ".dylib" if mac else ".so"
    names = {"launcher", "spark", "libElectrobunCore"+ext, "libNativeWrapper"+ext, "libasar"+ext, "bspatch", "zig-zstd"}
    resources = {"build.json", "version.json", "style.css", "view.html"}
    if mode == "releaseFast":
        names.add("spark-guest"+ext)
    else:
        resources.add("main.wasm")
    expected = {folder + "/" + n for n in names} | {"Resources/" + n for n in resources}
    if mac:
        expected.add("Info.plist")
        require(list(app.iterdir()) == [root], "Unexpected Mac bundle contents")
    sizes = {}
    for path in root.rglob("*"):
        name = path.relative_to(root).as_posix()
        require(not path.is_symlink(), f"Unexpected link {name}")
        if path.is_dir():
            require(name in [folder, "Resources"], f"Unexpected bundle subtree {name}")
        else:
            require(path.is_file(), f"Unexpected file type {name}")
            sizes[name] = path.stat().st_size
    require(sizes.keys() == expected, f"Unexpected bundle entries {sorted(sizes.keys() ^ expected)}")
    build = json.loads((root / "Resources/build.json").read_bytes())
    require(build["mainProcess"] == "spark" and build["electrobunVersion"] == version and
            build["runtime"] == {} and "sidecar" not in json.dumps(build).lower(), "Unexpected app runtime metadata")
    return root / folder, {"files": sizes, "bundleBytes": sum(sizes.values()), "build": build,
                           "binarySha256": {n: studio.digest(root / folder / n) for n in sorted(names)}}


def family(snapshot, launcher, child):
    # Check the launcher's private group and direct children of both known processes.
    rows = [tuple(map(int, line.split())) for line in snapshot.splitlines() if line.strip()]
    owned = {pid: (ppid, pgid) for pid, ppid, pgid in rows if pgid == launcher or ppid in (launcher, child)}
    require(set(owned) == {launcher, child} and owned[child] == (launcher, launcher),
            "Expected one launcher and exactly one Spark child in the private group")
    return len(owned)


def launcher_threads(pid):
    if sys.platform == "linux":
        return len(list(Path(f"/proc/{pid}/task").iterdir()))
    # Darwin sys/proc_info.h PROC_PIDTASKINFO, including pti_threadnum.
    class Task(ctypes.Structure):
        _fields_ = [("ticks", ctypes.c_uint64 * 6), ("counters", ctypes.c_int32 * 9),
                    ("threadnum", ctypes.c_int32), ("tail", ctypes.c_int32 * 2)]
    task = Task()
    n = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidinfo(pid, 4, 0, ctypes.byref(task), ctypes.sizeof(task))
    require(n == ctypes.sizeof(task) and task.threadnum > 0, "Missing launcher thread count")
    return task.threadnum


def observe(folder, runner):
    # Dedicated launches only. ps and thread inspection never occur while timing.
    env = dict(runner.env if runner else os.environ, HOP_FORCE_CPU="1")
    proc = subprocess.Popen([folder / "launcher"], cwd=folder, start_new_session=True, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        pid, _ = studio.await_mount(proc.stdout, time.monotonic(), cpu=True, timeout=40)
        snapshots = []
        for delay in [0, 0.25, 1.25]:
            time.sleep(delay)
            require(proc.poll() is None and os.getpgid(pid) == proc.pid, "Lost Spark process")
            if runner:
                import linux
                linux.verify_child(proc, pid, folder / "spark")
            table = subprocess.check_output(["ps", "-ax", "-o", "pid=,ppid=,pgid="], text=True, timeout=8)
            snapshots.append({"familyProcesses": family(table, proc.pid, pid),
                              "launcherThreads": launcher_threads(proc.pid)})
        return snapshots
    finally:
        studio.stop_group(proc)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for prefix in ("baseline-", ""):
        group = p.add_mutually_exclusive_group(required=True)
        group.add_argument("--"+prefix+"version")
        group.add_argument("--"+prefix+"devkit", type=Path)
    p.add_argument("--samples", type=int, default=8)
    p.add_argument("--output", required=True, type=Path)
    args = p.parse_args()
    require(args.samples >= 2 and args.samples % 2 == 0, "Use an even sample count of at least two")
    mac = sys.platform == "darwin"
    require(mac or sys.platform == "linux", "Expected native macOS or Linux")
    target = "macos" if mac else "linux"
    arch = {"x86_64": "x64", "arm64": "arm64", "aarch64": "arm64"}[platform.machine().lower()]
    for name in ["HOP_UI_PROFILE", "HOP_UI_METAL_TIMING", "ELECTROBUN_SIDECAR_OWNER_V1"]:
        os.environ.pop(name, None)
    with tempfile.TemporaryDirectory(prefix="studio-bare-") as tmp, ExitStack() as stack:
        work = Path(tmp).resolve()
        kits, receipts, staged = {}, {}, {}
        for role, kit, version in [("baseline", args.baseline_devkit, args.baseline_version),
                                   ("candidate", args.devkit, args.version)]:
            if version:
                if version not in staged:
                    staged[version] = json.loads(subprocess.check_output(["node", "--input-type=module", "-e", STAGE,
                        work, HARNESS / "published.mjs", version], timeout=1500))
                kit = Path(staged[version]["kit"])
            kit = kits[role] = kit.resolve()
            doc = json.loads((kit / "native-devkit.json").read_bytes())
            require(doc["target"]["os"] == target and doc["target"]["arch"] == arch and
                    doc["product"]["name"] == "electrobun" and
                    (not version or doc["product"]["version"] == version), "Unexpected devkit target or version")
            receipts[role] = {"version": doc["product"]["version"], "kitOwnerVersion": doc.get("sidecarOwnerVersion"),
                              "release": staged[version]["receipt"] if version else None}
        env = dict(os.environ)
        resources = studio.compile_fixture(kits["baseline"], work, studio.TEMPLATE, env)
        workload = {n: studio.digest(resources / n) for n in ["main.wasm", "view.html", "style.css"]}
        apps, bins, reports = {}, {}, {}
        for role, kit in kits.items():
            apps[role] = studio.build(kit, work / role, studio.MODES, resources, workload, env, None, target=target)
            report = reports[role] = {"inventory": {}, "firstLaunch": {}, "samples": []}
            for mode, app in apps[role].items():
                bins[role, mode], report["inventory"][mode] = inventory(app, mode, mac, receipts[role]["version"])
        runner = None
        if not mac:
            import linux
            runner = stack.enter_context(linux.Runner(work, None))
        sampler = studio.Sampler() if mac else None

        def launch(role, mode):
            app = apps[role][mode]
            values = studio.run(app, sampler, True, 0) if mac else runner.run(app, True, 0, None, {})
            values["bundle_bytes"] = reports[role]["inventory"][mode]["bundleBytes"]
            return values

        for role, mode in studio.schedule(studio.MODES, kits, 1, "abba", None):
            reports[role]["firstLaunch"][mode] = launch(role, mode)
        for index, (role, mode) in enumerate(studio.schedule(studio.MODES, kits, args.samples, "abba", None)):
            reports[role]["samples"].append({"launchIndex": index, "mode": mode, "values": launch(role, mode)})
        for report in reports.values():
            report["medians"] = studio.summarize(report["samples"], "cpu")
        balanced = {}
        studio.paired_deltas(reports["candidate"]["samples"], reports["baseline"]["samples"], "cpu", balanced=balanced)
        for (role, mode), folder in bins.items():
            reports[role]["inventory"][mode]["observations"] = observe(folder, runner)
        report = dict(target=target, arch=arch, renderer="cpu", order="abba", samplesPerMode=args.samples,
                      revision=subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
                      kits=receipts, workloadSha256=workload, reports=reports, balancedDeltas=balanced)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n")
        for name, result in balanced.items():
            print(name, reports["baseline"]["medians"][name], reports["candidate"]["medians"][name],
                  "paired delta", result["median"], "block MAD", result["mad"])


if __name__ == "__main__":
    main()
