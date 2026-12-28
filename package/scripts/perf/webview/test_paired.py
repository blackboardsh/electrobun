"""Offline tests with fake release metadata, receipts and Linux process samples."""
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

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
        data = dict(kind="click", id=1, text="Value 20", eventToDomMs=0)
        message = dict(pid=123, sequence=1, packet=data)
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
                    dict(message, packet=dict(data, eventToDomMs=float("nan")))]:
            with self.assertRaises(RuntimeError):
                paired.validate(bad, 1, 123)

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
                     values=dict(ms=i + (5 if role == "candidate" else 0))) for i, (role, mode) in enumerate(order)]
        rows[0]["values"]["ms"] = None
        result = paired.comparison(rows)["balancedBlocks"]["bun.webkitgtk-native.ms"]
        self.assertEqual((result["blocks"], result["missingPairs"], result["median"]), (3, 1, 5))
        with self.assertRaisesRegex(RuntimeError, "ABBA"):
            paired.comparison(rows[:-1])


if __name__ == "__main__":
    unittest.main()
