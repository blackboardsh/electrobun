"""Offline tests with fake release metadata, receipts and Linux process samples."""
from collections import Counter
from itertools import permutations, product
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import bundles
import paired
import tree


class TestProbe(unittest.TestCase):
    def test_staging_and_native_payload(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            kit = root / "kit"
            kit.mkdir()
            app = root / "payload"
            (app / "bin").mkdir(parents=True)
            resources = app / "Resources"
            resources.mkdir()
            version = "2.0.9-beta.59"
            target = dict(os="linux", arch="x64")
            manifest = dict(schemaVersion=1, abi={}, product=dict(name="electrobun", version=version))
            for name in list(bundles.BINARIES.values()) + ["bun"]:
                (kit / name).write_text(name)
                (app / "bin" / name).write_text(name)
            (kit / "native-devkit.json").write_text(json.dumps(
                dict(manifest, target=target, layout=dict(runtime=bundles.BINARIES))))
            archive = root / "core.tar.gz"
            archive.write_text("test")
            url = "https://github.com/blackboardsh/electrobun/releases/download/v" + version
            core = dict(url=url + "/electrobun-core-linux-x64.tar.gz", size=4, sha256=bundles.digest(archive))
            (root / "electrobun-artifacts.json").write_text(json.dumps(
                dict(manifest, platforms={"linux-x64": dict(target=target, core=core)})))
            receipt = bundles.release(kit, version, "x64")
            metadata = dict(electrobunVersion=version, mainProcess="bun", runtimeVersions=dict(bun="1"),
                            availableRenderers=["native"], defaultRenderer="native", runtime=dict(rpcTransport="native"))
            (resources / "version.json").write_text('{"channel":"canary"}')
            (resources / "build.json").write_text(json.dumps(metadata))
            bundles.verify_payload(app, receipt)
            (app / "bin/launcher").write_text("wrong")
            with self.assertRaisesRegex(RuntimeError, "Packaged binary"):
                bundles.verify_payload(app, receipt)
            (resources / "version.json").write_text('{"channel":"dev"}')
            with self.assertRaisesRegex(RuntimeError, "Wrong app"):
                bundles.verify_payload(app, receipt)
            archive.write_text("oops")
            with self.assertRaisesRegex(RuntimeError, "archive"):
                bundles.release(kit, version, "x64")

    def test_receipts_require_both_host_sequence_and_dom_text(self):
        data = dict(kind="click", id=1, text="Value 20", eventAtMs=20, domAtMs=20, eventToDomMs=0)
        host = dict(id=1, advanceMs=10, reportMs=26.075)
        message = dict(pid=123, sequence=1, packet=data, host=host)
        reader, writer = os.pipe()
        with os.fdopen(reader, "rb") as pipe:
            os.write(writer, b"log\nBUNVIEW " + json.dumps(message).encode() + b"\n")
            os.close(writer)
            stream = paired.Receipts(pipe)
            _, received = stream.read(1)
            paired.validate(received, 1, 123)
            with self.assertRaisesRegex(RuntimeError, "Missing receipt"):
                stream.read(1)
        for bad in [dict(message, sequence=0), dict(message, pid=1),
                    dict(message, packet=dict(data, text="Value 37")),
                    dict(message, packet=dict(data, eventToDomMs=float("nan"))),
                    dict(message, packet=dict(data, domAtMs=21)),
                    dict(message, packet=dict(data, eventAtMs=float("inf"))),
                    dict(message, host=None), dict(message, host=dict(host, id=2)),
                    dict(message, host=dict(host, advanceMs=27))]:
            with self.assertRaises(RuntimeError):
                paired.validate(bad, 1, 123)
        for key, value in product(("advanceMs", "reportMs"), (float("nan"), float("inf"), -1, True, None)):
            with self.assertRaisesRegex(RuntimeError, "Bun handler timing"):
                paired.validate(dict(message, host={**host, key: value}), 1, 123)

    def test_counterbalance(self):
        self.assertEqual(paired.schedule(False, 3), (50,) * 20)
        for i in range(0, 16, 2):
            gaps = paired.schedule(True, i)
            self.assertEqual(gaps, paired.schedule(True, i + 1))
            self.assertNotEqual(gaps, paired.schedule(True, i + 2))
            self.assertCountEqual((gaps[j:j+3] for j in range(0, len(gaps), 3)), permutations((42, 50, 58)))
            transitions = Counter(zip(gaps, gaps[1:] + gaps[:1]))
            self.assertEqual(transitions, {pair: 2 for pair in product((42, 50, 58), repeat=2)})

    def test_receipt_gap_includes_driver_overhead_and_no_clocks_are_mixed(self):
        for multigap in (False, True):
            gaps = paired.schedule(multigap, 0)
            now, sent = 100.12, []
            def pause(seconds):
                nonlocal now
                now += seconds + 0.001

            def receive(timeout):
                nonlocal now
                sent.append(now)
                now += 0.03
                i = len(sent)
                return now, dict(pid=321, sequence=i,
                                 host=dict(id=i, advanceMs=1000 * i, reportMs=1000 * i + 16),
                                 packet=dict(kind="click", id=i, text=f"Value {17*i + 3}", eventAtMs=i*80,
                                             domAtMs=i*80 + 12, eventToDomMs=12))

            modules = {"Xlib": SimpleNamespace(X=Mock()), "Xlib.ext": SimpleNamespace(xtest=Mock())}
            with patch.dict(sys.modules, modules), patch.object(paired.time, "sleep", pause), \
                 patch.object(paired.time, "monotonic", lambda: now):
                values, clicks = paired.measure_clicks(Mock(), SimpleNamespace(read=receive), 321, 100, 100.1, gaps)
            self.assertEqual(len(clicks), 1 + len(gaps))
            self.assertIsNone(clicks[0]["requestedGapMs"])
            self.assertAlmostEqual(clicks[0]["actualGapMs"], 20)
            self.assertAlmostEqual(values["launch_to_first_receipt_ms"], 150)
            for gap, click in zip(gaps, clicks[1:]):
                self.assertEqual(click["requestedGapMs"], gap)
                self.assertAlmostEqual(click["actualGapMs"], gap + 1)
                self.assertAlmostEqual(click["receiptIntervalMs"], gap + 31)
                self.assertAlmostEqual(click["receiptAtMs"] - click["dispatchAtMs"], 30)
                self.assertEqual(click["bunAdvanceToReportMs"], 16)
            if multigap:
                self.assertEqual(set(values), {"launch_to_first_receipt_ms", "first_dispatch_to_receipt_ms"})
            else:
                self.assertAlmostEqual(values["dispatch_to_receipt_p50_ms"], 30)
                self.assertEqual(values["event_to_dom_p95_ms"], 12)

    def test_matched_kit_controls(self):
        kit = dict(workloadSha256={"view.ts": "v"}, bunSha256="bun", hutchSha256="hutch")
        report = dict(multigap=True, artifacts=dict(baseline=kit, candidate=kit), workloadSha256=kit["workloadSha256"])
        paired.verify_controls(report)
        for key in kit:
            report["artifacts"]["candidate"] = dict(kit, **{key: "changed"})
            with self.assertRaises(RuntimeError):
                paired.verify_controls(report)

    def test_tree_membership_and_tick_units(self):
        def process(pid, name):
            fields = ["S", str(pid - 1)] + ["0"] * 20
            fields[11], fields[12], fields[19], fields[21] = "5", "2", "123", "8"
            return tree.read_stat(f"{pid} ({name}) " + " ".join(fields), 4096)

        rows = [process(11, "launch ) er"), process(12, "bun"), process(13, "WebKitWebProces"), process(1, "init")]
        before = tree.descendants(rows, 11)
        self.assertEqual([r["pid"] for r in before], [11, 12, 13])
        self.assertEqual(before[0]["cpuTicks"], 7)
        after = [dict(row, cpuTicks=9, pssBytes=100) for row in before]
        with patch.object(tree, "snapshot", side_effect=[(1, before), (3, after)]), \
             patch.object(tree.time, "sleep"), patch.object(tree, "end_memory"), \
             patch.object(tree.os, "sysconf", return_value=100):
            values, _ = tree.sample(11, 12, 2)
        self.assertEqual(values, dict(tree_cpu_percent=3, tree_rss_sum_bytes=3 * 8 * 4096, tree_pss_sum_bytes=300))
        del after[2]["pssBytes"]
        values, reason = tree.summarize(before, after, 2, 100, 11, 12)
        self.assertIsNone(values["tree_pss_sum_bytes"])
        self.assertEqual(values["tree_cpu_percent"], 3)
        after[2]["startTicks"] += 1
        self.assertTrue(all(v is None for v in tree.summarize(before, after, 2, 100, 11, 12)[0].values()))

    def test_balanced_blocks_retain_missing_pairs(self):
        order = paired.studio.schedule(["bun"], paired.ROLES, 8, "abba", None)
        rows = [dict(role=role, launchIndex=i, mode=mode, userAgent="WebKit",
                     clicks=[dict(requestedGapMs=g) for g in (None, *paired.schedule(False, i))],
                     values=dict(ms=i + (5 if role == "candidate" else 0))) for i, (role, mode) in enumerate(order)]
        rows[0]["values"]["ms"] = None
        result = paired.comparison(rows)["balancedBlocks"]["bun.webkitgtk-native.ms"]
        self.assertEqual((result["blocks"], result["missingPairs"], result["median"]), (3, 1, 5))
        with self.assertRaisesRegex(RuntimeError, "ABBA"):
            paired.comparison(rows[:-1])

    def test_gap_summaries_keep_roles_and_cadences_separate(self):
        rows = []
        for i, (role, mode) in enumerate(paired.studio.schedule(["bun"], paired.ROLES, 8, "abba", None)):
            delta = 2 if role == "candidate" else 0
            clicks = [dict(requestedGapMs=None)]
            for gap in paired.schedule(True, i):
                clicks.append(dict(requestedGapMs=gap, **{key: gap + delta for key in paired.GAP_FIELDS}))
            rows.append(dict(role=role, launchIndex=i, mode=mode, userAgent="WebKit", clicks=clicks, values={}))
        rows[0]["clicks"][1]["dispatchToReceiptMs"] = 500
        result = paired.comparison(rows, True)
        self.assertEqual(result["balancedBlocks"], {})
        for gap in (42, 50, 58):
            lane = result["byGapMs"][str(gap)]
            self.assertEqual(lane["baseline"]["dispatchToReceiptMs"], dict(count=48, median=gap, mad=0, p95=gap))
            self.assertEqual(lane["candidate"]["dispatchToReceiptMs"]["median"], gap + 2)
            delta = lane["launchMedians"]["balancedBlocks"]["bun.webkitgtk-native.dispatchToReceiptMs"]
            self.assertEqual((delta["blocks"], delta["median"]), (4, 2))
        with self.assertRaisesRegex(RuntimeError, "schedule"):
            paired.comparison(rows, False)
        rows[1]["clicks"][1]["requestedGapMs"] = 50
        with self.assertRaisesRegex(RuntimeError, "schedule"):
            paired.comparison(rows, True)


if __name__ == "__main__":
    unittest.main()
