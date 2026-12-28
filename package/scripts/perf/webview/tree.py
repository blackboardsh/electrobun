"""Two snapshots of the Linux launcher, Bun and their live descendants."""
import os
from pathlib import Path
import re
import time


def read_stat(stat, page):
    # comm is parenthesized and can include spaces and closing parentheses.
    prefix, fields = stat.rsplit(")", 1)
    pid, name = prefix.split(" (", 1)
    fields = fields.split()
    if fields[0] in ("Z", "X"):
        return None
    return dict(pid=int(pid), name=name, parent=int(fields[1]), startTicks=int(fields[19]),
                cpuTicks=int(fields[11]) + int(fields[12]), rssBytes=int(fields[21]) * page)


def descendants(rows, root):
    selected = {root}
    while True:
        new = {row["pid"] for row in rows if row["parent"] in selected} - selected
        if not new:
            break
        selected.update(new)
    return sorted((r for r in rows if r["pid"] in selected), key=lambda r: r["pid"])


def snapshot(root):
    rows = []
    page = os.sysconf("SC_PAGE_SIZE")
    start = time.monotonic()
    for path in Path("/proc").glob("[0-9]*/stat"):
        try:
            row = read_stat(path.read_text(errors="replace"), page)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
        if row:
            rows.append(row)
    return (start + time.monotonic()) / 2, descendants(rows, root)


def end_memory(rows):
    # Restricted helpers can expose stat but deny access to smaps_rollup.
    for row in rows:
        base = Path("/proc") / str(row["pid"])
        try:
            rollup = (base / "smaps_rollup").read_text()
            pss = re.search(r"^Pss:\s*(\d+) kB$", rollup, re.M)
            current = read_stat((base / "stat").read_text(errors="replace"), os.sysconf("SC_PAGE_SIZE"))
            if pss and current and current["startTicks"] == row["startTicks"]:
                row["pssBytes"] = int(pss[1]) * 1024
        except OSError:
            continue


def summarize(before, after, elapsed, hz, launcher, bun):
    # Exclude unstable snapshots from the paired aggregate. Never substitute
    # a partial helper set, a reused PID or a missing PSS counter with zero.
    values = dict(tree_cpu_percent=None, tree_rss_sum_bytes=None, tree_pss_sum_bytes=None)
    ids = lambda rows: {(r["pid"], r["startTicks"], r["name"]) for r in rows}
    if ids(before) != ids(after):
        return values, "process membership changed"
    if not {launcher, bun}.issubset({r["pid"] for r in after}):
        return values, "missing launcher or Bun"
    # Linux truncates comm at 15 bytes, including WebKitWebProcess.
    if not any(r["name"].startswith("WebKitWebProces") for r in after):
        return values, "WebKit web process not identifiable"
    ticks = sum(r["cpuTicks"] for r in after) - sum(r["cpuTicks"] for r in before)
    if elapsed <= 0 or ticks < 0:
        raise RuntimeError("Invalid Linux CPU sample")
    values.update(tree_cpu_percent=100 * ticks / (hz * elapsed),
                  tree_rss_sum_bytes=sum(r["rssBytes"] for r in after))
    if not all("pssBytes" in r for r in after):
        return values, "PSS unavailable for at least one process"
    values["tree_pss_sum_bytes"] = sum(r["pssBytes"] for r in after)
    return values, None


def task_snapshot(root):
    # Linux's process status file contains only its leader's switch counters.
    # Bracket each per-thread status read with stat to detect recycled TIDs.
    def stamp(task):
        fields = (task / "stat").read_text(errors="replace").rsplit(")", 1)[1].split()
        if fields[0] in ("X", "Z"):
            raise ProcessLookupError()
        return int(fields[19])

    start = time.monotonic()
    tasks = root / "task"
    rows = {}
    try:
        for task in tasks.iterdir():
            birth = stamp(task)
            text = (task / "status").read_text(errors="replace")
            count = re.search(r"^voluntary_ctxt_switches:\s*(\d+)$", text, re.M)
            if not count:
                return start, {}, "missing voluntary context switch counter"
            if birth != stamp(task):
                return start, {}, "thread ID reused during snapshot"
            rows[task.name] = dict(startTicks=birth, voluntary=int(count[1]))
        if root.name not in rows or rows.keys() != {task.name for task in tasks.iterdir()}:
            return start, {}, "thread membership changed during snapshot"
    except PermissionError:
        return start, {}, "permission denied reading Bun threads"
    except (FileNotFoundError, ProcessLookupError):
        return start, {}, "Bun thread disappeared during snapshot"
    except (OSError, ValueError, IndexError) as error:
        return start, {}, f"invalid Bun thread data: {error}"
    return (start + time.monotonic()) / 2, rows, None


def voluntary_rate(before, after, elapsed):
    if not before or before.keys() != after.keys():
        return None, "thread membership changed across idle"
    if elapsed <= 0:
        return None, "invalid thread sampling interval"
    total = 0
    for tid, row in before.items():
        if row["startTicks"] != after[tid]["startTicks"]:
            return None, "thread ID reused across idle"
        diff = after[tid]["voluntary"] - row["voluntary"]
        if diff < 0:
            return None, "voluntary switch counter decreased"
        total += diff
    return total / elapsed, None


def sample(launcher, bun, seconds):
    root = Path("/proc") / str(bun)
    start, before = snapshot(launcher)
    t0, threads, first_error = task_snapshot(root)
    time.sleep(seconds)
    t1, current, last_error = task_snapshot(root)
    end, after = snapshot(launcher)
    end_memory(after)
    hz = os.sysconf("SC_CLK_TCK")
    values, reason = summarize(before, after, end - start, hz, launcher, bun)
    rate, issue = None, first_error or last_error
    if not issue:
        rate, issue = voluntary_rate(threads, current, t1 - t0)
    values["bun_voluntary_switches_per_s"] = rate
    return values, dict(start=before, end=after, elapsedSeconds=end - start,
                        bunThreads=dict(start=threads, end=current, elapsedSeconds=t1 - t0, limitation=issue),
                        clockTicksPerSecond=hz, limitation=reason)
