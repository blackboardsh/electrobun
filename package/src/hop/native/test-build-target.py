"""Exercise the devkit build matrix with stub compilers and real staging."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("build_target", Path(__file__).with_name("build-target.py"))
target = importlib.util.module_from_spec(spec)
spec.loader.exec_module(target)


class RunnerBuilds(unittest.TestCase):
    @unittest.skipIf(sys.platform == "win32", "Runs in the Linux SDK verification job")
    def test_compact_abi(self):
        with tempfile.TemporaryDirectory(prefix="spark ABI ") as tmp:
            exe = Path(tmp) / "host-test"
            subprocess.run(["c++", "-std=c++17", target.HERE / "compact/host_test.cpp", "-o", exe], check=True)
            result = subprocess.run([exe], check=True, capture_output=True, text=True)
            self.assertIn("Spark compact: submit", result.stderr)

    def check_stage(self, platform, shaders, compact_only=False):
        with tempfile.TemporaryDirectory(prefix="spark build ") as tmp:
            root = Path(tmp).resolve()
            stage = root / "devkit"
            shader_dir = root / "sdk shaders"
            shader_dir.mkdir()
            (shader_dir / "ui.inc").write_text("verified")
            argv = [spec.origin, "--os", platform, "--arch", "x86_64", "--out", str(root),
                    "--stage-devkit", str(stage)]
            if compact_only:
                argv.append("--compact-only")
            if shaders:
                argv.extend(["--ui-shaders", str(shader_dir)])
            native_ui = shaders and platform != "macos"
            suffix = ".exe" if platform == "windows" else ""
            compiled = []
            compact_objects = {}

            def compile_stub(tool, command, *args, cwd=None, **kwargs):
                if (tool, command) in [(target.ZIG, "c++"), ("xcrun", "clang++")]:
                    source = args[args.index("-c") + 1]
                    if source.startswith("compact/"):
                        obj = Path(args[args.index("-o") + 1])
                        if platform == "macos" and shaders:
                            self.assertEqual((obj.parent / "ui.inc").read_text(), "verified")
                        fast = "-DCOMPACT_AOT=1" in args
                        self.assertEqual(fast, obj.name == "compact-fast.o")
                        self.assertIn("-Oz" if platform == "macos" else "-ffunction-sections", args)
                        compact_objects[obj.name] = source
                    elif compact_only:
                        self.fail("unexpected full host source " + source)
                    if "-DHOP_SPARK_RUNNER" in args:
                        self.assertIn(f"component_{platform}.cpp", args)
                        self.assertIn(shader_dir, args)
                        Path(args[args.index("-o") + 1]).touch()
                    return
                if tool != target.ZIG:
                    return
                self.assertEqual(command, "build")
                out = cwd / "zig-out/bin"
                out.mkdir(parents=True, exist_ok=True)
                if "-Dcompact=true" in args:
                    self.assertIn("-Doptimize=ReleaseFast", args)
                    self.assertTrue((cwd / "compact/interpreter.zig").is_file())
                    for name in ["spark-compact", "spark-compact-fast"]:
                        (out / (name + suffix)).write_text(name)
                        compiled.append(name)
                    return
                if platform == "macos" and shaders:
                    self.assertEqual((cwd / "ui.inc").read_text(), "verified")
                self.assertEqual((cwd / "component.o").exists(), native_ui)
                self.assertEqual("-Dcomponent-ui=true" in args, native_ui)
                ui_only = "-Dbundle-thunder=false" in args
                aot = "-Daot=true" in args
                if aot:
                    self.assertIn("-Doptimize=ReleaseFast", args)
                name = "hop" + ("-ui" if ui_only else "") + ("-fast" if aot else "")
                (out / (name + suffix)).write_text(name)
                compiled.append(name)
                if "-Dwith-worker=true" in args:
                    self.assertEqual(name, "hop-ui")
                    (out / ("spark-worker" + suffix)).write_text("spark-worker")
                    compiled.append("spark-worker")

            with patch.object(sys, "argv", argv), patch.object(target, "SYSTEM", "macos"), \
                    patch.object(target, "checkout"), patch.object(target, "run", compile_stub):
                target.main()
            expected_objects = {
                "compact.o": "compact/host.cpp",
                "compact-fast.o": "compact/host.cpp",
                "compact-platform.o": "compact/macos.mm" if platform == "macos" else f"compact/{platform}.cpp",
            }
            if platform != "macos":
                expected_objects["compact-render.o"] = "compact/render.cpp"
            self.assertEqual(compact_objects, expected_objects)
            expected = ["spark-compact", "spark-compact-fast"]
            if not compact_only:
                expected.extend(["hop", "hop-ui", "hop-fast", "hop-ui-fast", "spark-worker"])
                for name in ["spark-bundle.mjs", "spark-treeshake.mjs"]:
                    self.assertEqual((stage / name).read_bytes(), (target.HERE / name).read_bytes())
            self.assertCountEqual(compiled, expected)
            for name in compiled:
                self.assertEqual((stage / (name + suffix)).read_text(), name)

    def test_compact_only(self):
        for platform in ["linux", "windows", "macos"]:
            with self.subTest(platform=platform):
                self.check_stage(platform, False, compact_only=True)

    def test_devkit_runners(self):
        for platform in ["linux", "windows", "macos"]:
            for shaders in [True, False]:
                with self.subTest(platform=platform, staged_shaders=shaders):
                    self.check_stage(platform, shaders)


if __name__ == "__main__":
    unittest.main()
