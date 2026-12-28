import unittest

from metal import frames, input_frames, summarize_inputs


class MetalTraceTest(unittest.TestCase):
    def test_pacing_retains_visible_intervals_even_when_no_input_can_be_attributed(self):
        pacing = {}
        rows = list(input_frames([
            "[hop-metal] stream=1 frame=3 presented_s=1.050",
            "[hop-metal] stream=1 frame=1 presented_s=1.016",
            "[hop-metal] stream=1 frame=2 presented_s=0",
            "[hop-metal] stream=1 frame=2 completed=0",
            "[hop-metal] stream=1 frame=4 presented_s=1.066",
            "[hop-metal] stream=1 frame=5 completed=1",
            "[hop-metal] stream=1 frame=6 presented_s=1.123",
            "[hop-metal] stream=1 frame=9 presented_s=1.222",
        ], [1, 2], pacing=pacing))
        self.assertEqual(rows[0]["status"], "missing")
        self.assertEqual(pacing["presentation"], dict(shown=5, skipped=1, invalid=0, missing=1))
        self.assertEqual(pacing["present_interval_ms"], dict(samples=2, p50=25, p95=34, max=34))
        self.assertEqual(pacing["missingFrameIds"], 2)
        self.assertEqual(pacing["missingCompletions"], 5)
        self.assertEqual(pacing["failedCompletions"], 1)

    def test_invalid_presentation_breaks_interval_and_never_inserts_zero(self):
        for stamp in ("-1", "nan", "inf", "0.95", "1.00", "1.02"):
            with self.subTest(stamp=stamp):
                pacing = {}
                list(input_frames([
                    "[hop-metal] stream=1 frame=1 presented_s=1",
                    "[hop-metal] stream=1 frame=2 submit_s=1.01 completed=1 gpu_start_s=1.012 gpu_end_s=1.025",
                    f"[hop-metal] stream=1 frame=2 presented_s={stamp}",
                    "[hop-metal] stream=1 frame=3 presented_s=1.05",
                ], [1, 2], pacing=pacing))
                self.assertEqual(pacing["presentation"]["invalid"], 1)
                self.assertEqual(pacing["present_interval_ms"], {"samples": 0})

    def test_pacing_percentile_uses_nearest_rank(self):
        pacing = {}
        stamps = [1000 + i * 16 for i in range(20)] + [1500]
        list(input_frames([f"[hop-metal] stream=1 frame={i} presented_s={value / 1000}"
                           for i, value in enumerate(stamps, 1)], [1, 2], pacing=pacing))
        self.assertEqual(pacing["present_interval_ms"], dict(samples=20, p50=16, p95=16, max=196))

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


