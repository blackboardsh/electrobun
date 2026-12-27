import ctypes as ct
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import zig_build


class ZigBuildTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "win32", "requires Windows job objects")
    def test_assignment_includes_processes_spawned_after_the_handshake(self):
        launcher = """import sys, subprocess
if sys.stdin.readline() != 'start\\n':
    sys.exit(1)
with subprocess.Popen([sys.executable, '-c', 'import sys; sys.stdin.read()'], stdin=subprocess.PIPE) as child:
    print(child.pid, flush=True)
    sys.stdin.read()
"""
        with subprocess.Popen([sys.executable, "-c", launcher], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            job = zig_build.WindowsJob(child)
            try:
                child.stdin.write(b"start\n")
                child.stdin.flush()
                grandchild = int(child.stdout.readline())
                self.assertTrue({child.pid, grandchild}.issubset(job.pids()))
                self.assertGreater(job.working_set(), 0)
                self.assertGreater(job.query(9, zig_build.Limits()).peak_job, 0)
            finally:
                job.close()
            child.wait(timeout=10)

    @patch("zig_build.time.monotonic", side_effect=[0, zig_build.DEADLINE_SECONDS + 1])
    @patch("zig_build.WindowsJob")
    @patch("zig_build.subprocess.Popen")
    def test_timeout_closes_the_job(self, spawn, job, clock):
        spawn.return_value.__enter__.return_value.poll.return_value = None
        job.return_value.working_set.return_value = 100
        with self.assertRaises(TimeoutError):
            zig_build.observe({})
        job.return_value.close.assert_called_once()

    def test_job_memory_uses_concurrent_resident_bytes_for_the_whole_tree(self):
        self.assertEqual(ct.sizeof(zig_build.Limits), 144)
        self.assertEqual(ct.sizeof(zig_build.Memory), 72)

        class Api:
            def OpenProcess(self, rights, inherit, pid):
                return pid

            def IsProcessInJob(self, process, job, result):
                result._obj.value = process.value != 3  # PID recycled outside job
                return 1

            def K32GetProcessMemoryInfo(self, process, counters, size):
                counters._obj.peak = 5000
                counters._obj.resident = 100 * process.value
                return 1

            def CloseHandle(self, handle):
                return 1

        job = object.__new__(zig_build.WindowsJob)
        job.pids = lambda: [1, 2, 3]
        job.job = None
        job.api = Api()
        self.assertEqual(job.working_set(), 300)

    @patch("builtins.print")
    @patch("zig_build.subprocess.run")
    def test_paired_order_fresh_installs_and_warm_only_cache_reuse(self, provision, log):
        roots = []

        def observe(env):
            self.assertNotIn("ZIG_LOCAL_CACHE_DIR", env)
            root = Path(env["ELECTROBUN_ZIG_SAMPLE_ROOT"])
            self.assertEqual(Path(env["ZIG_GLOBAL_CACHE_DIR"]), root / "global")
            self.assertFalse((root / "out").exists())
            marker = root / "global" / "warm"
            self.assertEqual(marker.exists(), root in roots)
            marker.touch()
            roots.append(root)
            (root / "out").mkdir()
            slots = int(env["ELECTROBUN_ZIG_SAMPLE_SLOTS"])
            sample = dict(slots=slots, wallMs=30 - slots, arch="arm64", zigVersion="test",
                          runtime="bun", releaseArgs=[], files={"example": "hash"})
            (root / "sample.json").write_text(json.dumps(sample))
            return dict(peakWorkingSetBytes=slots * 100, peakJobCommitBytes=slots * 150)

        with tempfile.TemporaryDirectory() as temp, patch("zig_build.observe", observe), \
                patch.dict("os.environ", ZIG_GLOBAL_CACHE_DIR="stale", ZIG_LOCAL_CACHE_DIR="stale"):
            output = Path(temp) / "report.json"
            zig_build.compare(2, output)
            result = json.loads(output.read_text())
        self.assertEqual(len(set(roots)), 4)
        self.assertEqual(roots[::2], roots[1::2])
        self.assertEqual([s["slots"] for s in result["samples"]], [1, 1, 2, 2, 2, 2, 1, 1])
        self.assertEqual([s["cache"] for s in result["samples"]], ["cold", "warm"] * 4)
        self.assertTrue(result["byteIdentical"])
        for cache in ("cold", "warm"):
            self.assertEqual(result["summary"][cache]["twoMinusOneMs"], [-1, -1])
            self.assertEqual(result["summary"][cache]["serial"]["maxWorkingSetBytes"], 100)
            self.assertEqual(result["summary"][cache]["twoSlots"]["maxJobCommitBytes"], 300)
        self.assertEqual(result["status"], "complete")
