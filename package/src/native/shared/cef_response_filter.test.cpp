#include <algorithm>
#include <cstdlib>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

// Only CEF's interface/refcounting is stubbed: the production filter itself is
// included below. The driver follows the pinned CEF response_filter_wrapper.cc
// input loop and Drain(true), including empty probes after a full output buffer.
class CefResponseFilter {
public:
    enum FilterStatus { RESPONSE_FILTER_NEED_MORE_DATA, RESPONSE_FILTER_DONE, RESPONSE_FILTER_ERROR };
    virtual bool InitFilter() = 0;
    virtual FilterStatus Filter(void*, size_t, size_t&, void*, size_t, size_t&) = 0;
    virtual ~CefResponseFilter() = default;
};
#define IMPLEMENT_REFCOUNTING(Type)
#include "cef_response_filter.h"

using Filter = electrobun::ElectrobunResponseFilter;
using Status = CefResponseFilter::FilterStatus;
static size_t runs = 0;
static const std::string scripts = "<script>\nPRELOAD()\n</script>\n<script>\nCUSTOM()\n</script>\n";

static std::string run(const std::vector<std::string>& chunks, size_t capacity,
                       const std::string& preload = "PRELOAD()", const std::string& custom = "CUSTOM()") {
    Filter filter(preload, custom);
    if (!filter.InitFilter()) throw std::runtime_error("InitFilter failed");
    std::vector<char> output(capacity);
    std::string result;
    Status status = CefResponseFilter::RESPONSE_FILTER_DONE;
    bool called = false;
    const auto feed = [&](const char* input, size_t length) {
        called = true;
        size_t consumed = 0, written = 0;
        status = filter.Filter(const_cast<char*>(input), length, consumed, output.data(), capacity, written);
        if (status == CefResponseFilter::RESPONSE_FILTER_ERROR) throw std::runtime_error("filter error");
        if (consumed > length || written > capacity || (length && !consumed && !written))
            throw std::runtime_error("invalid filter progress");
        result.append(output.data(), written);
        return std::pair<size_t, size_t>(consumed, written);
    };
    const auto drainFull = [&](size_t written) {
        while (written == capacity && status == CefResponseFilter::RESPONSE_FILTER_NEED_MORE_DATA)
            written = feed(nullptr, 0).second;
    };
    for (const auto& chunk : chunks) {
        size_t offset = 0;
        while (offset < chunk.size()) {
            const auto [consumed, written] = feed(chunk.data() + offset, chunk.size() - offset);
            offset += consumed;
            if (offset == chunk.size()) drainFull(written);
        }
    }
    if (status == CefResponseFilter::RESPONSE_FILTER_NEED_MORE_DATA || !called) {
        drainFull(feed(nullptr, 0).second);
        if (status != CefResponseFilter::RESPONSE_FILTER_DONE) throw std::runtime_error("EOF did not finish");
    }
    ++runs;
    return result;
}
static void exact(const std::string& name, const std::vector<std::string>& chunks, size_t outputSize,
                  const std::string& expected, const std::string& preload = "PRELOAD()",
                  const std::string& custom = "CUSTOM()") {
    const auto actual = run(chunks, outputSize, preload, custom);
    if (actual != expected) {
        size_t at = 0;
        while (at < actual.size() && at < expected.size() && actual[at] == expected[at]) ++at;
        throw std::runtime_error(name + " output=" + std::to_string(outputSize) + " mismatch at " + std::to_string(at));
    }
}
static void fragmented(const std::string& name, const std::string& html, size_t insertion) {
    auto expected = html;
    expected.insert(insertion, scripts);
    for (size_t output : {size_t(1), size_t(7), size_t(65536)}) {
        for (size_t split = 0; split <= html.size(); ++split)
            exact(name, {html.substr(0, split), html.substr(split)}, output, expected);
        for (size_t width : {size_t(1), size_t(2), size_t(3), size_t(11), size_t(65536)}) {
            std::vector<std::string> chunks;
            for (size_t i = 0; i < html.size(); i += width) chunks.push_back(html.substr(i, width));
            exact(name, chunks, output, expected);
        }
    }
}
int main() {
    try {
        const std::vector<std::pair<std::string, std::string>> cases = {
            {"short headless", "<!doctype html><html>|<body><electrobun-wgpu></electrobun-wgpu><script>PAGE()</script></body></html>"},
            {"head", "<!DOCTYPE html><html><head>|<script>PAGE()</script></head><body></body></html>"},
            {"quoted mixed head", "<!DoCtYpE html><HtMl data-x='>'><HeAd data-x=\"a>b\" data-y='>'>|<script>PAGE()</script></HeAd></HtMl>"},
            {"comment fake head", "<!-- fake <head> > --><!DOCTYPE html><!-- <head> -->\n<html><!-- hi --><head>|</head>"},
            {"quoted doctype", "<!DOCTYPE html SYSTEM 'a>b'><html>|<body></body></html>"},
            {"UTF8 BOM", "\xef\xbb\xbf<!DOCTYPE html><html>|<body></body></html>"},
            {"bare text", " \n|hello"},
            {"doctype EOF", "<!doctype html>|"},
            {"comment EOF", "<!-- closed <head> -->|"},
            {"html EOF", "<!doctype html><html data-a='>'>|"},
            {"whitespace EOF", " \n\t|"},
            {"empty", "|"},
            {"head prefix content", "<!doctype html><html>|<header>content</header>"},
        };
        for (const auto& [name, marked] : cases) {
            auto html = marked;
            auto insertion = html.find('|');
            html.erase(insertion, 1);
            fragmented(name, html, insertion);
        }
        // The regression was a 565-byte headless embedded-WGPU test document.
        std::string headless = "<!doctype html><html><body><electrobun-wgpu></electrobun-wgpu>";
        headless += std::string(565 - headless.size() - 14, ' ');
        headless += "</body></html>";
        fragmented("565-byte embedded WGPU", headless, std::string("<!doctype html><html>").size());

        // Long prologs and attributes stream without retaining/re-scanning the
        // whole prefix. Output smaller than input forces CEF backpressure.
        const std::string longComment = "<!--" + std::string(1024 * 1024, '-') + "--><!DOCTYPE html><html><head data-x='" + std::string(1024 * 1024, 'a') + "'>";
        std::vector<std::string> byteChunks;
        for (char c : longComment) byteChunks.emplace_back(1, c);
        exact("large bytewise prolog", byteChunks, 1, longComment + scripts);
        const std::string largeScript(131072, 'x');
        const std::string largeBody = "<!doctype html><html><body>" + std::string(200000, 'b') + "</body></html>";
        auto largeExpected = largeBody;
        largeExpected.insert(21, "<script>\n" + largeScript + "\n</script>\n");
        for (size_t output : {size_t(1), size_t(7), size_t(65536)})
            exact("large scripts and partial input", {largeBody}, output, largeExpected, largeScript, "");
        fragmented("full drain then another chunk", std::string(7, ' ') + "<body>ok</body>", 7);
        exact("no scripts", {"<!DOC", "TYPE html><html><body>x</body>"}, 1,
              "<!DOCTYPE html><html><body>x</body>", "", "");
        exact("custom only", {"<body>x</body>"}, 7,
              "<script>\nCUSTOM()\n</script>\n<body>x</body>", "", "CUSTOM()");
        for (const std::string bom : {std::string("\xff\xfe", 2), std::string("\xfe\xff", 2),
                                     std::string("\0\0\xfe\xff", 4), std::string("\xff\xfe\0\0", 4)}) {
            const auto encoded = bom + std::string("<\0h\0t\0m\0l\0>\0", 12);
            std::vector<std::string> chunks;
            for (char c : encoded) chunks.emplace_back(1, c);
            exact("non UTF8 BOM passthrough", chunks, 1, encoded);
        }
        for (const std::string malformed : {"<!-- unfinished", "<!DOCTYPE html SYSTEM 'unfinished", "<head x='unfinished", "<hea"}) {
            bool failed = false;
            try { run({malformed}, 1); } catch (const std::runtime_error& error) { failed = std::string(error.what()) == "filter error"; }
            if (!failed) throw std::runtime_error("malformed prolog must report filter error");
        }
        std::cout << "PASS: " << runs << " CEF streaming preload cases\n";
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n'; return 1;
    }
}
