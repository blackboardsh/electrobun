"""Windows companion for studio.py. See windows.md for requirements and units."""
import math
import os
from pathlib import Path
import subprocess
import sys

import studio


def parse(output, fixture, cpu, idle, input_ms, evidence):
    """Validate the private probe protocol before adding a sample to comparisons."""
    values, replies, renderer = {}, [], None
    method = mount_method = None
    required = {"spawn_ms", "mount_ms", "mounted_view_ms"}
    if cpu:
        required.add("bitmap_submit_ms")
    elif fixture != "studio":
        required.add("hit_ready_ms")
    if idle:
        required.update(("idle_ms", "cpu_percent", "rss_bytes", "private_commit_bytes"))
    if fixture == "editor":
        required.add("caret_ready_ms")

    def number(text):
        value = float(text)
        if not math.isfinite(value) or value < 0:
            raise ValueError("Invalid Windows measurement")
        return value

    for line in output.splitlines():
        key, *fields = line.split()
        if key == "ack":
            sequence, duration, timestamp = fields
            replies.append((int(sequence), number(duration), number(timestamp)))
        elif key == "ack_method" and method is None:
            method, = fields
        elif key == "mount_method" and mount_method is None:
            mount_method, = fields
        elif key == "renderer" and renderer is None:
            renderer, = fields
        elif key in required | {"bitmap_submit_ms", "d3d12_submit_ms"} and key not in values:
            value, = fields
            values[key] = number(value)
        else:
            raise ValueError(f"Unexpected Windows probe record {key}")
    if not required.issubset(values):
        raise ValueError(f"Missing Windows measurements {required.difference(values)}")
    if renderer not in ("cpu", "d3d12", "mixed", "unknown") or (cpu and renderer != "cpu"):
        raise ValueError("Unexpected Windows renderer")
    if mount_method != (None if cpu else "visible-hwnd-v1"):
        raise ValueError("Unexpected Windows mount method")
    if max(values["spawn_ms"], values["mount_ms"]) > values["mounted_view_ms"]:
        raise ValueError("Windows view observed before launch markers")
    # Auto may fall back mid-run. Preserve actual observations without
    # comparing a changing set of metrics across kits, modes or samples.
    markers, late = {}, []
    for name, backend in (("bitmap_submit_ms", "cpu"), ("d3d12_submit_ms", "d3d12")):
        observed = renderer in (backend, "mixed")
        if name in values:
            if not observed or values[name] > values["mounted_view_ms"]:
                raise ValueError("Inconsistent Windows submission marker")
            if not cpu:
                markers[name] = values.pop(name)
        elif observed:
            # The final pipe drain updates the renderer but cannot provide
            # a submission timestamp for evidence first read after mount.
            late.append(backend)
    if idle:
        if not values["idle_ms"] or not values["rss_bytes"]:
            raise ValueError("Invalid idle observation")
        evidence["idleMs"] = values.pop("idle_ms")
    expected = [] if fixture == "studio" else studio.INPUT_SEQUENCE
    if [n for n, _, _ in replies] != expected:
        raise ValueError("Unexpected Windows input acknowledgement sequence")
    if method != ("wm-gettext-v1" if replies else None):
        raise ValueError("Unexpected Windows acknowledgement method")
    if replies:
        hit = values.get("hit_ready_ms", values["mounted_view_ms"])
        if hit < values["mounted_view_ms"]:
            raise ValueError("Hit test preceded the visible Windows view")
        previous = values.get("caret_ready_ms", hit)
        if previous < hit:
            raise ValueError("Invalid Windows editor setup time")
        for _, duration, timestamp in replies:
            if duration >= 3000 or duration > timestamp - previous + 0.00001:
                raise ValueError("Invalid Windows acknowledgement timing")
            previous = timestamp
        input_ms[:] = [duration for _, duration, _ in replies[1:]]
        values.update(studio.ack_metrics(replies[0][2], input_ms))
        evidence["ackMethod"] = method
        evidence["ackSinceLaunchMs"] = [timestamp for _, _, timestamp in replies]
    evidence.update(renderer=renderer, startupMarkers=markers)
    if not cpu:
        evidence.update(mountMethod=mount_method, lateRenderers=late)
    return values


class Runner:
    def __init__(self, work, instrument):
        self.work = work
        self.probe = work / "windows_driver.exe"
        self.fixture = {None: "studio", studio.INPUT: "input", studio.EDITOR: "editor"}[instrument]

    def __enter__(self):
        subprocess.run(["cl.exe", "/nologo", "/std:c++17", "/EHsc", "/O2", "/MT",
                        Path(__file__).with_name("windows_driver.cpp"), "user32.lib", "psapi.lib"],
                       cwd=self.work, check=True, timeout=90, stdout=sys.stderr)
        return self

    def __exit__(self, *args):
        pass  # studio.py owns the enclosing temporary directory.

    def run(self, app, cpu, seconds, input_ms, evidence):
        idle = math.ceil(seconds * 1000)
        if idle >= 0xffffffff:
            raise ValueError("Idle duration exceeds Windows wait limit")
        settle = int(studio.SETTLE_SECONDS * 1000) if self.fixture == "studio" else 0
        env = dict(os.environ, ELECTROBUN_SPARK_RENDERER_DIAGNOSTICS="1", HOP_FORCE_CPU="1" if cpu else "0")
        for name in ("TEMP", "TMP", "APPDATA", "LOCALAPPDATA", "USERPROFILE"):
            folder = self.work / name
            folder.mkdir(exist_ok=True)
            env[name] = str(folder)
        try:
            result = subprocess.run([self.probe, app / "bin", self.fixture, str(idle), str(settle),
                                     "cpu" if cpu else "auto"], cwd=self.work, env=env, check=True,
                                    timeout=120 + seconds, stdout=subprocess.PIPE, text=True)
        except subprocess.CalledProcessError as error:
            # Only the probe's measurement records reach stdout. Never parse
            # partial results or rerun a failed sample.
            print(f"Windows {self.fixture} failed for {app.relative_to(self.work)}. "
                  f"Probe records before failure:\n{error.stdout or '(none)'}", file=sys.stderr)
            raise
        return parse(result.stdout, self.fixture, cpu, bool(idle), input_ms, evidence)
