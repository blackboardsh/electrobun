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


def sample(launcher, bun, seconds):
    start, before = snapshot(launcher)
    time.sleep(seconds)
    end, after = snapshot(launcher)
    end_memory(after)
    hz = os.sysconf("SC_CLK_TCK")
    values, reason = summarize(before, after, end - start, hz, launcher, bun)
    return values, dict(start=before, end=after, elapsedSeconds=end - start,
                        clockTicksPerSecond=hz, limitation=reason)
