"""Compare fresh CEF wrapper processes under the private Linux output fixture."""

import argparse
from collections import deque
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import time


PHASES = {"baseline": 0, "one": 1, "many": 64, "drained": 64, "retired": 64, "shutdown": 64}
METRICS = ("processes", "rssKiB", "pssKiB", "fds")
GROUPS = ("browser", "renderers", "all")


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def identity(proc):
    """Read parent and start ticks without relying on a whitespace-free process name."""
    fields = (proc / "stat").read_bytes().rsplit(b") ", 1)[1].split()
    if fields[0] in (b"Z", b"X"):
        raise ProcessLookupError
    return int(fields[1]), int(fields[19])


def verify_descendant(root, pid, ancestor):
    seen = set()
    while pid != ancestor:
        check(pid > 1 and pid not in seen, "Browser is outside the launched test process tree")
        seen.add(pid)
        pid, _ = identity(root / str(pid))


def counters(proc):
    # smaps_rollup reports resident and proportional pages at one point in
    # time. Keep inaccessible PSS and FD counts explicit, never infer zeros.
    values = {}
    try:
        for line in (proc / "smaps_rollup").read_bytes().splitlines():
            if line.startswith((b"Rss:", b"Pss:")):
                values[line[:3].lower()] = int(line.split()[1])
    except (FileNotFoundError, PermissionError):
        pass
    if b"rss" not in values:
        for line in (proc / "status").read_bytes().splitlines():
            if line.startswith(b"VmRSS:"):
                values[b"rss"] = int(line.split()[1])
    try:
        fds = len(os.listdir(proc / "fd"))
    except PermissionError:
        fds = None
    return {"rssKiB": values.get(b"rss"), "pssKiB": values.get(b"pss"), "fds": fds}


def aggregate(rows):
    totals = {"processes": len(rows)}
    for key in METRICS[1:]:
        values = [row[key] for row in rows]
        totals[key] = sum(values) if None not in values else None
    return totals


def snapshot(root, browser, tracked):
    pending, seen, rows = [browser], set(), []
    while pending:
        pid = pending.pop()
        if pid in seen:
            continue
        seen.add(pid)
        proc = root / str(pid)
        try:
            parent, start = identity(proc)
            if pid != browser and parent not in seen:
                continue
            for task in (proc / "task").iterdir():
                try:
                    pending.extend(map(int, (task / "children").read_bytes().split()))
                except (FileNotFoundError, ProcessLookupError):
                    continue  # A Chromium thread can disappear between reads.
            args = (proc / "cmdline").read_bytes().replace(b"\0", b" ").split()
            role = "browser" if pid == browser else (
                "renderers" if b"--type=renderer" in args else "helper")
            row = {"role": role, **counters(proc)}
            if identity(proc)[1] == start:
                rows.append(row)
                tracked.add((pid, start))
        except (FileNotFoundError, ProcessLookupError):
            continue
    groups = {group: aggregate([r for r in rows if group == "all" or r["role"] == group])
              for group in GROUPS}
    check(groups["browser"]["processes"] == 1, "Missing browser sample")
    return groups


def still_live(root, tracked):
    for pid, start in tracked:
        try:
            if identity(root / str(pid))[1] == start:
                return True
        except (FileNotFoundError, ProcessLookupError):
            pass
    return False


def trial(command, mode):
    root, tracked, samples = Path("/proc"), set(), {}
    env = dict(os.environ, ELECTROBUN_TEST_CEF_RETENTION=mode)
    browser = None
    completed = False
    tail = deque(maxlen=8)
    with subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as child:
        for line in child.stdout:
            if not line.startswith(b"CEF_RETENTION "):
                tail.append(line[:240].decode(errors="replace").rstrip())
                completed |= b"PASS CEF retention trial" in line
                if any(s in line for s in (b"core dumped", b"stack smashing", b"Assertion")):
                    raise RuntimeError(line.decode(errors="replace")[:240])
                continue
            _, pid, phase, actions, replies, size, elapsed, since = line.decode().split()
            if browser is None:
                browser = int(pid)
                verify_descendant(root, browser, child.pid)
            check(int(pid) == browser, "Browser changed within trial")
            check(phase not in samples and PHASES.get(phase) == int(actions), "Unexpected action count")
            check(phase == list(PHASES)[len(samples)], "Unexpected measurement phase")
            check(int(replies) == (int(actions) if mode == "capture" else 0), "Unexpected reply count")
            check((int(size) > 0) == (int(replies) > 0), "Unexpected response size")
            if phase == "drained":
                check(int(since) >= 16_500_000, "Deadline window did not drain")
            begin = time.monotonic_ns()
            groups = snapshot(root, browser, tracked)
            if phase not in ("retired", "shutdown"):
                check(groups["renderers"]["processes"] > 0, "No CEF renderer in the test process tree")
            samples[phase] = {"actions": int(actions), "replies": int(replies), "pngBytes": int(size),
                              "elapsedUs": int(elapsed), "sinceActionUs": int(since),
                              "sampleUs": (time.monotonic_ns() - begin) // 1000, "groups": groups}
            child.stdin.write(b"!")
            child.stdin.flush()
        status = child.wait()
        check(status == 0 and completed, f"CEF retention process failed ({status}) after {list(samples)}\n"
              + "\n".join(tail))
    check(list(samples) == list(PHASES), "Incomplete CEF retention sequence")
    deadline = time.monotonic() + 3
    while still_live(root, tracked):
        check(time.monotonic() < deadline, "A sampled CEF process outlived the test")
        time.sleep(.05)
    return {"mode": mode, "samples": samples, "sampledProcessesExited": True}


def difference(first, last):
    result = {}
    for group in GROUPS:
        result[group] = {}
        for metric in METRICS:
            a, b = first[group][metric], last[group][metric]
            result[group][metric] = None if a is None or b is None else b - a
    return result


def paired(control, capture):
    result = {}
    for phase in list(PHASES)[1:]:
        deltas = [difference(run["samples"]["baseline"]["groups"], run["samples"][phase]["groups"])
                  for run in (control, capture)]
        result[phase] = difference(*deltas)
    result["oneToMany"] = difference(result["one"], result["many"])
    result["manyToDrained"] = difference(result["many"], result["drained"])
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("probe_directory", type=Path)
    parser.add_argument("dist", type=Path)
    parser.add_argument("--pairs", type=int, choices=(1, 2, 4), default=2)
    args = parser.parse_args()
    command = ["bash", Path(__file__).with_name("run_cef_output.sh"), "wrapper",
               args.probe_directory.resolve(), args.dist.resolve()]
    result = {"suite": "cef-viewport-retention", "schema": 1, "arch": platform.machine(),
              "kernel": platform.release(), "viewport": [320, 240], "occluded": True,
              "order": [], "runs": [], "pairedDeltas": []}
    for index in range(args.pairs):
        pair = {}
        order = ("control", "capture") if index % 2 == 0 else ("capture", "control")
        for mode in order:
            print(f"CEF retention pair {index + 1}, {mode}", file=sys.stderr, flush=True)
            pair[mode] = trial(command, mode)
            result["order"].append(mode)
            result["runs"].append(pair[mode])
        result["pairedDeltas"].append(paired(pair["control"], pair["capture"]))
    print(json.dumps(result, allow_nan=False))


if __name__ == "__main__":
    main()
