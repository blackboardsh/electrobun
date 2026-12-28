"""Packaged Spark launches on a dedicated, cookie-protected Xvfb server."""
import ctypes
import os
from pathlib import Path
import re
import secrets
import select
import subprocess
import time

import studio


def identity(stat, launcher):
    # /proc/<pid>/stat can contain spaces or ')' in the command name.
    fields = stat.rsplit(")", 1)[1].split()
    if fields[0] in ("X", "Z") or list(map(int, fields[1:4])) != [launcher] * 3:
        raise RuntimeError("Spark is not a live child in the launcher's private session")
    return int(fields[19])  # field 22: process start in clock ticks


def verify_child(process, pid, binary):
    root = Path("/proc") / str(pid)
    if pid <= 1 or process.poll() is not None or not (root / "exe").samefile(binary):
        raise RuntimeError("Unexpected Spark executable or dead launcher")
    return identity((root / "stat").read_text(), process.pid)


def switches(status):
    counts = dict(re.findall(r"^(nonvoluntary|voluntary)_ctxt_switches:\s*(\d+)$", status, re.M))
    return int(counts["voluntary"]), int(counts["nonvoluntary"])


def thread_counts(root):
    result = {}
    for task in (root / "task").iterdir():
        try:
            start = (task / "stat").read_text().rsplit(")", 1)[1].split()[19]
            result[task.name, start] = switches((task / "status").read_text())
        except (FileNotFoundError, ProcessLookupError):
            continue  # The thread exited during enumeration.
    return result


def switch_rates(before, after, elapsed):
    shared = before.keys() & after.keys()
    if not shared:
        raise RuntimeError("No Spark threads survived the idle interval")
    changes = [sum(after[key][n] - before[key][n] for key in shared) for n in (0, 1)]
    if min(changes) < 0:
        raise RuntimeError("Unexpected decreasing context switch counter")
    return {"voluntary_switches_per_s": changes[0] / elapsed,
            "involuntary_switches_per_s": changes[1] / elapsed,
            "context_switches_per_s": sum(changes) / elapsed}


def memory_bytes(rollup):
    fields = dict(re.findall(r"^(Rss|Pss):\s*(\d+) kB$", rollup, re.M))
    return {key.lower() + "_bytes": int(fields[key]) * 1024 for key in ("Rss", "Pss")}


def idle(pid, seconds, evidence):
    # Use the process CPU clock for sub-tick resolution across all threads.
    root = Path("/proc") / str(pid)
    clock = ctypes.c_int()
    error = ctypes.CDLL(None).clock_getcpuclockid(pid, ctypes.byref(clock))
    if error:
        raise OSError(error, os.strerror(error))
    before = thread_counts(root)
    start = time.monotonic()
    cpu = time.clock_gettime_ns(clock.value)
    time.sleep(seconds)
    consumed = time.clock_gettime_ns(clock.value) - cpu
    elapsed = time.monotonic() - start
    after = thread_counts(root)
    evidence.update(elapsedSeconds=elapsed, joinedThreads=len(after.keys() - before.keys()),
                    departedThreads=len(before.keys() - after.keys()))
    return {"cpu_percent": consumed / 1e7 / elapsed, **switch_rates(before, after, elapsed),
            **memory_bytes((root / "smaps_rollup").read_text())}


def start_display(work):
    # The server reads cookies at startup, before -displayfd assigns its
    # number. Register the same cookie for that number for client lookup.
    auth = work / "Xauthority"
    auth.touch(mode=0o600)
    cookie = secrets.token_hex(16)

    def authorize(number):
        subprocess.run(["xauth", "-q", "-f", auth], input=f"add :{number} . {cookie}\n",
                       text=True, check=True, timeout=5, stdout=subprocess.DEVNULL)

    authorize(0)
    read_fd, write_fd = os.pipe()
    with os.fdopen(read_fd, "rb") as reader, os.fdopen(write_fd, "wb") as writer:
        server = subprocess.Popen(["Xvfb", "-displayfd", str(write_fd), "-auth", auth,
                                   "-noreset", "-nolisten", "tcp", "-screen", "0", "1600x1000x24"],
                                  pass_fds=(write_fd,), stdout=subprocess.DEVNULL)
        writer.close()
        try:
            if not select.select([reader], [], [], 10)[0]:
                raise RuntimeError("Xvfb failed to start")
            number = reader.readline(12).strip()
            if not number.isdigit() or server.poll() is not None:
                raise RuntimeError("Xvfb failed to provide a private display")
            authorize(int(number))
            return server, ":" + number.decode(), str(auth)
        except BaseException:
            server.kill()
            server.wait()
            raise


def title_of(window):
    name = window.get_wm_name()
    return name.decode("ascii", errors="replace") if isinstance(name, bytes) else name


def input_window(display, pid):
    from Xlib import X, Xatom
    owner = display.intern_atom("_NET_WM_PID")
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        for window in display.screen().root.query_tree().children:
            prop = window.get_full_property(owner, Xatom.CARDINAL)
            if not prop or list(prop.value) != [pid] or title_of(window) != "Spark probe 0":
                continue
            candidates = []
            for child in window.query_tree().children:
                geometry = child.get_geometry()
                if geometry.depth != 0 or min(geometry.width, geometry.height) < 100:
                    continue  # NativeWrapper's full-size InputOnly X11 sibling.
                attrs = child.get_attributes()
                mask = X.ButtonPressMask | X.KeyPressMask
                if attrs.map_state == X.IsViewable and attrs.all_event_masks & mask == mask:
                    candidates.append(child)
            if len(candidates) == 1:
                window.change_attributes(event_mask=X.PropertyChangeMask)
                display.sync()
                return window, candidates[0]
        time.sleep(0.01)
    raise RuntimeError("No unique mapped Spark input layer with matching _NET_WM_PID")


