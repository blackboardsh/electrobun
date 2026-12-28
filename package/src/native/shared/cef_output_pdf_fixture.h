#pragma once

#include "webview_output.h"
#include <string_view>

// Append to the fixture's body without changing its screen layout. The
// screen can be taller than the viewport, so reset its height for print.
#define EB_CEF_TEST_PRINT_PAGES                                                          \
    "<style>@media screen{.pdf-sheet{display:none}}"                                    \
    "@media print{html,body{height:auto;min-height:0}body>:not(.pdf-sheet){display:none}" \
    ".pdf-sheet{font:18pt sans-serif}.pdf-sheet+.pdf-sheet{break-before:page}}"           \
    "</style>"                                                                           \
    "<section class=pdf-sheet><a href='views://fixture/first-sheet'>First sheet</a></section>" \
    "<section class=pdf-sheet><a href='views://fixture/second-sheet'>Second sheet</a></section>"

namespace cef_pdf_fixture {
// CefStreamReader::CreateForData takes mutable storage.
inline char blue[] =
    "<!doctype html><title>CEF PDF fixture</title>"
    "<style>@media screen{html{background:#1e2398}body{height:2000px}}</style>"
    EB_CEF_TEST_PRINT_PAGES;
inline constexpr EBPageSettings paper{432, 576, 36, 36, 36, 36};

// Check the pinned Chromium writer's dictionaries and both link annotations
// while the callback owns the bytes. This is specific to the fixture.
inline bool check(const uint8_t* bytes, uint32_t size,
                  std::string_view box = "/MediaBox [0 0 432 576]") {
    if (!bytes || !size || size > (1u << 20)) return false;
    const std::string_view pdf(reinterpret_cast<const char*>(bytes), size);
    const auto eof = pdf.rfind("%%EOF");
    if (pdf.substr(0, 5) != "%PDF-" || eof == pdf.npos || pdf.size() - eof > 8) return false;
    const auto first = pdf.find(box);
    if (first == pdf.npos) return false;
    const auto second = pdf.find(box, first + box.size());
    return second != pdf.npos && pdf.find(box, second + box.size()) == pdf.npos &&
           pdf.find("/Type /Pages") != pdf.npos && pdf.find("/Count 2") != pdf.npos &&
           pdf.find("views://fixture/first-sheet") != pdf.npos &&
           pdf.find("views://fixture/second-sheet") != pdf.npos;
}
} // namespace cef_pdf_fixture
