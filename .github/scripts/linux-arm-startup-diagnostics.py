"""Branch-only Linux ARM reproduction; retain text evidence, never raw cores."""

import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import signal
import subprocess
import sys


def capture(command, timeout=60):
    try:
        result = subprocess.run(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace", timeout=timeout, check=False,
        )
        return result.returncode, result.stdout
    except subprocess.TimeoutExpired as error:
        output = error.stdout or ""
        if isinstance(output, bytes):
            output = output.decode("utf-8", errors="replace")
        return 124, output + "\nDiagnostic command timed out.\n"


def file_identity(path):
    with path.open("rb") as source:
        digest = hashlib.file_digest(source, "sha256").hexdigest()
    _, description = capture(["file", str(path)])
    return {"path": str(path), "size": path.stat().st_size,
            "sha256": digest, "file": description.strip()}


def collect_evidence(attempt_root, report_root, cores_root):
    identities = []
    executables = []
    for fixture in sorted(attempt_root.glob("electrobun-remote-template-runtime-*")):
        if not fixture.is_dir() or fixture.is_symlink():
            continue
        destination = report_root / fixture.name
        destination.mkdir()
        for path in fixture.iterdir():
            if path.is_file() and not path.is_symlink() and path.suffix in (".log", ".json"):
                shutil.copyfile(path, destination / path.name)
        for metadata in fixture.glob("build/**/build.json"):
            if metadata.is_file() and not metadata.is_symlink():
                saved = destination / metadata.relative_to(fixture)
                saved.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(metadata, saved)
        for executable in fixture.glob("build/**/bin/cottontail"):
            if executable.is_file() and not executable.is_symlink():
                executables.append(executable)
                for name in ("cottontail", "launcher", "libNativeWrapper.so", "libElectrobunCore.so"):
                    path = executable.parent / name
                    if path.is_file():
                        identities.append(file_identity(path))
    (report_root / "executables.json").write_text(json.dumps(identities, indent=2))
    expected_runtime_sha256 = os.environ.get("ELECTROBUN_DIAGNOSTIC_RUNTIME_SHA256")
    if expected_runtime_sha256:
        runtime_identities = [entry for entry in identities if Path(entry["path"]).name == "cottontail"]
        if not runtime_identities or any(entry["sha256"] != expected_runtime_sha256 for entry in runtime_identities):
            raise RuntimeError("Acceptance did not use the expected fixed Cottontail binary")

    cores = []
    for core in sorted(cores_root.glob("core.*")):
        if not core.is_file() or core.is_symlink():
            continue
        record = {"name": core.name, "size": core.stat().st_size}
        command = ["gdb", "--batch", "--nx",
                   "-iex", "set auto-load safe-path /nonexistent",
                   "-iex", "set debuginfod enabled off",
                   "-ex", "set pagination off",
                   "-ex", "set print frame-arguments none"]
        # %E records the exact executable path with '/' replaced by '!'. Unlike
        # %e, this is independent of the name of whichever thread crashed.
        encoded_executable = core.name.split(".", 3)[-1]
        crashed_executable = Path(encoded_executable.replace("!", "/"))
        record["executableFromCoreName"] = str(crashed_executable)
        matched = next((path for path in executables if path == crashed_executable), None)
        if matched is not None:
            command += [str(matched)]
            record["executable"] = str(matched)
        command += ["-c", str(core),
                    "-ex", "thread apply all bt 40",
                    "-ex", "info registers",
                    "-ex", "info sharedlibrary",
                    "-ex", "info proc mappings",
                    "-ex", "x/12i $pc"]
        status, output = capture(command)
        record["gdbStatus"] = status
        (report_root / (core.name + ".gdb.txt")).write_text(output)
        cores.append(record)
    (report_root / "cores.json").write_text(json.dumps(cores, indent=2))
    return cores


def main():
    if sys.platform != "linux" or platform.machine() not in ("aarch64", "arm64"):
        raise RuntimeError("This diagnostic requires native Linux ARM64")
    runner_temp = Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
    diagnostic_root = runner_temp / "electrobun-linux-arm-startup"
    if diagnostic_root.is_symlink() or not diagnostic_root.resolve().is_relative_to(runner_temp):
        raise RuntimeError("Diagnostic directory must stay within RUNNER_TEMP")
    reports = diagnostic_root / "reports"
    attempts = diagnostic_root / "attempts"
    cores = diagnostic_root / "cores"
    for directory in (reports, attempts, cores):
        directory.mkdir(parents=True, exist_ok=True)
    results = []
    for attempt in range(1, 21):
        attempt_root = attempts / f"{attempt:02d}"
        report_root = reports / f"{attempt:02d}"
        attempt_root.mkdir()
        report_root.mkdir()
        environment = {**os.environ, "TMPDIR": str(attempt_root),
                       "TMP": str(attempt_root), "TEMP": str(attempt_root)}
        print(f"START native Cottontail acceptance attempt {attempt}/20", flush=True)
        log_path = report_root / "acceptance.log"
        with log_path.open("w") as log:
            process = subprocess.Popen(
                ["node", "scripts/test-remote-web-app-template.mjs"],
                env=environment, stdout=log, stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            try:
                status = process.wait(timeout=300)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
                status = 124
                log.write("\nAcceptance diagnostic exceeded its 300-second deadline.\n")
        print(log_path.read_text(errors="replace"), end="", flush=True)
        core_reports = collect_evidence(attempt_root, report_root, cores)
        results.append({"attempt": attempt, "status": status, "cores": core_reports})
        (reports / "summary.json").write_text(json.dumps(results, indent=2))
        # Keep the first failure. A later success must never turn this job green.
        if status != 0 or core_reports:
            print(f"FAIL attempt {attempt}: exit={status}, cores={len(core_reports)}", flush=True)
            return 1
        print(f"PASS acceptance attempt {attempt}/20", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
