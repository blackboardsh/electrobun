"""Synthetic process and protocol checks. No display, CEF or Linux required."""

import io
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import cef_output_retention as probe


class RetentionTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def process(self, pid, parent, children="", role="gpu-process", start=120):
        proc = self.root / str(pid)
        # Include a non-leader thread and a name with a stray ')' in stat.
        task = proc / "task" / str(pid + 100)
        task.mkdir(parents=True)
        (task / "children").write_text(children)
        (proc / "stat").write_text(f"{pid} (test ) child) S {parent} " + "0 " * 17 + str(start))
        (proc / "cmdline").write_bytes(f"fixture\0--type={role}\0".encode())
        (proc / "smaps_rollup").write_text("Rss: 80 kB\nPss: 43 kB\nPss_Anon: 19 kB\n")
        (proc / "fd").mkdir()
        (proc / "fd" / "0").touch()
        return proc

    def test_only_launched_subtree_and_process_identity(self):
        self.process(11, 1)
        self.process(12, 11, "13 90 92")
        self.process(13, 12, "14 15")
        self.process(14, 13, role="renderer")
        renderer = self.process(15, 13, role="renderer")
        self.process(90, 2, role="renderer")
        (renderer / "smaps_rollup").unlink()
        (renderer / "status").write_text("VmRSS: 91 kB\n")
        probe.verify_descendant(self.root, 14, 11)
        with self.assertRaises(RuntimeError):
            probe.verify_descendant(self.root, 14, 13 + 100)
        tracked = set()
        groups = probe.snapshot(self.root, 12, tracked)
        self.assertEqual(groups["browser"]["pssKiB"], 43)
        self.assertEqual(groups["renderers"], {"processes": 2, "rssKiB": 171, "pssKiB": None, "fds": 2})
        self.assertEqual(groups["all"], {"processes": 4, "rssKiB": 331, "pssKiB": None, "fds": 4})
        self.assertEqual(tracked, {(pid, 120) for pid in range(12, 16)})
        self.assertTrue(probe.still_live(self.root, tracked))
        self.assertFalse(probe.still_live(self.root, {(12, 121), (92, 120)}))

    def test_subtract_both_baselines_and_propagate_missing_metrics(self):
        def run(values):
            samples = {}
            for phase, value in zip(probe.PHASES, values):
                row = {"rssKiB": value, "pssKiB": None, "fds": 1}
                samples[phase] = {"groups": {name: probe.aggregate([row]) for name in probe.GROUPS}}
            return {"samples": samples}

        delta = probe.paired(run([21, 22, 25, 23, 14, 3]), run([102, 115, 124, 115, 91, 4]))
        self.assertEqual(delta["one"]["browser"]["rssKiB"], 12)
        self.assertEqual(delta["oneToMany"]["all"]["rssKiB"], 6)
        self.assertEqual(delta["manyToDrained"]["renderers"]["rssKiB"], -7)
        self.assertIsNone(delta["shutdown"]["browser"]["pssKiB"])

    def test_protocol_requires_every_reply_and_deadline_drain(self):
        def run(mode, drain, replies=True):
            stream = io.BytesIO()
            for phase, actions in probe.PHASES.items():
                count = actions if replies else 0
                stream.write(f"CEF_RETENTION 123 {phase} {actions} {count} {count * 200} 20000000 {drain}\n".encode())
            stream.write(b"PASS CEF retention trial\n")
            stream.seek(0)
            groups = {name: {"processes": 1} for name in probe.GROUPS}
            with patch.object(probe, "verify_descendant"), patch.object(probe, "snapshot", return_value=groups), \
                    patch.object(probe.subprocess, "Popen") as popen:
                child = popen.return_value.__enter__.return_value
                child.stdout, child.stdin = stream, io.BytesIO()
                child.wait.return_value = 0
                trial = probe.trial([], mode)
                self.assertEqual(child.stdin.getvalue(), b"!" * 6)
                self.assertTrue(trial["sampledProcessesExited"])

        run("capture", 16500000)
        run("control", 16500000, replies=False)
        with self.assertRaisesRegex(RuntimeError, "reply count"):
            run("control", 16500000)
        with self.assertRaisesRegex(RuntimeError, "reply count"):
            run("capture", 16500000, replies=False)
        with self.assertRaisesRegex(RuntimeError, "drain"):
            run("capture", 16499999)
