"""Check the release shader handoff without compiling the native runners."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import spirv


class ShaderInputs(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="Spark shaders ")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.inputs = self.root / "inputs"
        self.file = self.inputs / "shader.spv.stamped"

    @staticmethod
    def naga(command, check):
        # Five header words and a distinct, opaque word for each pipeline.
        _, wgsl, spv = command
        number = {"shader": 10, "indexedShader": 11, "shade": 12}[Path(wgsl).stem]
        Path(spv).write_bytes(struct.pack("<6I", 0x07230203, 0x10000, 0, 7, 0, number))

    def stage(self):
        with patch.object(subprocess, "run", self.naga), patch.object(subprocess, "check_output", return_value="30.0.2\n"):
            spirv.stage(self.inputs)

    def test_stage_and_consume_without_naga(self):
        self.stage()
        self.assertEqual(sorted(p.name for p in self.inputs.iterdir()),
                         ["indexedShader.spv.stamped", "shade.spv.stamped", "shader.spv.stamped"])
        with patch.object(subprocess, "run", side_effect=AssertionError("unexpected Naga")):
            spirv.build(self.root, self.inputs)
            spirv.translate(self.root, "shade", spirv.source("shade"), self.inputs)
        self.assertEqual((self.root / "shader.inc").read_text(),
                         "static const uint32_t shader[]={0x7230203,0x10000,0x0,0x7,0x0,0xa};\n"
                         "static const uint32_t indexedShader[]={0x7230203,0x10000,0x0,0x7,0x0,0xb};\n")
        self.assertEqual((self.root / "shade.spv").read_bytes()[-4:], b"\x0c\0\0\0")

    def test_reject_stale_or_missing_inputs(self):
        self.stage()
        original = self.file.read_bytes()
        with patch.object(spirv, "source", return_value=b"changed"), self.assertRaisesRegex(ValueError, "Stale"):
            spirv.build(self.root, self.inputs)
        with patch.object(spirv, "__file__", __file__), self.assertRaisesRegex(ValueError, "Stale"):
            spirv.build(self.root, self.inputs)
        for changed in (original[:-1], original.replace(b"30.0.2", b"30.0.1"),
                        (self.inputs / "indexedShader.spv.stamped").read_bytes()):
            self.file.write_bytes(changed)
            with self.assertRaisesRegex(ValueError, "Stale"):
                spirv.build(self.root, self.inputs)
        self.file.unlink()
        with self.assertRaisesRegex(ValueError, "regular"):
            spirv.build(self.root, self.inputs)
        self.assertFalse((self.root / "shader.inc").exists())

    def test_reject_invalid_bytecode_and_wrong_translator(self):
        with patch.object(subprocess, "check_output", return_value="30.0.1"), self.assertRaisesRegex(ValueError, "Expected"):
            spirv.stage(self.inputs)
        self.inputs.mkdir()
        for data in (bytes(24), b"\x03\x02\x23\x07" + bytes(16), b"\x03\x02\x23\x07" + bytes(21)):
            self.file.write_bytes(spirv.stamp(spirv.source("shader"), data) + data)
            with self.assertRaisesRegex(ValueError, "Invalid"):
                spirv.build(self.root, self.inputs)

    @unittest.skipUnless(os.environ.get("NAGA"), "set NAGA to compare a real local build")
    def test_release_matches_local_translation(self):
        command = [sys.executable, "-B", spirv.__file__]
        env = os.environ.copy()
        inputs = env.pop("ELECTROBUN_SPARK_SPIRV", None)
        if not inputs:
            inputs = str(self.inputs)
            subprocess.run([*command, "--stage", inputs], check=True, env=env)
        local, release = self.root / "local", self.root / "release"
        for dest in (local, release):
            dest.mkdir()
            if dest == release:
                env.update(NAGA=str(self.root / "missing-naga"), ELECTROBUN_SPARK_SPIRV=inputs)
            subprocess.run([*command, dest], check=True, env=env)
            subprocess.run([*command, "--scene", dest], check=True, env=env)
        for name in ("shader.inc", "shader.spv", "indexedShader.spv", "shade.spv"):
            self.assertEqual((local / name).read_bytes(), (release / name).read_bytes(), name)


if __name__ == "__main__":
    unittest.main()
