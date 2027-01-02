"""Cross-build a Hop runner and core. Optionally stage and run with a local devkit."""
import argparse
import os
import platform
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
SRC = HERE.parents[1]
ARCH = {"arm64": "aarch64", "amd64": "x86_64"}.get(platform.machine().lower(), platform.machine().lower())
SYSTEM = {"Darwin": "macos", "Windows": "windows", "Linux": "linux"}[platform.system()]
ZIG = os.environ.get("ZIG") or shutil.which("zig") or SRC.parent / "vendors/zig" / ("zig.exe" if os.name == "nt" else "zig")
ZIG = str(Path(ZIG).resolve())
ZWASM = "1b638b7b067ae08f6ec25216f51e065cd29cf55b"
VULKAN = "b379292b2ab6df5771ba9870d53cf8b2c9295daf"


def run(*args, cwd=HERE, **kwargs):
    subprocess.run([str(a) for a in args], cwd=cwd, check=True, **kwargs)


def checkout(path, repo, sha):
    if not (path / ".git").exists():
        run("git", "init", "-q", path)
        run("git", "fetch", "--depth=1", "https://github.com/" + repo + ".git", sha, cwd=path)
        run("git", "checkout", "-q", "--detach", "FETCH_HEAD", cwd=path)
    if subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=path).decode().strip() != sha:
        sys.exit("Unexpected dependency revision in " + str(path))


