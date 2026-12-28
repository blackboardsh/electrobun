"""Compare Windows archive-open costs on the same cached synthetic bundles.

Run with Python 3 and a C++20 compiler (MSVC developer shell on Windows).
The historical reader comes from git, so fetch the baseline in shallow jobs
or supply --old-wrapper. --bytes-only needs neither git nor a compiler.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[4]
SHARED = ROOT / "package/src/native/shared"
WRAPPER = "package/src/native/win/nativeWrapper.cpp"
DRIVER = r'''
#include "windows_asar.h"
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <sstream>
#include <variant>
#include <vector>
#include "baseline.h"

void runWindowsAsarTests(const std::filesystem::path&);
using Clock = std::chrono::steady_clock;
int main(int argc, char** argv) {
    runWindowsAsarTests(std::filesystem::current_path());
    for (int i = 1; i < argc; ++i) {
        const std::filesystem::path path = argv[i];
        std::vector<double> oldTimes, newTimes;
        auto oldOpen = [&] {
            const auto start = Clock::now();
            std::unique_ptr<AsarArchive> archive(AsarArchive::open(path));
            const auto stop = Clock::now();
            assert(archive && archive->readFile("views/last").at(0) == 'Z');
            oldTimes.push_back(std::chrono::duration<double, std::milli>(stop - start).count());
        };
        auto newOpen = [&] {
            const auto start = Clock::now();
            auto archive = electrobun::WindowsAsarArchive::open(path);
            const auto stop = Clock::now();
            char byte = 0;
            assert(archive && archive->readFile("views/last",
                [&](size_t n) { return n == 1 ? &byte : nullptr; }) && byte == 'Z');
            newTimes.push_back(std::chrono::duration<double, std::milli>(stop - start).count());
        };
        oldOpen(); newOpen();
        oldTimes.clear(); newTimes.clear();
        for (int trial = 0; trial < 7; ++trial) {
            if (trial % 2) { oldOpen(); newOpen(); }
            else { newOpen(); oldOpen(); }
        }
        std::sort(oldTimes.begin(), oldTimes.end());
        std::sort(newTimes.begin(), newTimes.end());
        std::printf("%s median open ms (7 trials): old=%.3f new=%.3f\n",
                    argv[i], oldTimes[3], newTimes[3]);
    }
}
'''


def fixture(directory, count):
    files = {f"{i}.js": {"size": 1, "offset": str(i)} for i in range(count - 1)}
    files["last"] = {"size": 1, "offset": str(count - 1)}
    header = json.dumps({"files": {"views": {"files": files}}}, separators=(",", ":")).encode()
    # Each former stoul(json.substr(pos)) materialized the entire tail,
    # including the closing JSON. This is copy volume, not peak RSS.
    fields = list(re.finditer(rb'"size":(\d+),"offset":"(\d+)"', header))
    assert len(fields) == count
    copied = sum(len(header) - m.start(i) for m in fields for i in (1, 2))
    print(f"{count} entries: header={len(header)} numeric suffix bytes old={copied} new=0", flush=True)
    bundle = directory / f"{count}.asar"
    bundle.write_bytes(len(header).to_bytes(8, "little") + header + bytes(-len(header) % 4)
                       + b"." * (count - 1) + b"Z")
    return bundle.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", default="f541ebd5")
    parser.add_argument("--old-wrapper", type=Path)
    parser.add_argument("--bytes-only", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="eb-asar-") as tmp:
        directory = Path(tmp)
        fixtures = [fixture(directory, n) for n in (100, 1000, 5000, 10000)]
        if args.bytes_only:
            return
        source = (args.old_wrapper.read_text(encoding="utf-8") if args.old_wrapper else
                  subprocess.check_output(["git", "show", f"{args.baseline}:{WRAPPER}"], cwd=ROOT).decode())
        # Benchmark the historical implementation itself, adapting only the
        # Windows extended path conversion for these short relative paths.
        old = source[source.index("struct AsarFileEntry"):source.index("// Global ASAR archive handle")]
        old = old.replace("electrobun::windowsExtendedLengthPath(path)", "path")
        (directory / "baseline.h").write_text(old, encoding="utf-8")
        (directory / "bench.cpp").write_text(DRIVER, encoding="utf-8")
        tests = str(SHARED / "windows_asar_test.cpp")
        if os.name == "nt":
            cmd = ["cl.exe", "/nologo", "/std:c++20", "/EHsc", "/O2", "/utf-8", "/DNOMINMAX",
                   "/UNDEBUG", f"/I{SHARED}", "bench.cpp", tests, "ole32.lib", "/Fe:bench.exe"]
        else:
            cmd = [os.getenv("CXX", "c++"), "-std=c++20", "-O2", "-pthread", "-I", str(SHARED),
                   "bench.cpp", tests, "-o", "bench.exe"]
        subprocess.run(cmd, cwd=directory, check=True)
        subprocess.run([str(directory / "bench.exe"), *fixtures], cwd=directory, check=True)


if __name__ == "__main__":
    main()
