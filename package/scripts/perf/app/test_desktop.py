"""Verify packaging and report flow without launching native desktop software."""
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch
from types import SimpleNamespace

import studio


class TestDesktop(unittest.TestCase):
    def test_portable_editor(self):
        for system, arch, module, os_name, cpu, core in [
            ("linux", "aarch64", "linux", "linux", "arm64", "libElectrobunCore.so"),
            ("win32", "AMD64", "windows", "win", "x64", "ElectrobunCore.dll"),
        ]:
            with self.subTest(system=system), tempfile.TemporaryDirectory() as folder:
                kit = Path(folder)
                (kit / "native-devkit.json").write_text(json.dumps({
                    "target": {"os": os_name, "arch": cpu}, "product": {"version": "fixture"}}))
                args = ["studio", "--devkit", folder, "--samples", "1", "--editor"]

                def bundle(cmd, **kwargs):
                    if cmd[1].name == "hop-compiler.mjs":
                        cmd[-1].write_bytes(b"wasm")
                        return
                    _, _, _, src, output, _ = cmd
                    root = output / "PerfStudio"
                    shutil.copytree(src, root / "Resources")
                    (root / "bin").mkdir()
                    (root / "bin" / core).write_bytes(b"core")
                    self.assertNotIn(b"\r", (root / "Resources/view.html").read_bytes())

                calls = []

                class Runner:
                    def __init__(self, work, instrument):
                        calls.append(instrument)

                    def __enter__(self):
                        return self

                    def __exit__(self, *args):
                        calls.append("cleanup")

                    def run(self, app, cpu, seconds, input_ms, evidence):
                        calls.append(app.parent.name)
                        evidence["probe"] = True
                        input_ms.extend(range(20))
                        return studio.ack_metrics(55, input_ms)

                report = io.StringIO()
                with patch("studio.sys.argv", args), patch("studio.sys.platform", system), \
                        patch("studio.platform.machine", return_value=arch), \
                        patch("studio.platform.release", return_value="test"), \
                        patch.dict("sys.modules", {module: SimpleNamespace(Runner=Runner)}), \
                        patch("studio.subprocess.run", side_effect=bundle), redirect_stdout(report):
                    studio.main()
                result = json.loads(report.getvalue())
                self.assertEqual(calls, [studio.EDITOR, *studio.MODES, *studio.MODES, "cleanup"])
                self.assertEqual(result["platform"], os_name)
                self.assertEqual(result["arch"], cpu)
                self.assertEqual(result["metrics"]["releaseFast.auto.edit_ack_p95_ms"], 18)
                self.assertEqual(result["samples"][0]["evidence"], {"probe": True})
                self.assertEqual(result["coreSha256"], result["binarySha256"]["releaseSmall"][core])


if __name__ == "__main__":
    unittest.main()
