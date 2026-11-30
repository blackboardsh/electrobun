"""Branch-only beta.13 Go/CEF reproduction using the shipped native libraries."""

import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import signal
import subprocess
import sys
import tarfile
import time

TEST_IDS = ("go-webview-tag-playground-integration", "go-wgpu-tag-playground-integration")
PASS_MARKERS = (
    "[kitchen go] completed test: Webview Tag playground integration (Go) -> passed",
    "[kitchen go] completed test: WGPU Tag playground integration (Go) -> passed",
)


def repository():
    return Path(__file__).resolve().parents[2]


def reports_root():
    return Path(os.environ["RUNNER_TEMP"]).resolve(strict=True) / "electrobun-macos-go-cef" / "reports"


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def record_file(path):
    return {"path": str(path), "size": path.stat().st_size, "sha256": digest(path)}


def prepare():
    root = repository()
    reports = reports_root()
    reports.mkdir(parents=True, exist_ok=True)
    temporary = Path(os.environ["RUNNER_TEMP"])
    devkit = root / "package/dist"
    devkit.mkdir(parents=True, exist_ok=True)
    archives = [temporary / "beta13-mac-core/electrobun-core-darwin-arm64.tar.gz",
                temporary / "beta13-mac-cef/electrobun-cef-darwin-arm64.tar.gz"]
    subprocess.run(["tar", "-xzf", str(archives[0]), "-C", str(devkit)], check=True)
    # Accept a cef/ prefix or a bare framework root, then preserve framework
    # symlinks using macOS bsdtar.
    with tarfile.open(archives[1], "r:gz") as archive:
        names = [entry.name.removeprefix("./") for entry in archive]
    cef_root = devkit if any(name.startswith("cef/") for name in names) else devkit / "cef"
    cef_root.mkdir(parents=True, exist_ok=True)
    subprocess.run(["tar", "-xzf", str(archives[1]), "-C", str(cef_root)], check=True)
    manifest = json.loads((devkit / "native-devkit.json").read_text())
    if (manifest["product"]["version"] != "2.0.8-beta.13"
            or manifest["target"] != {"os": "macos", "arch": "arm64"}):
        raise RuntimeError("Unexpected devkit identity")
    framework = devkit / "cef/Chromium Embedded Framework.framework/Chromium Embedded Framework"
    if not framework.is_file():
        raise RuntimeError("Downloaded CEF archive does not contain the required framework")
    shutil.copyfile(devkit / "native-devkit.json", reports / "native-devkit.json")
    # Select existing tests only. Their functions, assertions, cleanup, run loop,
    # and the standard auto-run exit status remain exactly as shipped.
    selection = '''package main

func init() {
    selected := make([]goTest, 0, 2)
    for _, wanted := range []string{"go-webview-tag-playground-integration", "go-wgpu-tag-playground-integration"} {
        found := false
        for _, candidate := range goTests {
            if candidate.ID == wanted {
                selected = append(selected, candidate)
                found = true
                break
            }
        }
        if !found { panic("diagnostic test selection missing: " + wanted) }
    }
    goTests = selected
}
'''
    selector = root / "kitchen/src/go/zz_ci_diagnostic_selection.go"
    if selector.exists():
        raise RuntimeError("Refusing to replace an existing diagnostic selector")
    selector.write_text(selection)
    (reports / selector.name).write_text(selection)
    evidence = {"releaseRun": 46347512112, "tests": TEST_IDS,
                "archives": [record_file(path) for path in archives],
                "sources": [record_file(root / "kitchen/src/go/main.go"), record_file(selector)],
                "nativeFiles": [record_file(devkit / "libNativeWrapper.dylib"),
                                record_file(devkit / "libElectrobunCore.dylib"), record_file(framework)]}
    (reports / "input-identity.json").write_text(json.dumps(evidence, indent=2))
    print("Prepared beta.13 macOS ARM devkit; selected original Go Webview Tag and WGPU Tag tests.")


def lldb_command(debugger, text):
    import lldb
    result = lldb.SBCommandReturnObject()
    debugger.GetCommandInterpreter().HandleCommand(text, result)
    return "$ " + text + "\n" + (result.GetOutput() or "") + (result.GetError() or "")