def build_compact(dest, platform, zig_target, cxx):
    # Compile from the source tree so references to shared native headers
    # resolve identically for the full and compact presenters.
    (dest / "compact").mkdir(exist_ok=True)
    shutil.copyfile(HERE / "compact/interpreter.zig", dest / "compact/interpreter.zig")
    for fast in (False, True):
        defines = ["-DCOMPACT_AOT=1"] if fast else []
        run(*cxx, *defines, "-c", "compact/host.cpp", "-o", dest / ("compact-fast.o" if fast else "compact.o"))
    if platform == "macos":
        run(*cxx, "-fobjc-arc", "-c", "compact/macos.mm", "-o", dest / "compact-platform.o")
    else:
        run(*cxx, "-c", f"compact/{platform}.cpp", "-o", dest / "compact-platform.o")
        run(*cxx, "-c", "compact/render.cpp", "-o", dest / "compact-render.o")
    run(ZIG, "build", "-Dtarget=" + zig_target, "-Doptimize=ReleaseFast", "-Dcompact=true", cwd=dest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--os", choices=["linux", "windows", "macos"], default=SYSTEM)
    parser.add_argument("--arch", choices=["x86_64", "aarch64"], default=ARCH)
    parser.add_argument("--out", type=Path, default=HERE / "build/targets")
    parser.add_argument("--devkit", type=Path, help="Target directory containing libNativeWrapper and its dependencies")
    parser.add_argument("--smoke", action="store_true")
    parser.add_argument("--stage-devkit", type=Path,
                        help="Stage Spark compilers and target runners without creating a fixture")
    parser.add_argument("--ui-shaders", type=Path, help="Use the release packager's verified SDK shaders")
    parser.add_argument("--compact-only", action="store_true", help="Build only the compact hosts, optionally staging them")
    parser.add_argument("--hop-jit", action="store_true", help="Experimental Apple silicon JIT runner")
    args = parser.parse_args()
    if args.compact_only and (args.devkit or args.smoke or args.hop_jit):
        parser.error("--compact-only cannot be combined with fixture or JIT options")
    if args.stage_devkit and (args.smoke or args.devkit):
        parser.error("--stage-devkit cannot be combined with a fixture devkit or smoke test")
    if args.ui_shaders and not (args.stage_devkit or args.compact_only):
        parser.error("--ui-shaders requires --stage-devkit or --compact-only")
    if args.smoke and (not args.devkit or (args.os, args.arch) != (SYSTEM, ARCH)):
        parser.error("--smoke requires a native target and --devkit")
    if args.os == "macos" and SYSTEM != "macos":
        parser.error("Metal builds require Xcode tools on macOS")
    win = args.os == "windows"
    target = args.arch + "-" + args.os + ("" if args.os == "macos" else "-gnu")
    dest = args.out.resolve() / target
    dest.mkdir(parents=True, exist_ok=True)
    checkout(dest / "zwasm", "zwasm/zwasm", ZWASM)
    if args.hop_jit:
        if target != "aarch64-macos":
            parser.error("--hop-jit requires macos aarch64")
        patch = HERE / "zwasm-hop-jit.patch"
        if subprocess.run(["git", "apply", "--reverse", "--check", str(patch)],
                          cwd=dest / "zwasm", stderr=subprocess.DEVNULL).returncode:
            run("git", "apply", patch, cwd=dest / "zwasm")
    if win and args.arch == "aarch64":
        patch = HERE.parent / "probe/windows-arm64.patch"
        if subprocess.run(["git", "apply", "--reverse", "--check", str(patch)],
                          cwd=dest / "zwasm", stderr=subprocess.DEVNULL).returncode:
            run("git", "apply", patch, cwd=dest / "zwasm")
    for source in [*HERE.glob("*.zig"), HERE / "rpc.js", HERE / "build.zig.zon"]:
        shutil.copyfile(source, dest / source.name)
    (dest / "aot").mkdir(exist_ok=True)
    for name in ["component_vm.zig", "guest.zig"]:
        shutil.copyfile(HERE / "aot" / name, dest / "aot" / name)
    shutil.copyfile(SRC / "sdks/zig/thunder.zig", dest / "thunder.zig")

    # Match the Electrobun launcher and native core deployment floor.
    zig_target = target + ".14.0" if args.os == "macos" else target
    if args.os == "macos":
        if args.ui_shaders:
            source = (args.ui_shaders / "ui.inc").resolve()
            if source != dest / "ui.inc":
                shutil.copyfile(source, dest / "ui.inc")
        else:
            run(sys.executable, "shader.py", dest)
        cxx = ["xcrun", "clang++", "-arch", "arm64" if args.arch == "aarch64" else "x86_64",
               "-mmacosx-version-min=14", "-std=c++20", "-fno-cxx-exceptions", "-I", dest]
    else:
        cxx = [ZIG, "c++", "-target", target, "-std=c++17", "-Os", "-fno-exceptions",
               "-fno-rtti", "-fno-threadsafe-statics", "-nostdinc++", "-I", dest]
        if not win:
            headers = dest / "Vulkan-Headers"
            checkout(headers, "KhronosGroup/Vulkan-Headers", VULKAN)
            run(sys.executable, "spirv.py", dest)
            cxx.extend(["-I", headers / "include"])

    stage = args.stage_devkit.resolve() if args.stage_devkit else None
    if stage or args.compact_only:
        compact_flags = ["-Oz"] if args.os == "macos" else ["-ffunction-sections", "-fdata-sections"]
        build_compact(dest, args.os, zig_target, [*cxx, *compact_flags])
        if stage:
            stage.mkdir(parents=True, exist_ok=True)
            for name in ["spark-compact", "spark-compact-fast"]:
                exe = name + (".exe" if win else "")
                shutil.copy2(dest / "zig-out/bin" / exe, stage / exe)
        if args.compact_only:
            return

    if args.os == "macos":
        run(*cxx, "-fobjc-arc", "-O2", "-c", "thunder.mm", "-o", dest / "thunder.o")
    else:
        run(*cxx, "-c", "platform.cpp", "-o", dest / "thunder.o")
        if args.ui_shaders:
            # The GL and D3D12 UI backends are independent of scene resources.
            run(*cxx, "-DHOP_SPARK_RUNNER", "-I", args.ui_shaders.resolve(),
                "-c", "component_" + args.os + ".cpp", "-o", dest / "component.o")
    flags = ["-Dtarget=" + zig_target, "-Doptimize=ReleaseSmall"]
    # On Metal, optimizing the interpreter for speed keeps both 3D starters
    # near 60 fps. Keep the smaller build for UI-only apps.
    scene_flags = [flags[0], "-Doptimize=ReleaseFast"] if args.os == "macos" else flags
    if args.hop_jit:
        scene_flags.append("-Dhop-jit=true")
    sdk_flags = ["-Delectrobun-sdk=" + str(SRC / "sdks/zig/electrobun.zig"),
                 "-Dui=" + str(SRC / "ui-core/src/root.zig")]
    if args.ui_shaders and args.os != "macos":
        # Both interpreter and AOT builds must link the same presenter.
        sdk_flags.append("-Dcomponent-ui=true")
    run(ZIG, "build", *scene_flags, *sdk_flags, cwd=dest)
    if stage:
        run(ZIG, "build", *flags, "-Dbundle-thunder=false", "-Dwith-worker=true", *sdk_flags, cwd=dest)
        # Static guests have their own runner. Never enable the interpreter
        # or JIT when a releaseFast application is missing its native library.
        for thunder in ["true", "false"]:
            run(ZIG, "build", "-Dtarget=" + zig_target, "-Doptimize=ReleaseFast", "-Daot=true",
                "-Dbundle-thunder=" + thunder, *sdk_flags, cwd=dest)
        for name in ["hop", "hop-ui", "hop-fast", "hop-ui-fast", "spark-worker"]:
            exe = name + (".exe" if win else "")
            shutil.copy2(dest / "zig-out/bin" / exe, stage / exe)
        run("node", SRC / "browser/hop/build-compiler.mjs", stage / "hop-compiler.mjs")
        if (args.os, args.arch) == (SYSTEM, ARCH):
            run("node", HERE / "test-worker.mjs", stage / ("spark-worker.exe" if win else "spark-worker"),
                stage / "hop-compiler.mjs")
        for name in ["spark-bundle.mjs", "spark-treeshake.mjs"]:
            shutil.copyfile(HERE / name, stage / name)
        tools = stage / "spark-aot"
        tools.mkdir(exist_ok=True)
        for name in ["compile.mjs", "gen-bridge.mjs", "bridge.c"]:
            shutil.copyfile(HERE / "aot" / name, tools / name)
        return
    run(ZIG, "build", *flags, "-p", dest / "core", cwd=SRC / "core")
    folder = dest / "fixture"
    binary = folder / "bin"
    resources = folder / "Resources"
    for path in [binary, resources]:
        path.mkdir(parents=True, exist_ok=True)
    core = {"windows": "ElectrobunCore.dll", "linux": "libElectrobunCore.so",
            "macos": "libElectrobunCore.dylib"}[args.os]
    exe = "hop.exe" if win else "hop"
    shutil.copy2(dest / "zig-out/bin" / exe, binary)
    shutil.copy2(dest / "core" / ("bin" if win else "lib") / core, binary)
    run("node", "compile-starter.mjs", resources / "main.wasm")
    for name in ["view.html", "style.css", "icon.ico" if win else "icon.png"]:
        shutil.copy2(SRC / "sdks/hop/starter" / name, resources)
    if args.os == "macos":
        # The direct fixture only uses this PNG in the tray. Older devkits
        # let AppKit measure its intrinsic size before sizing the status item.
        run("sips", "-z", "44", "44", "-s", "dpiHeight", "144", "-s", "dpiWidth", "144",
            SRC / "sdks/hop/starter/icon.png", "--out", resources / "icon.png")
    print(binary / exe, flush=True)
    if not args.devkit:
        return
    suffix = {"windows": ".dll", "linux": ".so", "macos": ".dylib"}[args.os]
    kit = args.devkit.resolve()
    wrapper = kit / ("libNativeWrapper" + suffix)
    shutil.copy2(wrapper, binary)
    for file in kit.iterdir():
        if file.name.startswith(("libasar.", "asar.", "WebView2Loader.", "libstdc++.", "libgcc_s_", "libwinpthread-")) and file.is_file():
            shutil.copy2(file, binary)
    if args.smoke:
        env = os.environ.copy()
        if args.os == "linux":
            env["GDK_BACKEND"] = "x11"
            env["LD_LIBRARY_PATH"] = os.pathsep.join(filter(None, [str(binary), env.get("LD_LIBRARY_PATH")]))
        try:
            result = subprocess.run([str(binary / exe), "--smoke"], cwd=binary, env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
        except subprocess.TimeoutExpired as exc:
            sys.stdout.buffer.write(exc.stdout or b"")
            sys.exit("Native smoke timed out")
        sys.stdout.buffer.write(result.stdout)
        if result.returncode or b"Hop smoke passed" not in result.stdout:
            sys.exit("Native smoke failed or quit before the resize check")


if __name__ == "__main__":
    main()
