"""Decode one macOS Spark process's Metal trace into JSON Lines.

HOP_UI_METAL_TIMING=1 App.app/Contents/MacOS/launcher 2>metal.log
python3 metal.py <metal.log

Record stderr continuously. The two asynchronous events can arrive out of
order or be missing at exit. Frame numbers are local to each presenter
lifetime. Times are monotonic seconds, durations milliseconds. submit_s is
sampled before installing callbacks and committing, not an input timestamp.
A zero presentedTime records a known skip. Missing presentation callbacks
or gaps in frame numbers break the pacing series.
"""
from collections import Counter
import json
from math import ceil, isfinite
from statistics import median
import sys


COMMAND_METRICS = ("drawable_wait_ms", "encode_ms", "submit_to_gpu_start_ms", "gpu_ms")
INPUT_METRICS = ("dispatch_to_submit_ms", *COMMAND_METRICS, "dispatch_to_gpu_end_ms", "dispatch_to_present_ms")
FIRST_COMMAND_METRICS = (*COMMAND_METRICS, "acquire_to_gpu_end_ms")


def frames(lines):
    pending = {}
    for line in lines:
        _, marker, rest = line.partition("[hop-metal] ")
        if not marker:
            continue
        fields = dict(token.split("=", 1) for token in rest.split())
        key = int(fields.pop("stream")), int(fields.pop("frame"))
        row = pending.setdefault(key, {})
        if row.keys() & fields.keys():
            raise ValueError("Duplicate Metal event. Use one process per log.")
        row.update((name, float(value)) for name, value in fields.items())

    previous = None
    last_shown = 0
    for (stream, frame), row in sorted(pending.items()):
        def elapsed(name, start, end):
            a, b = row.get(start, 0), row.get(end, 0)
            if 0 < a <= b:
                row[name] = round((b - a) * 1000, 6)

        elapsed("drawable_wait_ms", "acquire_s", "acquired_s")
        elapsed("encode_ms", "acquired_s", "submit_s")
        if row.get("completed") == 1:
            elapsed("gpu_ms", "gpu_start_s", "gpu_end_s")
        # A known skip leaves the previous drawable on screen. A missing
        # callback or an impossible timestamp breaks the interval instead.
        if previous != (stream, frame - 1):
            last_shown = 0
        previous = stream, frame
        shown = row.get("presented_s")
        if shown is None:
            row["presentation"] = "missing"
            last_shown = 0
        elif shown == 0:
            row["presentation"] = "skipped"
        elif (not isfinite(shown) or shown <= last_shown or shown <= row.get("submit_s", 0)
              or ("gpu_ms" in row and shown < row["gpu_end_s"])):
            row["presentation"] = "invalid"
            last_shown = 0
        else:
            row["presentation"] = "shown"
            if row.get("completed") == 1:
                elapsed("submit_to_present_ms", "submit_s", "presented_s")
            if last_shown:
                row["present_interval_ms"] = round((shown - last_shown) * 1000, 6)
            last_shown = shown
        yield dict(stream=stream, frame=frame, **row)


def command_phases(frame):
    """Keep valid CPU timings even if the device supplies no usable GPU clock."""
    acquire, acquired = frame.get("acquire_s", 0), frame.get("acquired_s", 0)
    submit = frame.get("submit_s", 0)
    if (frame.get("completed") != 1 or not 0 < acquire <= acquired <= submit or not isfinite(submit)):
        return None
    result = {"drawable_wait_ms": frame["drawable_wait_ms"], "encode_ms": frame["encode_ms"]}
    start, end = frame.get("gpu_start_s", 0), frame.get("gpu_end_s", 0)
    if submit <= start < end and isfinite(end):
        result["submit_to_gpu_start_ms"] = round((start - submit) * 1000, 6)
        result["gpu_ms"] = frame["gpu_ms"]
    return result


def first_command(trace):
    """The presenter's frame counter starts at one. Never substitute a later frame."""
    first = next((f for f in trace if f["frame"] == 1), None)
    if first is None:
        return {"status": "missing"}
    sample = {"frame": 1, "presentation": first["presentation"]}
    phases = command_phases(first)
    if phases is None:
        sample["status"] = "invalid" if "completed" in first else "missing"
        return sample
    sample.update(phases, status="observed")
    if "gpu_ms" in phases:
        sample["acquire_to_gpu_end_ms"] = round((first["gpu_end_s"] - first["acquire_s"]) * 1000, 6)
    if "submit_to_present_ms" in first:
        sample["submit_to_present_ms"] = first["submit_to_present_ms"]
    return sample


