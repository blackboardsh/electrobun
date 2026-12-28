// Run from a scratch directory. The benchmark creates and removes its own
// subdirectory there, so the selected filesystem is part of the measurement.
// Linux: c++ -std=c++17 -O3 asset_read_bench.cpp -o bench && ./bench
// Windows: cl /EHsc /std:c++17 /O2 asset_read_bench.cpp /Fe:bench.exe && bench.exe
#include "asset_read.h"
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <stdexcept>
#include <vector>

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

struct Scratch {
    fs::path dir = "electrobun-asset-" + std::to_string(Clock::now().time_since_epoch().count());
    fs::path file = dir / "asset.bin";
    Scratch() {
        if (!fs::create_directory(dir)) throw std::runtime_error("scratch directory collision");
    }
    ~Scratch() {
        std::error_code ec;
        fs::remove(file, ec);
        fs::remove(dir, ec);
    }
};

static std::string load(const fs::path& path, bool bulk) {
    std::ifstream input(path, std::ios::binary);
    if (!input) throw std::runtime_error("asset open failed");
    std::string data;
    if (bulk) data = electrobun::readAssetBytes(*input.rdbuf());
    else data.assign(std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>());
    if (input.bad()) throw std::runtime_error("asset read failed");
    return data;
}

static void compare(const fs::path& file, std::size_t size) {
    std::string expected(size, '\0');
    for (std::size_t i = 0; i < size; ++i)
        expected[i] = static_cast<char>(i * 29 + (i >> 8));
    std::ofstream writer(file, std::ios::binary | std::ios::trunc);
    writer.write(expected.data(), static_cast<std::streamsize>(expected.size()));
    writer.close();
    if (!writer) throw std::runtime_error("asset setup failed");

    const std::size_t batch = (std::min)(std::size_t{64}, (4 * 1024 * 1024) / size);
    std::vector<double> samples[2];
    for (int round = 0; round < 32; ++round) {
        for (int turn = 0; turn < 2; ++turn) {
            const int which = (turn + round) % 2;
            Clock::duration elapsed{};
            for (std::size_t i = 0; i < batch; ++i) {
                const auto start = Clock::now();
                auto data = load(file, which != 0);
                elapsed += Clock::now() - start;
                if (data != expected) throw std::runtime_error("returned bytes differ");
            }
            if (round >= 2)
                samples[which].push_back(std::chrono::duration<double, std::micro>(elapsed).count() / batch);
        }
    }
    for (auto& times : samples) std::sort(times.begin(), times.end());
    auto median = [](const auto& t) { return (t[14] + t[15]) / 2; };
    std::printf("{\"bytes\":%zu,\"samples\":30,\"batch\":%zu,"
                "\"iterator_median_us\":%.3f,\"iterator_p95_us\":%.3f,"
                "\"bulk_median_us\":%.3f,\"bulk_p95_us\":%.3f}\n",
                size, batch, median(samples[0]), samples[0][28],
                median(samples[1]), samples[1][28]);
}

int main() {
    Scratch scratch;
    for (std::size_t size : {4096, 65536, 1048576, 4194304}) compare(scratch.file, size);
}
