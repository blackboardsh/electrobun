"""Branch-only beta.13 Go/CEF reproduction and isolated native-wrapper validation."""

import hashlib
import json
import os
from pathlib import Path
import platform
import re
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


def rebuild_native():
    root = repository()
    source = root / "native-fix/package"
    devkit = root / "package/dist"
    reports = reports_root()
    temporary = reports.parent / "native-build"
    temporary.mkdir()
    run = lambda args, **kwargs: subprocess.run([str(arg) for arg in args], check=True, **kwargs)
    preserved = [devkit / name for name in ("libElectrobunCore.dylib", "libElectrobunUI.dylib", "libasar.dylib",
                 "cef/Chromium Embedded Framework.framework/Chromium Embedded Framework")]
    before = {str(path): digest(path) for path in preserved}
    versions = (source / "src/shared/cef-version.ts").read_text()
    cef_version = re.search(r"const CEF_VERSION = `([^`]+)`", versions).group(1)
    chromium = re.search(r"const CHROMIUM_VERSION = `([^`]+)`", versions).group(1)
    # Headers/static wrapper must match the original CEF binary, even if a
    # future source checkout changes its dependency pins.
    if versions != (root / "package/src/shared/cef-version.ts").read_text():
        raise RuntimeError("Native fix changed beta.13's CEF version")
    dependencies = (source / "src/shared/build-dependencies.ts").read_text()
    if dependencies != (root / "package/src/shared/build-dependencies.ts").read_text():
        raise RuntimeError("Native fix changed beta.13's build dependencies")
    dawn_version = re.search(r'"electrobun-dawn": "([^"]+)"', dependencies).group(1)
    base = re.search(r'BUILD_DEPENDENCIES_PUBLIC_BASE_URL\s*=\s*"([^"]+)"', dependencies).group(1)
    minimum = re.search(r'MACOS_DEPLOYMENT_TARGET = "([^"]+)"', (source / "scripts/macos-release.js").read_text()).group(1)
    cef_archive = temporary / "cef.tar.bz2"
    cef_url = f"https://cef-builds.spotifycdn.com/cef_binary_{cef_version}+chromium-{chromium}_macosarm64_minimal.tar.bz2"
    run(["curl", "-fL", "--retry", "5", "--retry-delay", "2", "--retry-all-errors", cef_url, "-o", cef_archive])
    cef = temporary / "cef"
    cef.mkdir()
    run(["tar", "-xjf", cef_archive, "--strip-components=1", "-C", cef])
    dawn_archive = temporary / "dawn.tar.gz"
    dawn_url = f"{base}/electrobun-dawn/releases/{dawn_version}/electrobun-dawn-darwin-arm64.tar.gz"
    run(["curl", "-fL", "--retry", "5", "--retry-all-errors", dawn_url, "-o", dawn_archive])
    checksum = temporary / "dawn.sha256"
    run(["curl", "-fL", "--retry", "5", "--retry-all-errors", dawn_url + ".sha256", "-o", checksum])
    expected = checksum.read_text().split()[0].lower()
    if not re.fullmatch(r"[a-f0-9]{64}", expected) or digest(dawn_archive) != expected:
        raise RuntimeError("Dawn dependency checksum mismatch")
    dawn = temporary / "dawn"
    dawn.mkdir()
    run(["tar", "-xzf", dawn_archive, "-C", dawn])
    headers = list(dawn.rglob("include/dawn/webgpu.h"))
    if len(headers) != 1:
        raise RuntimeError("Expected exactly one Dawn header directory")
    wrapper_build = cef / "build"
    run(["cmake", "-S", cef, "-B", wrapper_build, "-DPROJECT_ARCH=arm64", "-DCMAKE_OSX_ARCHITECTURES=arm64",
         "-DCMAKE_BUILD_TYPE=Release", f"-DCMAKE_OSX_DEPLOYMENT_TARGET={minimum}"])
    run(["cmake", "--build", wrapper_build, "--target", "libcef_dll_wrapper", "--parallel", "3"])
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    obj = temporary / "nativeWrapper.o"
    target_flags = ["-arch", "arm64", f"-mmacosx-version-min={minimum}"]
    run(["xcrun", "--sdk", "macosx", "clang++", "-c", source / "src/native/macos/nativeWrapper.mm", "-o", obj,
         *target_flags, "-g", "-fobjc-arc", "-fno-objc-msgsend-selector-stubs", f"-I{cef}",
         f"-I{headers[0].parent.parent}", "-std=c++20", "-isysroot", sdk])
    output = temporary / "libNativeWrapper.dylib"
    frameworks = [item for name in ("Cocoa", "WebKit", "QuartzCore", "Metal", "MetalKit", "UserNotifications", "Carbon")
                  for item in ("-framework", name)]
    run(["xcrun", "--sdk", "macosx", "clang++", *target_flags, "-g", "-o", output, obj, devkit / "libasar.dylib",
         *frameworks, f"-F{devkit / 'cef'}", "-weak_framework", "Chromium Embedded Framework",
         wrapper_build / "libcef_dll_wrapper/libcef_dll_wrapper.a", "-stdlib=libc++", "-shared",
         "-install_name", "@executable_path/libNativeWrapper.dylib", "-Wl,-rpath,@executable_path"])
    run(["xcrun", "dsymutil", output])
    original = record_file(devkit / "libNativeWrapper.dylib")
    shutil.copyfile(output, devkit / "libNativeWrapper.dylib")
    if any(digest(path) != before[str(path)] for path in preserved):
        raise RuntimeError("A preserved beta.13 native dependency changed")
    evidence = {"sourceCommit": subprocess.check_output(["git", "-C", str(source), "rev-parse", "HEAD"], text=True).strip(),
                "sources": [record_file(source / f"src/native/macos/{name}") for name in
                            ("nativeWrapper.mm", "pending_resize_queue.h", "pending_resize_queue.test.mm")],
                "archives": [record_file(cef_archive), record_file(dawn_archive)],
                "originalWrapper": original, "rebuiltWrapper": record_file(output), "preserved": before}
    (reports / "native-build-identity.json").write_text(json.dumps(evidence, indent=2))
    print("Replaced only libNativeWrapper.dylib; all beta.13 native dependencies retain their original hashes.")