class InputFrameTest(unittest.TestCase):
    def test_first_command_precedes_input_and_uses_frame_ids_instead_of_callback_order(self):
        pacing = {}
        row, = input_frames([
            "[hop-metal] stream=1 frame=2 acquire_s=2.001 acquired_s=2.002 submit_s=2.004 "
            "gpu_start_s=2.007 gpu_end_s=2.011 completed=1",
            "[hop-metal] stream=1 frame=1 presented_s=1.050",
            "[hop-metal] stream=1 frame=1 acquire_s=1 acquired_s=1.010 submit_s=1.030 "
            "gpu_start_s=1.035 gpu_end_s=1.042 completed=1",
        ], [2, 3], pacing=pacing)
        self.assertEqual(pacing["firstCommand"], dict(
            frame=1, status="observed", presentation="shown", drawable_wait_ms=10,
            encode_ms=20, submit_to_gpu_start_ms=5, gpu_ms=7, acquire_to_gpu_end_ms=42,
            submit_to_present_ms=20))
        self.assertEqual(row, dict(input=1, dispatch_s=2, candidates=1, status="observed",
                                   frame=2, drawable_wait_ms=1, encode_ms=2, dispatch_to_submit_ms=4,
                                   submit_to_gpu_start_ms=3, gpu_ms=4, dispatch_to_gpu_end_ms=11,
                                   presentation="missing"))

    def test_first_command_never_falls_forward_or_counts_failed_work(self):
        later = "[hop-metal] stream=1 frame=2 acquire_s=2 acquired_s=2.1 submit_s=2.2 completed=1"
        for early, status in [
            ([], "missing"), (["presented_s=1.5"], "missing"),
            (["acquire_s=1 acquired_s=1.1 submit_s=1.2 completed=0"], "invalid"),
            (["acquire_s=1 acquired_s=1.3 submit_s=1.2 completed=1"], "invalid"),
            (["acquire_s=1 acquired_s=1.1 submit_s=inf completed=1"], "invalid"),
        ]:
            with self.subTest(early=early):
                pacing = {}
                lines = [later] + ["[hop-metal] stream=1 frame=1 " + text for text in early]
                row, = input_frames(lines, [2, 3], pacing=pacing)
                self.assertEqual(row["status"], "observed")
                self.assertEqual(pacing["firstCommand"]["status"], status)
                self.assertNotIn("encode_ms", pacing["firstCommand"])

    def test_gpu_clock_must_follow_submit_and_advance_for_both_first_and_input_samples(self):
        for start, end in [("1.1", "1.3"), ("1.2", "1.2"), ("nan", "1.4"), ("1.3", "inf")]:
            with self.subTest(start=start, end=end):
                pacing = {}
                row, = input_frames([
                    "[hop-metal] stream=1 frame=1 acquire_s=1 acquired_s=1.1 submit_s=1.2 "
                    f"gpu_start_s={start} gpu_end_s={end} completed=1",
                ], [1, 2], pacing=pacing)
                for sample in (row, pacing["firstCommand"]):
                    self.assertEqual(sample["drawable_wait_ms"], 100)
                    self.assertEqual(sample["encode_ms"], 100)
                    self.assertNotIn("gpu_ms", sample)
                    self.assertNotIn("submit_to_gpu_start_ms", sample)
                self.assertNotIn("acquire_to_gpu_end_ms", pacing["firstCommand"])
                self.assertNotIn("dispatch_to_gpu_end_ms", row)

    def test_nonmonotonic_presentation_is_excluded_from_both_latency_and_pacing(self):
        lines = [
            "[hop-metal] stream=1 frame=1 presented_s=1.5",
            "[hop-metal] stream=1 frame=2 acquire_s=1.1 acquired_s=1.2 submit_s=1.3 completed=1",
            "[hop-metal] stream=1 frame=2 presented_s=1.4",
        ]
        self.assertNotIn("submit_to_present_ms", list(frames(lines))[1])
        pacing = {}
        row, = input_frames(lines, [1, 2], pacing=pacing)
        self.assertEqual(pacing["presentation"]["invalid"], 1)
        self.assertEqual(row["presentation"], "invalid")
        self.assertEqual(row["dispatch_to_submit_ms"], 300)
        self.assertNotIn("dispatch_to_present_ms", row)

    def test_uses_frame_times_across_out_of_order_callbacks(self):
        rows = list(input_frames([
            "[hop-metal] stream=1 frame=3 presented_s=3.01",
            # Acquisition started before input 2. Submission alone could match it.
            "[hop-metal] stream=1 frame=2 acquire_s=1.99 acquired_s=2 submit_s=2.001 completed=1",
            "[hop-metal] stream=1 frame=3 acquire_s=2.002 acquired_s=2.003 submit_s=2.005 "
            "gpu_start_s=2.01 gpu_end_s=2.012 completed=1",
        ], [1, 2, 3, 4]))
        self.assertEqual([row["status"] for row in rows], ["invalid", "observed", "missing"])
        self.assertEqual(rows[1]["frame"], 3)
        self.assertEqual(rows[1]["dispatch_to_submit_ms"], 5)
        self.assertEqual(rows[1]["gpu_ms"], 2)
        self.assertEqual(rows[1]["submit_to_gpu_start_ms"], 5)
        self.assertEqual(rows[1]["dispatch_to_gpu_end_ms"], 12)
        self.assertEqual(rows[1]["dispatch_to_present_ms"], 1010)
        self.assertNotIn("dispatch_to_submit_ms", rows[0])

    def test_ambiguous_missing_and_failed_intervals_have_no_samples(self):
        rows = list(input_frames([
            "[hop-metal] stream=1 frame=1 acquire_s=1 acquired_s=1.1 submit_s=1.2 completed=1",
            "[hop-metal] stream=1 frame=2 acquire_s=2 acquired_s=2.1 submit_s=2.2 completed=1",
            "[hop-metal] stream=1 frame=3 acquire_s=2.5 acquired_s=2.6 submit_s=2.7 completed=1",
            "[hop-metal] stream=1 frame=4 presented_s=3.3",
            "[hop-metal] stream=1 frame=5 acquire_s=4 acquired_s=4.1 submit_s=4.2 completed=0",
            "[hop-metal] stream=1 frame=6 acquire_s=5 acquired_s=5.2 submit_s=5.1 completed=1",
        ], [1, 2, 3, 4, 5, 6]))
        report = summarize_inputs([rows])
        self.assertEqual(report["intervals"], {"observed": 0, "ambiguous": 1, "missing": 1, "invalid": 2})
        self.assertEqual(report["dispatch_to_submit_ms"], {"samples": 0, "launches": 0})
        self.assertEqual(report["encode_ms"], {"samples": 0, "launches": 0})
        self.assertEqual(report["drawable_wait_ms"], {"samples": 0, "launches": 0})

    def test_unavailable_or_impossible_times_do_not_contribute_latency(self):
        trace = [f"[hop-metal] stream=1 frame={i} acquire_s={i} acquired_s={i}.01 submit_s={i}.02 "
                 f"gpu_start_s={i}.05 gpu_end_s={end} completed=1"
                 for i, end in enumerate(["1.06", "2.02", "nan", "4.1", "inf", "6.2"], 1)]
        trace.extend(f"[hop-metal] stream=1 frame={i} presented_s={shown}"
                     for i, shown in enumerate(["1.9", "0", "2.99", "4.06", "nan"], 1))
        rows = list(input_frames(trace, range(1, 8)))
        report = summarize_inputs([rows])
        self.assertEqual(report["dispatch_to_submit_ms"]["samples"], 5)
        self.assertEqual(report["presentation"], {"reported": 0, "missing": 1, "invalid": 3, "skipped": 1})
        self.assertEqual(report["gpu_ms"], {"samples": 2, "launches": 1, "p50": 100, "p95": 150})
        self.assertEqual(report["dispatch_to_present_ms"], {"samples": 0, "launches": 0})

    def test_requires_one_stream_and_strictly_ordered_dispatches(self):
        lines = ["[hop-metal] stream=1 frame=1 presented_s=1"]
        for bounds in ([0, 1], [1, 1], [2, 1], [1, float("inf")]):
            with self.assertRaises(ValueError):
                list(input_frames(lines, bounds))
        for logs in ([], lines + ["[hop-metal] stream=2 frame=1 presented_s=2"]):
            with self.assertRaises(ValueError):
                list(input_frames(logs, [1, 2]))

    def test_each_launch_has_equal_weight_even_when_timings_are_sparse(self):
        missing = {"status": "missing"}
        def sample(value):
            return {"status": "observed", "dispatch_to_submit_ms": value, "presentation": "missing"}
        summary = summarize_inputs([
            [sample(100), sample(1), sample(3)], [missing, missing, sample(8)], [missing] * 3,
        ])
        self.assertEqual(summary["dispatch_to_submit_ms"],
                         {"samples": 3, "launches": 2, "p50": 5, "p95": 5.5})
