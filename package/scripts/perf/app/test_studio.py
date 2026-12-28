"""POSIX tests for the macOS Studio benchmark runner."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

import studio


@unittest.skipUnless(os.name == "posix", "uses POSIX process groups and selectable pipes")
class TestStudio(unittest.TestCase):
    def test_editor_excludes_button_probe(self):
        with patch("studio.sys.argv", ["studio", "--input", "--editor"]), \
                patch("studio.sys.stderr", io.StringIO()) as stderr, self.assertRaises(SystemExit) as error:
            studio.main()
        self.assertEqual(error.exception.code, 2)
        self.assertIn("--editor", stderr.getvalue().splitlines()[-1])

    def test_editor_workload(self):
        document = studio.editor_document()
        self.assertTrue(document.isascii())
        self.assertEqual(len(document.splitlines()), 2000)
        self.assertEqual(len(document), 122890)
        self.assertEqual(document.index("const entry_1000 = "), 60890)

    @unittest.skipUnless(os.environ.get("HUTCH_ELECTROBUN_DEVKIT_ROOT"), "requires a trusted Hop compiler")
    def test_editor_guest_acknowledges_only_valid_edits(self):
        kit = Path(os.environ["HUTCH_ELECTROBUN_DEVKIT_ROOT"]).resolve()
        for auto in (False, True):
            with self.subTest(windows_hit_test=auto), tempfile.TemporaryDirectory() as folder:
                resources = studio.compile_fixture(kit, Path(folder), studio.EDITOR, os.environ.copy(),
                                                   windows_hit_test=auto)
                options = ["--windows-hit-test"] if auto else []
                subprocess.run(["node", studio.EDITOR / "check.mjs", resources / "main.wasm", *options],
                               input=studio.editor_document(), text=True, timeout=30, check=True)

    def test_order_is_balanced_for_each_mode(self):
        roles = ("baseline", "candidate")
        initial = [(role, mode) for mode in studio.MODES for role in roles]
        for order in ("abba", "shuffle"):
            def schedule(seed):
                return list(studio.schedule(studio.MODES, roles, 5, order, seed))

            launches = schedule(27)
            self.assertEqual(launches, schedule(27))
            if order == "abba":
                self.assertEqual(launches[:4], initial)
            else:
                self.assertNotEqual(launches, schedule(1))
            self.assertEqual(len(launches), 20)
            for i in range(0, 20, 4):
                self.assertCountEqual(launches[i:i+4], initial)
                self.assertEqual(launches[i][1], launches[i+1][1])
                if i % 8:
                    self.assertEqual(launches[i:i+4], launches[i-4:i][::-1])

    def test_size_breakdown_preserves_binary_and_resources(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            original = bytes.fromhex("cffaedfe") + b"debug symbols"
            for name in ("MacOS/spark", "Resources/fixture"):
                path = root / "Contents" / name
                path.parent.mkdir(parents=True)
                path.write_bytes(original)
            def strip(command, **options):
                self.assertTrue(options["check"])
                self.assertEqual(command[-1], root / "Contents/MacOS/spark")
                self.assertNotIn(root, command[-2].parents)
                command[-2].write_bytes(original[:4])
            with patch("studio.subprocess.run", side_effect=strip) as run:
                result = studio.bundle_sizes(root)
            run.assert_called_once()
            self.assertEqual(result["totals"]["bytes"], 2 * len(original))
            self.assertEqual(result["totals"]["strippedBytes"], len(original) + 4)
            self.assertEqual(result["files"]["Contents/Resources/fixture"]["strippedBytes"], len(original))
            self.assertEqual(result["totals"]["gzipBytes"], sum(r["gzipBytes"] for r in result["files"].values()))
            self.assertEqual((root / "Contents/MacOS/spark").read_bytes(), original)
            with patch("studio.subprocess.run", side_effect=subprocess.CalledProcessError(1, "strip")):
                with self.assertRaises(subprocess.CalledProcessError):
                    studio.bundle_sizes(root)

    def test_paired_report(self):
        compilers = []
        launches = []

        def execute(command, **options):
            self.assertTrue(all(p.is_absolute() for p in command[1:]))
            if command[1].name == "hop-compiler.mjs":
                compilers.append(command[1].parent.name)
                command[3].write_bytes(b"guest")
            else:
                _, _, kit, resources, output, _ = command
                root = output / "PerfStudio.app/Contents"
                (root / "MacOS").mkdir(parents=True)
                (root / "MacOS/libElectrobunCore.dylib").write_bytes(kit.name.encode())
                shutil.copytree(resources, root / "Resources")

        def launch(app, sampler, cpu, seconds, durations, input_frames):
            self.assertIsNone(input_frames)
            role = app.parent.parent.name
            launches.append((role, seconds))
            return {"mount_ms": len(launches) if role == "baseline" else 100}

        with tempfile.TemporaryDirectory() as folder:
            args = ["studio", "--warmups", "2", "--samples", "2", "--mode", "releaseSmall"]
            for role, flag in (("candidate", "--devkit"), ("baseline", "--baseline-devkit")):
                kit = Path(folder) / role
                kit.mkdir()
                (kit / "native-devkit.json").write_text(json.dumps({
                    "product": {"version": role}, "target": {"os": "macos", "arch": "arm64"}}))
                args.extend([flag, os.path.relpath(kit)])
            report = io.StringIO()
            with patch("studio.sys.argv", args), patch("studio.sys.platform", "darwin"), \
                    patch("studio.platform.machine", return_value="arm64"), patch("studio.platform.mac_ver"), \
                    patch("studio.Sampler"), patch("studio.subprocess.run", side_effect=execute), \
                    patch("studio.run", side_effect=launch), redirect_stdout(report):
                studio.platform.mac_ver.return_value = ("test", (), "")
                studio.main()
        self.assertEqual(compilers, ["baseline"])
        self.assertEqual(launches, [(role, seconds) for seconds in (0, 5)
                                    for role in ("baseline", "candidate", "candidate", "baseline")])
        result = json.loads(report.getvalue())
        baseline = result["baseline"]
        self.assertNotEqual(result["coreSha256"], baseline["coreSha256"])
        self.assertEqual(set(result["workloadSha256"]), {"view.html", "style.css", "main.wasm"})
        self.assertEqual(result["metrics"]["releaseSmall.auto.mount_ms"], 100)
        self.assertEqual(baseline["metrics"]["releaseSmall.auto.mount_ms"], 6.5)
        self.assertEqual([r["launchIndex"] for r in result["samples"]], [1, 2])
        self.assertEqual([r["launchIndex"] for r in baseline["samples"]], [0, 3])
        change = result["balancedDeltas"]["releaseSmall.auto.mount_ms"]
        self.assertEqual(change["blocks"], 1)
        self.assertEqual(change["median"], 93.5)
        self.assertEqual(change["reference"], 6.5)

    def test_invalid_baseline_stops_before_compilation(self):
        with tempfile.TemporaryDirectory() as folder:
            manifest = {"target": {"os": "linux", "arch": "arm64"}}
            (Path(folder) / "native-devkit.json").write_text(json.dumps(manifest))
            with patch("studio.sys.argv", ["studio", "--baseline-devkit", folder]), \
                    patch("studio.sys.platform", "darwin"), patch("studio.sys.stderr", io.StringIO()), \
                    patch("studio.compile_fixture") as compiler, self.assertRaises(SystemExit):
                studio.main()
            compiler.assert_not_called()

    def test_changed_fixture_fails(self):
        def bundle(command, **options):
            target = command[4] / "PerfStudio.app/Contents/Resources"
            target.mkdir(parents=True)
            (target / "main.wasm").write_bytes(b"unexpected")

        with tempfile.TemporaryDirectory() as folder, patch("studio.subprocess.run", side_effect=bundle):
            root = Path(folder)
            with self.assertRaisesRegex(RuntimeError, "Bundler changed main.wasm"):
                studio.build(root, root / "out", ("releaseSmall",), root, {"main.wasm": "other"}, {}, False)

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
        self.assertFalse(any(k.startswith("edit_") for k in values))
        self.assertEqual(durations, list(range(2, 22)))
        self.assertEqual(values["input_p50_ms"], 11.5)
        self.assertEqual(values["input_p95_ms"], 20)

    def test_input_requires_ordered_acknowledgements(self):
        for sequence in (range(1, 21), [1] * 21):
            with self.assertRaises(RuntimeError):
                self.input_report(sequence)

    def test_appkit_edit_phases_preserve_end_to_end_acks_on_cpu_and_metal(self):
        for cpu in (True, False):
            with self.subTest(cpu=cpu):
                chunks = [b"Child process spawned with PID 98\nHop ready\n"]
                if cpu:
                    chunks.append(b"Thunder CPU UI\n")
                for i in range(1, 22):
                    if not cpu:
                        chunks.append(f"Studio dispatch {i} {i}.0\n".encode())
                    insert_ms, total_ms = (700, 1000) if i == 1 else (i - 1, 21)
                    chunks.extend([b"Studio ins", f"ert {i} {insert_ms}000000\nStudio input ".encode(),
                                   f"{i} {total_ms}000000\n".encode()])
                if not cpu:
                    chunks.extend([b"Studio dispatch end 22.0\n",
                                   b"[hop-metal] stream=1 frame=1 acquire_s=21.01 acquired_s=21.02 "
                                   b"submit_s=21.03 completed=1\n", b""])
                reader, writer = os.pipe()
                os.close(writer)
                edits, acks, nearby = {}, [], None if cpu else []
                with os.fdopen(reader, "rb") as stream, patch("studio.os.read", side_effect=chunks):
                    _, values = studio.await_mount(stream, time.monotonic(), cpu, input_ms=acks,
                                                   input_frames=nearby, appkit_edits=edits)
                self.assertEqual(acks, [21] * 20)
                self.assertEqual(values["input_p95_ms"], 21)
                self.assertEqual(edits["firstInsertTextMs"], 700)
                self.assertEqual(edits["firstPostInsertAckMs"], 300)
                self.assertEqual(edits["insertTextMs"], list(range(1, 21)))
                self.assertEqual(edits["postInsertAckMs"], list(range(20, 0, -1)))
                for name in ("edit_insert_text", "edit_post_insert_ack"):
                    self.assertEqual(values[name + "_p50_ms"], 10.5)
                    self.assertEqual(values[name + "_p95_ms"], 19)
                if not cpu:
                    self.assertEqual(nearby[-1]["dispatch_to_submit_ms"], 30)

    def test_appkit_edits_reject_missing_duplicate_out_of_order_and_impossible_splits(self):
        replies = [(i, 100) for i in studio.INPUT_SEQUENCE]
        markers = [f"Studio insert {i} 70\n".encode() for i in studio.INPUT_SEQUENCE]
        for replacement in ([], [markers[0]] * 2, [markers[1]], [b"Studio insert 1 101\n"]):
            with self.subTest(replacement=replacement), self.assertRaisesRegex(RuntimeError, "AppKit"):
                studio.appkit_edit_metrics(b"".join(replacement + markers[1:]), replies, {})

    def test_metal_timing_collects_late_callbacks_after_final_input(self):
        reader, writer = os.pipe()
        os.close(writer)
        chunks = [b"Child process spawned with PID 98\nHop ready\n"]
        for i in range(1, 22):
            chunks.append(f"Studio dispatch {i} {i}.0\nStudio input {i} 1000000\n".encode())
        chunks.extend([b"Studio dispatch en", b"d 22.0\n",
                       b"[hop-metal] stream=1 frame=5 presented_s=21.02\n",
                       b"[hop-metal] stream=1 frame=4 presented_s=20.98\n",
                       b"[hop-metal] stream=1 frame=5 acquire_s=21.001 acquired_s=21.002 "
                       b"submit_s=21.005 completed=1\n[hop-metal] strea", b""])
        nearby, acks, pacing = [], [], {}
        with os.fdopen(reader, "rb") as stream, patch("studio.os.read", side_effect=chunks):
            pid, values = studio.await_mount(stream, time.monotonic(), False, input_ms=acks, input_frames=nearby,
                                             pacing=pacing)
        self.assertEqual(pid, 98)
        self.assertEqual(acks, [1] * 20)
        self.assertEqual(values["input_p50_ms"], 1)
        self.assertEqual(len(nearby), 21)
        self.assertEqual(nearby[-1]["dispatch_to_present_ms"], 20)
        self.assertEqual(pacing["present_interval_ms"], dict(samples=1, p50=40, p95=40, max=40))
        self.assertNotIn("present_interval_ms", values)

    def test_metal_timing_rejects_fallback_and_incomplete_driver_output(self):
        with self.assertRaisesRegex(RuntimeError, "software fallback"):
            studio.parse_input_frames(b"Thunder CPU UI\n")
        with self.assertRaisesRegex(RuntimeError, "dispatch sequence"):
            studio.parse_input_frames(b"Studio dispatch 2 1.0\nStudio dispatch end 2.0\n")

    def test_metal_timing_requires_an_instrumented_automatic_renderer(self):
        for flags in ([], ["--input", "--cpu"], ["--editor", "--cpu"]):
            with patch("studio.sys.argv", ["studio", "--metal-timing", *flags]), \
                    patch("studio.sys.stderr", io.StringIO()) as stderr, self.assertRaises(SystemExit) as error:
                studio.main()
            self.assertEqual(error.exception.code, 2)
            self.assertIn("--metal-timing requires", stderr.getvalue())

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

    def test_adjacent_differences_preserve_order_across_changing_load(self):
        def launch(index, value):
            return {"launchIndex": index, "mode": "releaseFast", "values": {"mount_ms": value}}

        before = [launch(0, 10), launch(3, 90), launch(4, 110)]
        after = [launch(1, 8), launch(2, 1000), launch(5, 100)]
        self.assertEqual(studio.paired_deltas(after, before, "auto")["releaseFast.auto.mount_ms"],
                         {"pairs": 3, "median": -2, "mad": 8, "lower": 2, "higher": 1})
        with self.assertRaises(ValueError):
            studio.paired_deltas(after[::-1], before, "auto")
        before[1]["values"] = after[1]["values"] = {}
        with self.assertRaises(ValueError):
            studio.paired_deltas(after, before, "auto", balanced={})

    def test_blocks_cancel_linear_drift_and_exclude_a_trailing_round(self):
        for order in ("abba", "shuffle"):
            roles = {"candidate": [], "baseline": []}
            for i, (role, mode) in enumerate(studio.schedule(studio.MODES, roles, 5, order, 42)):
                # Steep common drift plus a real effect. The final unbalanced
                # round has an artificial outlier and must stay out of blocks.
                diff = 900 if i >= 16 else 4 if mode == "releaseFast" else -2
                value = 100 + i * 10 + (diff if role == "candidate" else 0)
                roles[role].append({"mode": mode, "launchIndex": i, "values": {"mount_ms": value}})
            blocks = {}
            adjacent = studio.paired_deltas(**roles, backend="auto", balanced=blocks)
            for mode, expected in zip(studio.MODES, [-2, 4]):
                key = mode + ".auto.mount_ms"
                self.assertEqual(adjacent[key]["pairs"], 5)
                self.assertEqual(blocks[key]["blocks"], 2)
                self.assertEqual(blocks[key]["unmatchedPairs"], 1)
                self.assertEqual(blocks[key]["median"], expected)
                self.assertEqual(blocks[key]["mad"], 0)

    def test_blocks_require_reversal_and_never_close_gaps_in_metal_coverage(self):
        def launch(i, duration, missing=False):
            frames = [{"status": "observed", "presentation": "missing",
                       "gpu_ms": duration, "dispatch_to_submit_ms": 12} for _ in range(21)]
            if missing:
                del frames[4]["gpu_ms"]
            return {"mode": "releaseFast", "launchIndex": i, "values": {}, "inputFrames": frames}
        control = [launch(i, 1) for i in (0, 3, 4, 7)]
        trial = [launch(1, 2, True), launch(2, 100), launch(5, 2), launch(6, 4)]
        blocks = {}
        adjacent = studio.paired_deltas(trial, control, "auto", balanced=blocks)
        gpu = "releaseFast.auto.metal_gpu_p50_ms"
        self.assertEqual(adjacent[gpu]["pairs"], 3)
        self.assertEqual(blocks[gpu], {"blocks": 1, "missingPairs": 1, "unmatchedPairs": 1,
                                      "lower": 0, "higher": 1, "median": 2, "mad": 0, "reference": 1})
        self.assertEqual(blocks["releaseFast.auto.metal_dispatch_to_submit_p95_ms"]["blocks"], 2)
        absent = "releaseFast.auto.metal_dispatch_to_present_p50_ms"
        self.assertNotIn(absent, adjacent)
        self.assertEqual(blocks[absent], {"blocks": 0, "missingPairs": 4, "unmatchedPairs": 0})
        trial[1]["launchIndex"], control[1]["launchIndex"] = 3, 2
        with self.assertRaisesRegex(ValueError, "reversed"):
            studio.paired_deltas(trial, control, "auto", balanced={})

    def test_metal_phase_deltas_separate_first_command_and_complete_steady_intervals(self):
        def launch(i, delay, incomplete=False, legacy=False):
            log = ["[hop-metal] stream=1 frame=1 acquire_s=0.5 acquired_s=0.53 submit_s=0.54 "
                   f"gpu_start_s=0.55 gpu_end_s=0.5{5 + delay} completed=1"]
            for j in range(1, 22):
                gpu = "" if incomplete and j == 5 else f"gpu_start_s={j}.004 gpu_end_s={j}.00{4 + delay}"
                log.extend([f"Studio dispatch {j} {j}.0",
                            f"[hop-metal] stream=1 frame={j+1} acquire_s={j}.0 acquired_s={j}.001 "
                            f"submit_s={j}.003 {gpu} completed=1"])
            pacing = {}
            frames = studio.parse_input_frames(("\n".join(log) + "\nStudio dispatch end 22.0\n").encode(), pacing)
            if legacy:
                del pacing["firstCommand"]
                for frame in frames:
                    for key in ("drawable_wait_ms", "encode_ms", "submit_to_gpu_start_ms", "dispatch_to_gpu_end_ms"):
                        del frame[key]
            return {"mode": "releaseFast", "launchIndex": i, "values": {"mount_ms": 10},
                    "inputFrames": frames, "evidence": {"metalPacing": pacing}}

        control = [launch(i, 1) for i in (0, 3, 4, 7)]
        candidate = [launch(i, 2, incomplete=i == 1) for i in (1, 2, 5, 6)]
        prefix = "releaseFast.auto.metal_"
        blocks = {}
        studio.paired_deltas(candidate, control, "auto", balanced=blocks)
        self.assertEqual(blocks[prefix + "first_command_gpu_ms"]["median"], 10)
        self.assertEqual(blocks[prefix + "first_command_acquire_to_gpu_end_ms"]["blocks"], 2)
        for metric in ("gpu", "dispatch_to_gpu_end", "submit_to_gpu_start"):
            self.assertEqual(blocks[prefix + metric + "_p50_ms"]["blocks"], 1)
            self.assertEqual(blocks[prefix + metric + "_p95_ms"]["missingPairs"], 1)
        self.assertEqual(blocks[prefix + "dispatch_to_gpu_end_p50_ms"]["median"], 1)
        self.assertEqual(blocks[prefix + "encode_p95_ms"]["blocks"], 2)
        self.assertEqual(blocks[prefix + "drawable_wait_p50_ms"]["reference"], 1)

        control[2] = launch(4, 1, legacy=True)
        blocks = {}
        studio.paired_deltas(candidate, control, "auto", balanced=blocks)
        self.assertEqual(blocks[prefix + "first_command_gpu_ms"]["blocks"], 1)
        self.assertEqual(blocks[prefix + "gpu_p50_ms"]["blocks"], 1)
        self.assertEqual(blocks[prefix + "dispatch_to_gpu_end_p50_ms"]["blocks"], 0)
        self.assertEqual(blocks[prefix + "dispatch_to_submit_p50_ms"]["blocks"], 2)
        self.assertEqual(blocks["releaseFast.auto.mount_ms"]["blocks"], 2)

    def test_metrics_are_independent(self):
        rows = [{"mode": mode, "values": {"mount_ms": value}} for mode, value in
                [("releaseSmall", 4), ("releaseFast", 12), ("releaseSmall", 10), ("releaseSmall", 100)]]
        self.assertEqual(studio.summarize(rows, "auto"),
                         {"releaseSmall.auto.mount_ms": 10, "releaseFast.auto.mount_ms": 12})


if __name__ == "__main__":
    unittest.main()