def prepare_full():
    selector = repository() / "kitchen/src/go/zz_ci_diagnostic_selection.go"
    if selector.read_bytes() != (reports_root() / selector.name).read_bytes():
        raise RuntimeError("Diagnostic selector was changed unexpectedly")
    selector.unlink()
    print("Restored every original Go Kitchen test; only the generated selector was removed.")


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
        deadline = time.monotonic() + int(os.environ.get("ELECTROBUN_DIAG_TIMEOUT", "180"))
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
            markers = json.loads(Path(os.environ["ELECTROBUN_DIAG_MARKERS"]).read_text())
            outcome["passes"] = {marker: marker in combined for marker in markers}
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
        result.PutCString("PASS: all selected original Go tests completed and process exited 0")
    else:
        result.SetError("Go CEF diagnostic failed; see result.json and backtrace.txt")


def __lldb_init_module(debugger, internal_dict):
    debugger.HandleCommand("command script add -f " + __name__ + ".diagnose electrobun-diag-run")


def run(full=False):
    root = repository()
    reports = reports_root()
    reports = reports / ("full" if full else "pairs")
    reports.mkdir()
    if full:
        source = (root / "kitchen/src/go/main.go").read_text()
        declarations = source.split("var goTests = []goTest{", 1)[1].split("\n}", 1)[0]
        names = re.findall(r'^\s*test\("[^"]+", "([^"]+)"', declarations, re.MULTILINE)
        if len(names) < 70:
            raise RuntimeError("Did not find the full original automated Go test suite")
        markers = [f"[kitchen go] completed test: {name} -> passed" for name in names]
    else:
        markers = PASS_MARKERS
    markers_path = reports / "expected-passes.json"
    markers_path.write_text(json.dumps(markers, indent=2))
    matches = list((root / "kitchen/build/matrix/go-cef/dev-macos-arm64").glob("*.app/Contents/MacOS/main"))
    if len(matches) != 1:
        raise RuntimeError("Expected exactly one built Go CEF Kitchen main")
    binary = matches[0].resolve(strict=True)
    symbols = reports_root().parent / "native-build/libNativeWrapper.dylib.dSYM"
    if symbols.is_dir():
        # Keep debug symbols beside the copied dylib so LLDB can resolve its
        # line information after the native wrapper is loaded dynamically.
        shutil.copytree(symbols, binary.parent / symbols.name, dirs_exist_ok=True)
    resources = binary.parent.parent / "Resources"
    shutil.copyfile(resources / "build.json", reports / "build.json")
    (reports / "built-identity.json").write_text(json.dumps(
        [record_file(binary), record_file(binary.parent / "libElectrobunCore.dylib"),
         record_file(binary.parent / "libNativeWrapper.dylib")], indent=2))
    command_file = reports / "lldb-commands.txt"
    command_file.write_text("command script import " + json.dumps(str(Path(__file__).resolve())) + "\nelectrobun-diag-run\n")
    results = []
    repetitions = 1 if full else 20
    timeout = 900 if full else 180
    label = "full suite" if full else "original integration pair"
    for number in range(1, repetitions + 1):
        attempt = reports / f"{number:02d}"
        attempt.mkdir()
        print(f"START Go CEF {label} {number}/{repetitions} ({len(markers)} tests)", flush=True)
        environment = {**os.environ, "ELECTROBUN_DIAG_BINARY": str(binary),
                       "ELECTROBUN_DIAG_ATTEMPT": str(attempt), "AUTO_RUN": "1", "AUTO_RUN_TEST_NAME": "",
                       "ELECTROBUN_DIAG_MARKERS": str(markers_path), "ELECTROBUN_DIAG_TIMEOUT": str(timeout)}
        with (attempt / "lldb.log").open("w") as log:
            child = subprocess.Popen(["xcrun", "lldb", "--batch", "--no-lldbinit", "-s", str(command_file)],
                                     env=environment, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            try:
                status = child.wait(timeout=timeout + 40)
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
        print(f"PASS {label} {number}/{repetitions}", flush=True)
    return 0


if __name__ == "__main__":
    if sys.platform != "darwin" or platform.machine() != "arm64":
        raise RuntimeError("This diagnostic requires native macOS ARM64")
    if sys.argv[1:] == ["prepare"]:
        prepare()
    elif sys.argv[1:] == ["run"]:
        raise SystemExit(run())
    elif sys.argv[1:] == ["rebuild-native"]:
        rebuild_native()
    elif sys.argv[1:] == ["prepare-full"]:
        prepare_full()
    elif sys.argv[1:] == ["run-full"]:
        raise SystemExit(run(full=True))
    else:
        raise SystemExit("Expected prepare, rebuild-native, run, prepare-full or run-full")
