"""Exercise the devkit build matrix with stub compilers and real staging."""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("build_target", Path(__file__).with_name("build-target.py"))
target = importlib.util.module_from_spec(spec)
spec.loader.exec_module(target)


class RunnerBuilds(unittest.TestCase):
    def check_stage(self, platform, shaders):
        with tempfile.TemporaryDirectory(prefix="spark build ") as tmp:
            root = Path(tmp).resolve()
            stage = root / "devkit"
            shader_dir = root / "sdk shaders"
            shader_dir.mkdir()
            (shader_dir / "ui.inc").write_text("verified")
            argv = [spec.origin, "--os", platform, "--arch", "x86_64", "--out", str(root),
                    "--stage-devkit", str(stage)]
            if shaders:
                argv.extend(["--ui-shaders", str(shader_dir)])
            native_ui = shaders and platform != "macos"
            suffix = ".exe" if platform == "windows" else ""
            compiled = []

            def compile_stub(tool, command, *args, cwd=None, **kwargs):
                if tool != target.ZIG:
                    return
                if command == "c++":
                    if "-DHOP_SPARK_RUNNER" in args:
                        self.assertIn(f"component_{platform}.cpp", args)
                        self.assertIn(shader_dir, args)
                        Path(args[args.index("-o") + 1]).touch()
                    return
                self.assertEqual(command, "build")
                if platform == "macos" and shaders:
                    self.assertEqual((cwd / "ui.inc").read_text(), "verified")
                self.assertEqual((cwd / "component.o").exists(), native_ui)
                self.assertEqual("-Dcomponent-ui=true" in args, native_ui)
                ui_only = "-Dbundle-thunder=false" in args
                aot = "-Daot=true" in args
                if aot:
                    self.assertIn("-Doptimize=ReleaseFast", args)
                name = "hop" + ("-ui" if ui_only else "") + ("-fast" if aot else "")
                out = cwd / "zig-out/bin"
                out.mkdir(parents=True, exist_ok=True)
                (out / (name + suffix)).write_text(name)
                compiled.append(name)
                if "-Dwith-worker=true" in args:
                    self.assertEqual(name, "hop-ui")
                    (out / ("spark-worker" + suffix)).write_text("spark-worker")
                    compiled.append("spark-worker")

            with patch.object(sys, "argv", argv), patch.object(target, "SYSTEM", "macos"), \
                    patch.object(target, "checkout"), patch.object(target, "run", compile_stub):
                target.main()
            self.assertCountEqual(compiled, ["hop", "hop-ui", "hop-fast", "hop-ui-fast", "spark-worker"])
            for name in compiled:
                self.assertEqual((stage / (name + suffix)).read_text(), name)

    def test_devkit_runners(self):
        for platform in ["linux", "windows", "macos"]:
            for shaders in [True, False]:
                with self.subTest(platform=platform, staged_shaders=shaders):
                    self.check_stage(platform, shaders)


if __name__ == "__main__":
    unittest.main()
