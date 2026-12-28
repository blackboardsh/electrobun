"""Portable tests for records produced by the isolated Windows probe."""
from contextlib import redirect_stderr
import io
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import windows


START = "spawn_ms 5\r\nmount_ms 20\r\nmounted_view_ms 32\r\n"
AUTO = "mount_method visible-hwnd-v1\n"
CPU = "bitmap_submit_ms 30\nrenderer cpu\n"
IDLE = "idle_ms 1000.25\ncpu_percent 0.8\nrss_bytes 1048576\nprivate_commit_bytes 900000\n"
ACKS = "ack_method wm-gettext-v1\n" + "".join(f"ack {i} {99 if i == 1 else i - 1} {i * 200}\n" for i in range(1, 22))


class WindowsTest(unittest.TestCase):
    def test_driver_failure_preserves_diagnostics_and_aborts(self):
        error = subprocess.CalledProcessError(1, ["probe"], output=START + "ack 1 0.2 50")
        stderr = io.StringIO()
        with tempfile.TemporaryDirectory() as temp, redirect_stderr(stderr), \
                patch("windows.subprocess.run", side_effect=error) as probe:
            runner = windows.Runner(Path(temp), windows.studio.INPUT)
            durations, evidence = [], {}
            with self.assertRaises(subprocess.CalledProcessError) as failure:
                runner.run(Path(temp) / "baseline" / "releaseFast" / "PerfStudio",
                           True, 0, durations, evidence)
            probe.assert_called_once()
        self.assertIs(failure.exception, error)
        self.assertIn("releaseFast", stderr.getvalue())
        self.assertIn("ack 1 0.2 50", stderr.getvalue())
        self.assertEqual(durations, [])
        self.assertEqual(evidence, {})

    def test_studio(self):
        evidence = {}
        values = windows.parse(START + CPU + IDLE, "studio", True, True, None, evidence)
        self.assertEqual(values["bitmap_submit_ms"], 30)
        self.assertEqual(values["private_commit_bytes"], 900000)
        self.assertEqual(evidence["idleMs"], 1000.25)
        self.assertNotIn("idle_ms", values)

    def test_auto_never_assumes_hardware(self):
        for records, backend in [(CPU, "cpu"), ("renderer unknown", "unknown"),
                                 ("d3d12_submit_ms 29\nrenderer d3d12", "d3d12"),
                                 ("d3d12_submit_ms 29\nrenderer mixed", "mixed")]:
            evidence = {}
            values = windows.parse(START + AUTO + records, "studio", False, False, None, evidence)
            self.assertEqual(set(values), {"spawn_ms", "mount_ms", "mounted_view_ms"})
            self.assertEqual(evidence["renderer"], backend)
            if backend in ("d3d12", "mixed"):
                self.assertEqual(evidence["startupMarkers"], {"d3d12_submit_ms": 29})

    def test_automatic_readiness_is_independent_of_renderer_evidence(self):
        for records, early, late in [
            ("renderer unknown", {}, []),
            ("renderer cpu", {}, ["cpu"]),
            ("renderer d3d12", {}, ["d3d12"]),
            ("renderer mixed", {}, ["cpu", "d3d12"]),
            ("d3d12_submit_ms 29\nrenderer mixed", {"d3d12_submit_ms": 29}, ["cpu"]),
            (CPU, {"bitmap_submit_ms": 30}, []),
        ]:
            with self.subTest(records=records):
                evidence = {}
                values = windows.parse(START + AUTO + records.rstrip() + "\nhit_ready_ms 40\n" + ACKS, "input", False, False, [], evidence)
                self.assertEqual(values["mounted_view_ms"], 32)
                self.assertEqual(values["first_interactive_ms"], 200)
                self.assertEqual(evidence["mountMethod"], "visible-hwnd-v1")
                self.assertEqual(evidence["ackMethod"], "wm-gettext-v1")
                self.assertEqual(evidence["startupMarkers"], early)
                self.assertEqual(evidence["lateRenderers"], late)

    def test_reject_mixed_protocols_and_inconsistent_markers(self):
        for method in ("", "mount_method backend-v0\n", AUTO * 2):
            with self.subTest(method=method), self.assertRaises(ValueError):
                windows.parse(START + method + CPU, "studio", False, False, None, {})
        with self.assertRaises(ValueError):
            windows.parse(START + AUTO + CPU, "studio", True, False, None, {})
        for records in ["d3d12_submit_ms 35\nrenderer d3d12", "bitmap_submit_ms 30\nrenderer unknown"]:
            with self.subTest(records=records), self.assertRaises(ValueError):
                windows.parse(START + AUTO + records, "studio", False, False, None, {})

    def test_auto_input_requires_a_hit_before_one_complete_input_sequence(self):
        auto = START + AUTO + "renderer unknown\n"
        setup = "hit_ready_ms 64\ncaret_ready_ms 100\n"
        values = windows.parse(auto + setup + ACKS, "editor", False, False, [], {})
        self.assertEqual(values["hit_ready_ms"], 64)
        self.assertEqual(values["first_interactive_ms"], 200)
        for bad in ("", "hit_ready_ms 31\n", "hit_ready_ms 101\n", "hit_ready_ms 90\n" * 2):
            with self.subTest(hit=bad), self.assertRaises(ValueError):
                windows.parse(auto + bad + "caret_ready_ms 100\n" + ACKS, "editor", False, False, [], {})
        with self.assertRaises(ValueError):
            windows.parse(auto + "hit_ready_ms 105\n" + ACKS, "input", False, False, [], {})
        with self.assertRaises(ValueError):
            windows.parse(START + CPU + "hit_ready_ms 50\n" + ACKS, "input", True, False, [], {})

    def test_warmup_ack_excluded_from_distribution(self):
        for fixture, setup in [("input", ""), ("editor", "caret_ready_ms 100\n")]:
            series, evidence = [], {}
            values = windows.parse(START + CPU + setup + ACKS, fixture, True, False, series, evidence)
            self.assertEqual(series, list(range(1, 21)))
            self.assertEqual(values["first_interactive_ms"], 200)
            self.assertEqual(values["input_p50_ms"], 10.5)
            self.assertEqual(values["input_p95_ms"], 19)
            self.assertEqual(evidence["ackMethod"], "wm-gettext-v1")
            self.assertEqual(evidence["ackSinceLaunchMs"][-1], 4200)

    def test_slow_dispatches_must_complete_inside_each_input_deadline(self):
        def run(delay):
            log = START + CPU + "ack_method wm-gettext-v1\n"
            log += "".join(f"ack {i} {delay} {i * 3100}\n" for i in range(1, 22))
            return windows.parse(log, "input", True, False, [], {})

        self.assertEqual(run(750)["input_p50_ms"], 750)
        self.assertEqual(run(2999.75)["input_p50_ms"], 2999.75)
        with self.assertRaisesRegex(ValueError, "timing"):
            run(3000)

    def test_reject_old_or_ambiguous_acknowledgement_method(self):
        for method in ("", "ack_method cached\n", "ack_method wm-gettext-v1\n" * 2):
            records = method + ACKS.split("\n", 1)[1]
            with self.subTest(method=method), self.assertRaises(ValueError):
                windows.parse(START + CPU + records, "input", True, False, [], {})

    def test_reject_invalid_launches(self):
        for records in [START, CPU, START + CPU + CPU, START + "renderer cpu",
                        START + CPU + "d3d12_submit_ms 20", START + "renderer d3d12",
                        START + CPU.replace("30", "33"), START.replace("20", "55") + CPU,
                        START.replace("20", "nan") + CPU, START.replace("20", "-1") + CPU,
                        START + CPU + "ack 1 5 200"]:
            with self.subTest(records=records), self.assertRaises(ValueError):
                windows.parse(records, "studio", True, False, None, {})

    def test_reject_missing_sample_or_guest_mismatch(self):
        for records in [ACKS[:-15], ACKS.replace("ack 3", "ack 4"), ACKS.replace("99", "999"),
                        ACKS.replace("ack 1 99", "ack 1 inf"), ACKS.replace("400\n", "199\n")]:
            with self.subTest(records=records), self.assertRaises(ValueError):
                windows.parse(START + CPU + records, "input", True, False, [], {})
        with self.assertRaises(ValueError):
            windows.parse(START + CPU, "studio", True, True, None, {})
        with self.assertRaises(ValueError):
            windows.parse(START + CPU + ACKS, "editor", True, False, [], {})


if __name__ == "__main__":
    unittest.main()
