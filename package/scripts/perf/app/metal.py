"""Decode one macOS Spark process's Metal trace into JSON Lines.

HOP_UI_METAL_TIMING=1 App.app/Contents/MacOS/launcher 2>metal.log
python3 metal.py <metal.log

Record stderr continuously. The two asynchronous events can arrive out of
order or be missing at exit. Frame numbers are local to each presenter
lifetime. Times are monotonic seconds, durations milliseconds. submit_s is
sampled before installing callbacks and committing, not an input timestamp.
Frames without a positive presentedTime do not contribute to pacing.
"""
import json
import sys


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

    last = {}
    for (stream, frame), row in sorted(pending.items()):
        def elapsed(name, start, end):
            a, b = row.get(start, 0), row.get(end, 0)
            if 0 < a <= b:
                row[name] = round((b - a) * 1000, 6)

        elapsed("drawable_wait_ms", "acquire_s", "acquired_s")
        elapsed("encode_ms", "acquired_s", "submit_s")
        if row.get("completed") == 1:
            elapsed("gpu_ms", "gpu_start_s", "gpu_end_s")
            elapsed("submit_to_present_ms", "submit_s", "presented_s")
        shown = row.get("presented_s", 0)
        if shown > last.get(stream, 0):
            if stream in last:
                row["present_interval_ms"] = round((shown - last[stream]) * 1000, 6)
            last[stream] = shown
        yield dict(stream=stream, frame=frame, **row)


if __name__ == "__main__":
    count = 0
    for event in frames(sys.stdin):
        print(json.dumps(event, allow_nan=False))
        count += 1
    if not count:
        sys.exit("No [hop-metal] events. Use HOP_UI_METAL_TIMING=1 with a Metal UI.")
