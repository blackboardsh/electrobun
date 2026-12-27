import unittest

from metal import frames


class MetalTraceTest(unittest.TestCase):
    def test_interleaved_streams_skips_and_missing_callbacks(self):
        rows = list(frames([
            "App ready",
            "[hop-metal] stream=1 frame=1 presented_s=1.016",
            "[hop-metal] stream=2 frame=1 presented_s=3.4",
            "[hop-metal] stream=1 frame=2 presented_s=0",
            "[hop-metal] stream=1 frame=1 acquire_s=1 acquired_s=1.001 submit_s=1.003 "
            "gpu_start_s=1.005 gpu_end_s=1.009 completed=1",
            "[hop-metal] stream=1 frame=3 presented_s=1.050",
            "[hop-metal] stream=1 frame=2 submit_s=1.020 completed=0",
        ]))
        first, skipped, incomplete, second = rows
        self.assertEqual(first["drawable_wait_ms"], 1)
        self.assertEqual(first["encode_ms"], 2)
        self.assertEqual(first["gpu_ms"], 4)
        self.assertEqual(first["submit_to_present_ms"], 13)
        self.assertNotIn("submit_to_present_ms", skipped)
        self.assertNotIn("gpu_ms", incomplete)
        self.assertEqual(incomplete["present_interval_ms"], 34)
        self.assertNotIn("present_interval_ms", second)

    def test_incomplete_trace_breaks_pacing_until_next_known_presentation(self):
        for missing in ([], ["[hop-metal] stream=1 frame=2 completed=1"]):
            with self.subTest(missing=missing):
                rows = list(frames([
                    "[hop-metal] stream=1 frame=1 presented_s=1.016",
                    *missing,
                    "[hop-metal] stream=1 frame=3 presented_s=1.050",
                    "[hop-metal] stream=1 frame=4 presented_s=1.066",
                ]))
                self.assertNotIn("present_interval_ms", rows[-2])
                self.assertEqual(rows[-1]["present_interval_ms"], 16)

    def test_reject_multiple_processes(self):
        with self.assertRaises(ValueError):
            list(frames(["[hop-metal] stream=1 frame=1 presented_s=1"] * 2))