def summarize_pacing(trace):
    """Summarize one presenter's whole trace, independent of input attribution."""
    statuses = Counter(shown=0, skipped=0, missing=0, invalid=0)
    statuses.update(row["presentation"] for row in trace)
    intervals = sorted(row["present_interval_ms"] for row in trace if "present_interval_ms" in row)
    timing = {"samples": len(intervals)}
    if intervals:
        timing.update(p50=median(intervals), p95=intervals[ceil(.95 * len(intervals)) - 1], max=intervals[-1])
    return {
        "firstCommand": first_command(trace),
        "presentation": statuses,
        "missingFrameIds": sum(b["frame"] - a["frame"] - 1 for a, b in zip(trace, trace[1:])),
        "missingCompletions": sum("completed" not in row for row in trace),
        "failedCompletions": sum(row.get("completed") == 0 for row in trace),
        "present_interval_ms": timing,
    }


def input_frames(lines, boundaries, *, pacing=None):
    """Associate frames by time only. The trace has no guest state identifiers."""
    trace = list(frames(lines))
    if len({f["stream"] for f in trace}) != 1:
        raise ValueError("Expected one Metal UI stream for the input fixture")
    if pacing is not None:
        pacing.update(summarize_pacing(trace))
    for i, (start, end) in enumerate(zip(boundaries, boundaries[1:]), 1):
        if not 0 < start < end or not isfinite(end):
            raise ValueError("Invalid dispatch timing window")
        # Never credit a frame already acquiring a drawable at dispatch.
        rows = [f for f in trace if start <= f.get("acquire_s", 0) < end]
        sample = {"input": i, "dispatch_s": start, "candidates": len(rows)}
        if len(rows) != 1:
            sample["status"] = "ambiguous" if rows else "missing"
            yield sample
            continue
        frame, = rows
        sample["frame"] = frame["frame"]
        phases = command_phases(frame)
        if phases is None or frame["submit_s"] >= end:
            sample["status"] = "invalid"  # Includes work spanning two dispatches.
            yield sample
            continue
        sample.update(phases, status="observed")
        sample["dispatch_to_submit_ms"] = round((frame["submit_s"] - start) * 1000, 6)
        if "gpu_ms" in phases:
            sample["dispatch_to_gpu_end_ms"] = round((frame["gpu_end_s"] - start) * 1000, 6)
        if frame["presentation"] != "shown":
            sample["presentation"] = frame["presentation"]
        else:
            presented = frame["presented_s"]
            sample["presentation"] = "reported"
            sample["presented_s"] = presented
            sample["dispatch_to_present_ms"] = round((presented - start) * 1000, 6)
        yield sample


def summarize_inputs(launches):
    """Exclude the initial interaction. Keep missing timings out of aggregates."""
    steady = [rows[1:] for rows in launches]
    intervals = Counter(observed=0, missing=0, ambiguous=0, invalid=0)
    presentation = Counter(reported=0, missing=0, skipped=0, invalid=0)
    for rows in steady:
        intervals.update(r["status"] for r in rows)
        presentation.update(r["presentation"] for r in rows if "presentation" in r)
    summary = {
        "association": "temporal",
        "intervals": intervals,
        "presentation": presentation,
    }
    for key in INPUT_METRICS:
        batches = [sorted(r[key] for r in rows if key in r) for rows in steady]
        batches = [b for b in batches if b]
        result = {"samples": sum(map(len, batches)), "launches": len(batches)}
        if batches:
            result["p50"] = median(median(b) for b in batches)
            result["p95"] = median(b[ceil(.95 * len(b)) - 1] for b in batches)
        summary[key] = result
    return summary


if __name__ == "__main__":
    count = 0
    for event in frames(sys.stdin):
        print(json.dumps(event, allow_nan=False))
        count += 1
    if not count:
        sys.exit("No [hop-metal] events. Use HOP_UI_METAL_TIMING=1 with a Metal UI.")
