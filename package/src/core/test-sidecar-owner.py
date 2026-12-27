"""Run on POSIX with the already built launcher and matching supervisor."""
import fcntl
import json
import os
import platform
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def released(path):
    with path.open("r") as lease:
        try:
            fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            return False


def exercise(root, launcher, library, mode):
    program = root / "bin"
    resources = root / "Resources"
    helper = resources / "sidecars" / "probe"
    helper.mkdir(parents=True)
    program.mkdir()
    shutil.copy2(library, program / library.name)
    shutil.copy2(root.parent / "fixture", program / "main")
    shutil.copy2(program / "main", helper / "witness")
    shutil.copy2(launcher, program / "launcher")
    metadata = {"mainProcess": "zig"}
    if mode == "oversized":
        metadata["long"] = "x" * 1048576
    elif mode != "legacy":
        metadata["sidecarOwnerVersion"] = 2 if mode == "unsupported" else 1
    (resources / "build.json").write_text(json.dumps(metadata))
    (resources / "legacy").write_text('{"mainProcess":"zig"}')
    (resources / "version.json").write_text('{"channel":"dev"}')
    target = ("macos" if sys.platform == "darwin" else "linux") + (
        "-arm64" if platform.machine() in ("arm64", "aarch64") else "-x64")
    manifest = {"schemaVersion": 1, "target": target, "sidecars": {"probe": {
        "runtime": "binary", "executable": "probe/witness",
        "launch": {"allowArgs": True, "env": []}}}}
    (resources / "sidecars" / "sidecars.json").write_text(json.dumps(manifest))
    (resources / "replacement").write_text(json.dumps(manifest))
    direct = mode in ("oversized", "missing", "unsupported")
    if mode == "missing":
        # Simulate a legacy launcher with no owner role. It must never be
        # started by the runtime, even with paired metadata.
        (program / "launcher").unlink()
        (program / "launcher").write_text("#!/bin/sh\ntouch attempted\nexit 1\n")
        (program / "launcher").chmod(0o700)
    start = program / ("main" if direct else "launcher")
    env = {**os.environ, "PRIVATE_HOST_VALUE": "not forwarded"}
    env.pop("ELECTROBUN_SIDECAR_OWNER_V1", None)
    result = subprocess.run([start, "./" + library.name, mode], cwd=program, env=env,
                            stdout=subprocess.PIPE, timeout=12, text=True)
    assert result.returncode == (128 + signal.SIGKILL if mode in ("crash", "fork") else 0), result
    assert not (program / "attempted").exists()
    if mode in ("unsupported", "missing", "replaced", "downgrade"):
        # This branch asserts a denied Start in the child. No live helper
        # reaches the readiness path or acquires a lease.
        assert "ready " not in result.stdout
        assert not any((helper / name).exists() for name in ("one", "two"))
        if mode in ("replaced", "downgrade"):
            assert "generation rejected" in result.stdout
        print(mode, "denied")
        return
    assert "ready " in result.stdout
    if mode == "restart":
        assert "replacement generation ok" in result.stdout
    assert all(released(helper / name) for name in ("one", "two")), mode
    if mode == "fork":
        assert not released(program / "keeper"), "launcher waited for a fork-only descendant"
        deadline = time.monotonic() + 6
        while not released(program / "keeper"):
            assert time.monotonic() < deadline
            time.sleep(.02)
    print(mode, result.stdout.strip())


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="sidecar owner 雪 ") as tmp:
        root = Path(tmp)
        src = Path(__file__).resolve().parent
        cc = os.environ.get("CC", "cc")
        subprocess.run([cc, src / "sidecar_owner_fixture.c", "-o", root / "fixture", "-ldl"], check=True)
        variants = {"transport": []}
        if sys.platform == "linux":
            variants["transport-waitid"] = ["-DEB_TEST_FORCE_WAITID"]
        for name, flags in variants.items():
            subprocess.run([cc, "-pthread", *flags, src / "sidecar_owner_transport_test.c",
                            src / "sidecar_owner.c", src / "sidecar_spawn.c", "-o", root / name], check=True)
            subprocess.run([root / name], check=True, timeout=20)
        for case in ("legacy", "oversized", "missing", "unsupported", "normal", "external",
                     "replaced", "downgrade", "restart", "crash", "fork"):
            exercise(root / case, Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), case)