def await_title(display, window, sequence):
    expected = f"Spark probe {sequence}"
    deadline = time.monotonic() + (15 if sequence == 1 else 5)
    while time.monotonic() < deadline:
        remaining = max(0, deadline - time.monotonic())
        if not display.pending_events() and not select.select([display], [], [], remaining)[0]:
            break
        while display.pending_events():
            event = display.next_event()
            if getattr(event, "window", None) == window:
                title = title_of(window)
                if title == expected:
                    return
                if title != f"Spark probe {sequence - 1}":
                    raise RuntimeError(f"Unexpected Spark input acknowledgement: {title!r}")
    raise RuntimeError(f"Missing Spark input acknowledgement {sequence}")


def interact(display, pid, editor, start, durations):
    from Xlib import X, XK
    from Xlib.protocol import event
    window, target = input_window(display, pid)
    fields = dict(window=target, root=display.screen().root, child=X.NONE,
                  root_x=50, root_y=50, event_x=50, event_y=50, time=X.CurrentTime, same_screen=1)

    def key(name, state=0):
        code = display.keysym_to_keycode(XK.string_to_keysym(name))
        if not code:
            raise RuntimeError(f"Missing X11 key {name}")
        target.send_event(event.KeyPress(detail=code, state=state, **fields), event_mask=X.KeyPressMask)
        target.send_event(event.KeyRelease(detail=code, state=state, **fields), event_mask=X.KeyReleaseMask)

    if editor:
        # Position through the editor's own key handling, never global focus
        # or XTest. The guest rejects insertions anywhere except entry_1000.
        key("Home", X.ControlMask)
        for _ in range(1000):
            key("Down")
    for n in studio.INPUT_SEQUENCE:
        if n > 1:
            time.sleep(0.033)
        dispatch = time.monotonic()
        if editor:
            key("x")
        else:
            target.send_event(event.ButtonPress(detail=1, state=0, **fields), event_mask=X.ButtonPressMask)
            target.send_event(event.ButtonRelease(detail=1, state=X.Button1Mask, **fields),
                              event_mask=X.ButtonReleaseMask)
        display.flush()
        await_title(display, window, n)
        received = time.monotonic()
        if n == 1:
            first_ms = (received - start) * 1000
        else:
            durations.append((received - dispatch) * 1000)
    return studio.ack_metrics(first_ms, durations)


class Runner:
    def __init__(self, work, instrument):
        self.work = work
        self.editor = instrument == studio.EDITOR
        self.display = None

    def __enter__(self):
        from Xlib.display import Display
        self.server, name, auth = start_display(self.work)
        try:
            # python-xlib reads XAUTHORITY at connection time. Never fall
            # through to the caller's display if the private server fails.
            old = os.environ.get("XAUTHORITY")
            try:
                os.environ["XAUTHORITY"] = auth
                self.display = Display(name)
            finally:
                if old is None:
                    os.environ.pop("XAUTHORITY")
                else:
                    os.environ["XAUTHORITY"] = old
            home = self.work / "home"
            home.mkdir(mode=0o700)
            self.env = dict(os.environ, DISPLAY=name, XAUTHORITY=auth, GDK_BACKEND="x11", GDK_SCALE="1",
                            LIBGL_ALWAYS_SOFTWARE="1", HOME=str(home), XDG_RUNTIME_DIR=str(home),
                            XDG_CONFIG_HOME=str(home / "config"), XDG_DATA_HOME=str(home / "data"),
                            XDG_CACHE_HOME=str(home / "cache"), NO_AT_BRIDGE="1",
                            DBUS_SESSION_BUS_ADDRESS="unix:path=" + str(home / "no-session-bus"))
            for key in ("WAYLAND_DISPLAY", "SESSION_MANAGER", "HOP_UI_PROFILE"):
                self.env.pop(key, None)
            return self
        except BaseException:
            self.__exit__(None, None, None)
            raise

    def __exit__(self, *_):
        try:
            if self.display:
                self.display.close()
        finally:
            self.server.terminate()
            try:
                self.server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.server.kill()
                self.server.wait()

    def run(self, app, cpu, seconds, input_ms, evidence):
        if self.server.poll() is not None:
            raise RuntimeError("Lost private Xvfb server")
        folder = app / "bin"
        env = dict(self.env, HOP_FORCE_CPU="1" if cpu else "0")
        if not cpu:
            # Older Spark kits can present through Vulkan on software Mesa.
            # LIBGL_ALWAYS_SOFTWARE affects GL only. Exercise driverless
            # fallback on both kits without bypassing the renderer probe.
            env["VK_DRIVER_FILES"] = "/nonexistent"
            evidence["vkDriverFiles"] = env["VK_DRIVER_FILES"]
        start = time.monotonic()
        process = subprocess.Popen([folder / "launcher"], cwd=folder, start_new_session=True,
                                   env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            # Software Mesa is rejected by the component renderer. Require
            # actual bitmap submission even when testing automatic fallback.
            pid, values = studio.await_mount(process.stdout, start, cpu=True, timeout=40)
            stamp = verify_child(process, pid, folder / "spark")
            evidence.update(display="Xvfb", renderer="software", marker="Thunder CPU UI")
            if input_ms is not None:
                values.update(interact(self.display, pid, self.editor, start, input_ms))
            else:
                time.sleep(studio.SETTLE_SECONDS)
                if seconds:
                    values.update(idle(pid, seconds, evidence))
            if verify_child(process, pid, folder / "spark") != stamp or self.server.poll() is not None:
                raise RuntimeError("Lost Spark launch identity or display")
            return values
        finally:
            studio.stop_group(process)
