"""Compare the Windows package's Zig phase with one and two project slots."""
import argparse
import ctypes as ct
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

PACKAGE = Path(__file__).resolve().parents[3]
POLL_SECONDS = 0.1
DEADLINE_SECONDS = 25 * 60
HANDLE, DWORD, SIZE = ct.c_void_p, ct.c_uint32, ct.c_size_t


# Win64 JOBOBJECT_EXTENDED_LIMIT_INFORMATION and PROCESS_MEMORY_COUNTERS.
class Limits(ct.Structure):
    _fields_ = [
        ("times", ct.c_int64 * 2), ("flags", DWORD), ("working_sets", SIZE * 2),
        ("active_process_limit", DWORD), ("affinity", SIZE), ("priority", DWORD),
        ("scheduling_class", DWORD), ("io", ct.c_uint64 * 6),
        ("process_limit", SIZE), ("job_limit", SIZE), ("peak_process", SIZE), ("peak_job", SIZE),
    ]


class Processes(ct.Structure):
    _fields_ = [("assigned", DWORD), ("count", DWORD), ("pids", SIZE * 1024)]


class Memory(ct.Structure):
    _fields_ = [("cb", DWORD), ("faults", DWORD), ("peak", SIZE), ("resident", SIZE), ("other", SIZE * 6)]


def checked(value):
    if not value:
        raise ct.WinError(ct.get_last_error())
    return value


class WindowsJob:
    """One job per phase. The coordinator owns the sole, non-inherited handle."""
    def __init__(self, child):
        api = ct.WinDLL("kernel32", use_last_error=True)
        api.CreateJobObjectW.restype = HANDLE
        api.OpenProcess.restype = HANDLE
        self.api = api
        self.job = HANDLE(checked(api.CreateJobObjectW(None, None)))
        try:
            limits = Limits(flags=0x2000)  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            checked(api.SetInformationJobObject(self.job, 9, ct.byref(limits), ct.sizeof(limits)))
            # The child is waiting on stdin. It cannot launch Hutch until
            # assignment succeeds, including inside an Actions runner job.
            checked(api.AssignProcessToJobObject(self.job, HANDLE(int(child._handle))))
        except BaseException:
            self.close()
            raise

    def close(self):
        checked(self.api.CloseHandle(self.job))

    def query(self, kind, data):
        checked(self.api.QueryInformationJobObject(self.job, kind, ct.byref(data), ct.sizeof(data), None))
        return data

    def pids(self):
        group = self.query(3, Processes())  # JobObjectBasicProcessIdList
        return group.pids[:group.count]

    def working_set(self):
        total = 0
        for pid in self.pids():
            handle = HANDLE(self.api.OpenProcess(0x0410, False, pid))  # QUERY_INFORMATION | VM_READ
            try:
                checked(handle)
                member = DWORD()
                checked(self.api.IsProcessInJob(handle, self.job, ct.byref(member)))
                if member.value:
                    counters = Memory(cb=ct.sizeof(Memory))
                    checked(self.api.K32GetProcessMemoryInfo(handle, ct.byref(counters), counters.cb))
                    total += counters.resident
            except OSError:
                if pid in self.pids():
                    raise
            finally:
                if handle:
                    self.api.CloseHandle(handle)
        return total


def observe(env):
    with subprocess.Popen([sys.executable, "-B", __file__, "--worker"], stdin=subprocess.PIPE, env=env) as child:
        job = None
        try:
            job = WindowsJob(child)
            child.stdin.write(b"start\n")
            child.stdin.close()
            deadline = time.monotonic() + DEADLINE_SECONDS
            peak = samples = 0
            while child.poll() is None:
                peak = max(peak, job.working_set())
                samples += 1
                if time.monotonic() >= deadline:
                    raise TimeoutError("Zig build phase exceeded its deadline")
                time.sleep(POLL_SECONDS)
            if child.returncode or not peak:
                raise RuntimeError(f"Invalid build sample (exit {child.returncode}, peak {peak})")
            return {"peakWorkingSetBytes": peak, "samples": samples,
                    "peakJobCommitBytes": job.query(9, Limits()).peak_job}
        finally:
            if job:
                job.close()  # Also kills descendants on timeout or cancellation.
            elif child.poll() is None:
                child.kill()


