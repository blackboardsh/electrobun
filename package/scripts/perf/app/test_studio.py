"""POSIX tests for the macOS Studio benchmark runner."""
import os
import subprocess
import sys
import time
import unittest
from unittest.mock import Mock, patch

import studio


@unittest.skipUnless(os.name == "posix", "uses POSIX process groups and selectable pipes")
class TestStudio(unittest.TestCase):
    def test_markers_across_reads(self):
        reader, writer = os.pipe()
        with os.fdopen(reader, "rb") as stream, os.fdopen(writer, "wb") as feed:
            feed.write(b"Child process spawned with PID 12345\nHop ready\nThunder CPU UI\n")
            feed.flush()
            # Force one-byte reads to catch parsing PID before the newline.
            read = os.read
            with patch("studio.os.read", side_effect=lambda fd, _: read(fd, 1)):
                pid, values = studio.await_mount(stream, time.monotonic(), True)
        self.assertEqual(pid, 12345)
        self.assertLessEqual(values["spawn_ms"], values["mount_ms"])
        self.assertLessEqual(values["mount_ms"], values["bitmap_submit_ms"])

    def input_report(self, sequence):
        reader, writer = os.pipe()
        with os.fdopen(writer, "wb") as feed:
            feed.write(b"Child process spawned with PID 99\nHop ready\n")
            for i in sequence:
                feed.write(f"Studio input {i} {i * 1000000}\n".encode())
        with os.fdopen(reader, "rb") as stream:
            durations = []
            _, values = studio.await_mount(stream, time.monotonic(), False, input_ms=durations)
        return values, durations

    def test_input_excludes_first_response(self):
        values, durations = self.input_report(range(1, 22))
        self.assertIn("first_interactive_ms", values)
        self.assertEqual(durations, list(range(2, 22)))
        self.assertEqual(values["input_p50_ms"], 11.5)
        self.assertEqual(values["input_p95_ms"], 20)

    def test_input_requires_ordered_acknowledgements(self):
        for sequence in (range(1, 21), [1] * 21):
            with self.assertRaises(RuntimeError):
                self.input_report(sequence)

    def test_input_rejects_excessive_output_before_replies(self):
        reader, writer = os.pipe()
        os.close(writer)  # EOF keeps the descriptor selectable during mocked reads.
        replies = b"".join(f"Studio input {i} 1000\n".encode() for i in range(1, 22))
        chunks = [b"Child process spawned with PID 99\nHop ready\n"]
        chunks.extend([b"x" * 65536] * 16)
        chunks.append(b"\n" + replies)
        with os.fdopen(reader, "rb") as stream, patch("studio.os.read", side_effect=chunks):
            with self.assertRaisesRegex(RuntimeError, "output exceeded"):
                studio.await_mount(stream, time.monotonic(), False, input_ms=[])

    def test_software_must_submit(self):
        reader, writer = os.pipe()
        with os.fdopen(writer, "wb") as feed:
            feed.write(b"Child process spawned with PID 99\nHop ready\n")
        with os.fdopen(reader, "rb") as stream, self.assertRaises(RuntimeError):
            studio.await_mount(stream, time.monotonic(), True)

    def test_idle_interval(self):
        fake = Mock(seconds_per_tick=0.1)
        fake.read.side_effect = [studio.Usage(user=5, system=7, interrupt_wakeups=10),
                                 studio.Usage(user=8, system=9, interrupt_wakeups=50,
                                              resident=123, footprint=110)]
        with patch("studio.time.monotonic", side_effect=[8, 10]), patch("studio.time.sleep"):
            values = studio.Sampler.measure(fake, 98, 1.9)
        self.assertEqual(values, {"cpu_percent": 25, "interrupt_wakeups_per_s": 20,
                                  "rss_bytes": 123, "footprint_bytes": 110})

    def test_termination(self):
        process = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"],
                                   start_new_session=True, stdout=subprocess.PIPE)
        studio.stop_group(process)
        self.assertIsNotNone(process.poll())

    def test_metrics_are_independent(self):
        rows = [{"mode": mode, "values": {"mount_ms": value}} for mode, value in
                [("releaseSmall", 4), ("releaseFast", 12), ("releaseSmall", 10), ("releaseSmall", 100)]]
        self.assertEqual(studio.summarize(rows, "auto"),
                         {"releaseSmall.auto.mount_ms": 10, "releaseFast.auto.mount_ms": 12})


if __name__ == "__main__":
    unittest.main()