def diagnose(debugger, command, result, internal_dict):
    """LLDB command: stop at the actual fault before Go's signal handler."""
    import lldb
    attempt = Path(os.environ["ELECTROBUN_DIAG_ATTEMPT"])
    binary = Path(os.environ["ELECTROBUN_DIAG_BINARY"])
    outcome = {"ok": False, "binary": str(binary)}
    process = None
    try:
        setup = lldb_command(debugger, "settings set target.load-script-from-symbol-file false")
        setup += lldb_command(debugger, 'settings set frame-format "frame #${frame.index}: ${frame.pc} ${module.file.basename}`${function.name}\\n"')
        (attempt / "debugger-setup.txt").write_text(setup)
        target = debugger.CreateTarget(str(binary))
        if not target.IsValid():
            raise RuntimeError("LLDB could not create the Go target")
        launch = target.GetLaunchInfo()
        launch.SetArguments([], False)
        launch.SetWorkingDirectory(str(binary.parent))
        environment = {**os.environ, "AUTO_RUN": "1", "AUTO_RUN_TEST_NAME": "", "ELECTROBUN_CONSOLE": "1"}
        launch.SetEnvironmentEntries([key + "=" + value for key, value in environment.items()], False)
        launch.AddOpenFileAction(1, str(attempt / "stdout.log"), False, True)
        launch.AddOpenFileAction(2, str(attempt / "stderr.log"), False, True)
        launch.SetLaunchFlags((launch.GetLaunchFlags() | lldb.eLaunchFlagDebug | lldb.eLaunchFlagStopAtEntry)
                              & ~lldb.eLaunchFlagDisableASLR)
        listener = lldb.SBListener("electrobun-go-cef-diagnostic")
        launch.SetListener(listener)
        debugger.SetAsync(False)
        error = lldb.SBError()
        process = target.Launch(launch, error)
        if error.Fail() or not process.IsValid():
            raise RuntimeError("LLDB launch failed: " + str(error))
        if process.GetState() != lldb.eStateStopped:
            raise RuntimeError("LLDB did not stop the target at entry")
        unix_signals = process.GetUnixSignals()
        for name in ("SIGSEGV", "SIGBUS", "SIGABRT", "SIGILL"):
            number = unix_signals.GetSignalNumberFromName(name)
            unix_signals.SetShouldStop(number, True)
            unix_signals.SetShouldNotify(number, True)
            unix_signals.SetShouldSuppress(number, False)
        for name in ("SIGURG", "SIGCHLD", "SIGPIPE"):
            number = unix_signals.GetSignalNumberFromName(name)
            unix_signals.SetShouldStop(number, False)
            unix_signals.SetShouldNotify(number, False)
            unix_signals.SetShouldSuppress(number, False)
        initial_stop = process.GetStopID()
        debugger.SetAsync(True)
        continued = process.Continue()
        if continued.Fail():
            raise RuntimeError("LLDB continue failed: " + str(continued))
        deadline = time.monotonic() + 180
        while time.monotonic() < deadline:
            # Consume state-change events so LLDB publishes the stopped state
            # before commands inspect registers or unwind the target threads.
            event = lldb.SBEvent()
            listener.WaitForEvent(1, event)
            state = process.GetState()
            if state in (lldb.eStateExited, lldb.eStateCrashed, lldb.eStateDetached):
                break
            if state == lldb.eStateStopped and process.GetStopID() != initial_stop:
                break
        else:
            outcome["timeout"] = True
            process.Stop()
            stop_deadline = time.monotonic() + 5
            while process.GetState() not in (lldb.eStateStopped, lldb.eStateExited, lldb.eStateCrashed):
                if time.monotonic() >= stop_deadline:
                    break
                listener.WaitForEvent(1, lldb.SBEvent())
        state = process.GetState()
        outcome["state"] = lldb.SBDebugger.StateAsCString(state)
        outcome["pid"] = process.GetProcessID()
        if state == lldb.eStateExited:
            outcome["exitStatus"] = process.GetExitStatus()
            outcome["exitDescription"] = process.GetExitDescription()
            combined = "\n".join((attempt / name).read_text(errors="replace")
                                  for name in ("stdout.log", "stderr.log"))
            outcome["passes"] = {marker: marker in combined for marker in PASS_MARKERS}
            outcome["ok"] = (not outcome.get("timeout") and process.GetExitStatus() == 0
                             and all(outcome["passes"].values()))
        else:
            outcome["threads"] = [{"id": thread.GetThreadID(), "reason": thread.GetStopReason(),
                                    "description": thread.GetStopDescription(1024)} for thread in process]
            commands = ["process status", "thread backtrace all", "register read",
                        "image list -o -f", "disassemble --pc --count 20"]
            (attempt / "backtrace.txt").write_text("\n".join(lldb_command(debugger, text) for text in commands))
    except Exception as error:
        outcome["error"] = str(error)
    finally:
        if process is not None and process.IsValid() and process.GetState() not in (lldb.eStateExited, lldb.eStateDetached):
            process.Kill()
        (attempt / "result.json").write_text(json.dumps(outcome, indent=2))
    if outcome["ok"]:
        result.PutCString("PASS: both original Go integration tests completed and process exited 0")
    else:
        result.SetError("Go CEF diagnostic failed; see result.json and backtrace.txt")