def plans(pairs):
    for index in range(pairs):
        for slots in ((1, 2) if index % 2 == 0 else (2, 1)):
            yield index + 1, slots


def summarize(samples):
    summary = {}
    for cache in ("cold", "warm"):
        pairs = {}
        for run in samples:
            if run["cache"] == cache:
                pairs.setdefault(run["pair"], {})[run["slots"]] = run
        deltas = [group[2]["wallMs"] - group[1]["wallMs"] for group in pairs.values()]
        summary[cache] = {"twoMinusOneMs": deltas, "medianTwoMinusOneMs": statistics.median(deltas)}
        for slots, name in ((1, "serial"), (2, "twoSlots")):
            runs = [group[slots] for group in pairs.values()]
            summary[cache][name] = {
                "medianWallMs": statistics.median(r["wallMs"] for r in runs),
                "maxWorkingSetBytes": max(r["peakWorkingSetBytes"] for r in runs),
                "maxJobCommitBytes": max(r["peakJobCommitBytes"] for r in runs),
            }
    return summary


def compare(pairs, output):
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith("ZIG_")}
    env.update(HUTCH_RUNTIME="bun", HUTCH_NO_UPDATE_CHECK="1")
    # Keep launcher and Bun provisioning outside both measurement modes.
    subprocess.run(["hutch.exe", "-p", "process.versions.bun"], cwd=PACKAGE, env=env, check=True)
    samples = []
    report = {"schemaVersion": 1, "sha": env.get("GITHUB_SHA"), "msvc": env.get("VCTOOLSVERSION"),
              "cores": os.cpu_count(), "pollMs": POLL_SECONDS * 1000, "samples": samples, "status": "incomplete"}
    for pair, slots in plans(pairs):
        with tempfile.TemporaryDirectory(prefix="eb-zig-") as temp:
            root = Path(temp)
            # Match the release's shared global Zig cache across projects,
            # using a fresh directory for every cold/warm comparison.
            global_cache = root / "global"
            global_cache.mkdir()
            for cache in ("cold", "warm"):
                print(f"Pair {pair}, {slots} slots, {cache} Zig caches", flush=True)
                memory = observe(dict(env, ZIG_GLOBAL_CACHE_DIR=str(global_cache),
                                      ELECTROBUN_ZIG_SAMPLE_ROOT=temp, ELECTROBUN_ZIG_SAMPLE_SLOTS=str(slots)))
                receipt = root / "sample.json"
                data = json.loads(receipt.read_text(encoding="utf8"))
                if data["slots"] != slots or data["wallMs"] <= 0:
                    raise ValueError("Invalid timing receipt")
                if samples and any(data[k] != samples[0][k] for k in ("arch", "zigVersion", "runtime", "releaseArgs")):
                    raise ValueError("Target, compiler, runtime or release flags changed between phases")
                samples.append(dict(data, pair=pair, cache=cache, **memory))
                output.write_text(json.dumps(report, indent=2), encoding="utf8")
                print(f"{data['wallMs']:.1f} ms, sampled tree peak {memory['peakWorkingSetBytes'] / 2**20:.1f} MiB", flush=True)
                # Require each phase to produce all six files from scratch.
                # Preserve only the compiler caches for the warm phase.
                receipt.unlink()
                shutil.rmtree(root / "out")
    report["summary"] = summarize(samples)
    report["byteIdentical"] = all(s["files"] == samples[0]["files"] for s in samples)
    report["status"] = "complete"
    output.write_text(json.dumps(report, indent=2), encoding="utf8")
    print(json.dumps(report["summary"]), "all output hashes identical:", report["byteIdentical"])


if __name__ == "__main__":
    if sys.platform != "win32" or ct.sizeof(HANDLE) != 8:
        raise SystemExit("Requires 64-bit Windows Python")
    if sys.argv[1:] == ["--worker"]:
        if sys.stdin.buffer.readline() != b"start\n":
            raise SystemExit("Missing job assignment")
        raise SystemExit(subprocess.call(["hutch.exe", "build.ts", "--release", "--windows-zig-sample"],
                                        cwd=PACKAGE, stdin=subprocess.DEVNULL))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pairs", type=int, choices=(1, 2, 3, 4), default=2)
    parser.add_argument("--output", type=Path, required=True)
    options = parser.parse_args()
    compare(options.pairs, options.output)
