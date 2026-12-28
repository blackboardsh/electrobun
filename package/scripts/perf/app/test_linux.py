"""Pure Linux sampler and protocol tests. No display or Xlib required."""
import os
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import linux


class TestLinux(unittest.TestCase):
    def test_automatic_launch_probes_driverless_fallback_without_changing_cpu_control(self):
        runner = linux.Runner(Path("work"), None)
        runner.server = Mock()
        runner.server.poll.return_value = None
        runner.env = {"LIBGL_ALWAYS_SOFTWARE": "1", "VK_DRIVER_FILES": "/host/driver.json"}
        for cpu, marker in [(False, True), (True, True), (False, False)]:
            evidence = {}
            reader, writer = os.pipe()
            with os.fdopen(writer, "wb") as feed:
                feed.write(b"Child process spawned with PID 90\nHop ready\n")
                if marker:
                    feed.write(b"Thunder CPU UI\n")
            with os.fdopen(reader, "rb") as stream, patch("linux.subprocess.Popen") as launch, \
                    patch("linux.verify_child", return_value=123), patch("linux.time.sleep"), \
                    patch("linux.studio.stop_group") as stop:
                launch.return_value.stdout = stream
                if marker:
                    values = runner.run(Path("app"), cpu, 0, None, evidence)
                    self.assertIn("bitmap_submit_ms", values)
                    self.assertEqual(evidence["marker"], "Thunder CPU UI")
                else:
                    with self.assertRaisesRegex(RuntimeError, "Missing Spark launch markers"):
                        runner.run(Path("app"), cpu, 0, None, evidence)
                env = launch.call_args.kwargs["env"]
                self.assertEqual(env["HOP_FORCE_CPU"], "1" if cpu else "0")
                self.assertEqual(env["VK_DRIVER_FILES"], "/host/driver.json" if cpu else "/nonexistent")
                self.assertEqual(evidence.get("vkDriverFiles"), None if cpu else "/nonexistent")
                self.assertEqual(runner.env["VK_DRIVER_FILES"], "/host/driver.json")
                stop.assert_called_once_with(launch.return_value)

    def test_verify_parent_session_and_start(self):
        def stat(state="S", ids="90 90 90"):
            return f"91 (spark ) app) {state} {ids} " + "0 " * 15 + "8400 99"

        self.assertEqual(linux.identity(stat(), 90), 8400)
        for bad in (stat("Z"), stat(ids="1 90 90"), stat(ids="90 1 90"), stat(ids="90 90 1")):
            with self.assertRaises(RuntimeError):
                linux.identity(bad, 90)

    def test_context_switches_exclude_departed_and_reused_threads(self):
        counts = linux.switches("Name:\tspark\nvoluntary_ctxt_switches:\t90\nnonvoluntary_ctxt_switches:\t10\n")
        before = {(1, 1): counts, (2, 1): (2, 3), (3, 2): (200, 900)}
        after = {(1, 1): (100, 12), (2, 1): (4, 3), (3, 9): (1, 1)}
        self.assertEqual(linux.switch_rates(before, after, 2), {
            "voluntary_switches_per_s": 6, "involuntary_switches_per_s": 1, "context_switches_per_s": 7,
        })
        with self.assertRaises(RuntimeError):
            linux.switch_rates(before, {(3, 9): (1, 1)}, 2)

    def test_rollup_kib(self):
        self.assertEqual(linux.memory_bytes("Rss:  50 kB\nPss:  12 kB\nPss_Anon:  3 kB\n"),
                         {"rss_bytes": 51200, "pss_bytes": 12288})

    def test_idle_sampling(self):
        root = Mock()
        root.__truediv__ = Mock(return_value=root)
        root.read_text.return_value = "Rss:  10 kB\nPss:  6 kB\n"
        snapshots = [{(1, 2): (1, 1), (2, 2): (2, 2)}, {(1, 2): (3, 1)}]
        evidence = {}
        with patch("linux.Path", return_value=root), patch("linux.ctypes.CDLL") as lib, \
                patch("linux.time.monotonic", side_effect=[4, 6]), patch("linux.time.sleep"), \
                patch("linux.time.clock_gettime_ns", side_effect=[0, 1_000_000]), \
                patch("linux.thread_counts", side_effect=snapshots):
            lib.return_value.clock_getcpuclockid.return_value = 0
            values = linux.idle(99, 2, evidence)
        self.assertEqual(values["cpu_percent"], 0.05)
        self.assertEqual(values["context_switches_per_s"], 1)
        self.assertEqual(evidence["departedThreads"], 1)

    def test_only_owned_mapped_input_layer_is_accepted(self):
        display = Mock()
        unrelated, window, drawing, input_layer = [Mock() for _ in range(4)]
        display.screen().root.query_tree.return_value.children = [unrelated, window]
        unrelated.get_full_property.return_value.value = [17]
        window.get_full_property.return_value.value = [100]
        window.get_wm_name.return_value = b"Spark probe 0"
        window.query_tree.return_value.children = [drawing, input_layer]
        drawing.get_geometry.return_value.depth = 24
        input_layer.get_geometry.return_value = SimpleNamespace(depth=0, width=420, height=300)
        attrs = SimpleNamespace(map_state=2, all_event_masks=5)
        input_layer.get_attributes.return_value = attrs
        masks = SimpleNamespace(IsViewable=2, KeyPressMask=1, ButtonPressMask=4, PropertyChangeMask=8)
        xlib = SimpleNamespace(X=masks, Xatom=SimpleNamespace(CARDINAL=6))
        with patch.dict("sys.modules", {"Xlib": xlib}):
            self.assertEqual(linux.input_window(display, 100), (window, input_layer))
            unrelated.query_tree.assert_not_called()
            attrs.map_state = 0
            with patch("linux.time.monotonic", side_effect=[0, 1, 6]), patch("linux.time.sleep"), \
                    self.assertRaisesRegex(RuntimeError, "No unique mapped"):
                linux.input_window(display, 100)

    def test_title_requires_ordered_ack(self):
        window = Mock()
        display = Mock()
        display.next_event.return_value = SimpleNamespace(window=window)
        window.get_wm_name.side_effect = ["Spark probe 0", "Spark probe 1", "Spark edit mismatch", "Spark probe 4"]
        linux.await_title(display, window, 1)
        for _ in range(2):
            with self.assertRaisesRegex(RuntimeError, "Unexpected Spark"):
                linux.await_title(display, window, 2)


if __name__ == "__main__":
    unittest.main()