def __lldb_init_module(debugger, internal_dict):
    debugger.HandleCommand("command script add -f " + __name__ + ".diagnose electrobun-diag-run")


def run():
    root = repository()
    reports = reports_root()
    matches = list((root / "kitchen/build/matrix/go-cef/dev-macos-arm64").glob("*.app/Contents/MacOS/main"))
    if len(matches) != 1:
        raise RuntimeError("Expected exactly one built Go CEF Kitchen main")
    binary = matches[0].resolve(strict=True)
    resources = binary.parent.parent / "Resources"
    shutil.copyfile(resources / "build.json", reports / "build.json")
    (reports / "built-identity.json").write_text(json.dumps(
        [record_file(binary), record_file(binary.parent / "libElectrobunCore.dylib"),
         record_file(binary.parent / "libNativeWrapper.dylib")], indent=2))
    command_file = reports / "lldb-commands.txt"
    command_file.write_text("command script import " + json.dumps(str(Path(__file__).resolve())) + "\nelectrobun-diag-run\n")
    results = []
    for number in range(1, 21):
        attempt = reports / f"{number:02d}"
        attempt.mkdir()
        print(f"START Go CEF original integration pair {number}/20", flush=True)
        environment = {**os.environ, "ELECTROBUN_DIAG_BINARY": str(binary),
                       "ELECTROBUN_DIAG_ATTEMPT": str(attempt), "AUTO_RUN": "1", "AUTO_RUN_TEST_NAME": ""}
        with (attempt / "lldb.log").open("w") as log:
            child = subprocess.Popen(["xcrun", "lldb", "--batch", "--no-lldbinit", "-s", str(command_file)],
                                     env=environment, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            try:
                status = child.wait(timeout=220)
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()
                status = 124
        path = attempt / "result.json"
        outcome = json.loads(path.read_text()) if path.exists() else {"ok": False, "error": "LLDB produced no result"}
        outcome["attempt"] = number
        outcome["lldbStatus"] = status
        # Never use a debugger's successful exit to hide a failed/crashed app.
        if status != 0:
            outcome["ok"] = False
        results.append(outcome)
        (reports / "summary.json").write_text(json.dumps(results, indent=2))
        print((attempt / "lldb.log").read_text(errors="replace"), flush=True)
        if not outcome["ok"]:
            print(f"FAIL attempt {number}; preserving the first failure", flush=True)
            return 1
        print(f"PASS original integration pair {number}/20", flush=True)
    return 0


if __name__ == "__main__":
    if sys.platform != "darwin" or platform.machine() != "arm64":
        raise RuntimeError("This diagnostic requires native macOS ARM64")
    if sys.argv[1:] == ["prepare"]:
        prepare()
    elif sys.argv[1:] == ["run"]:
        raise SystemExit(run())
    else:
        raise SystemExit("Expected prepare or run")
