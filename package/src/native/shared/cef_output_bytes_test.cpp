#include "cef_output_bytes.h"
#include <cassert>
#include <string>

using namespace electrobun::cef_output_bytes;

// Check the two padding boundaries without allocating multi-megabyte replies.
// 32 MiB ends in a single '=', while 64 MiB ends in '=='.
static_assert(maxReply(Format::png) == 44'739'244 + 128);
static_assert(maxReply(Format::pdf) == 89'478'488 + 128);
static_assert(detail::maxSymbols(Format::png) == 44'739'244 - 1);
static_assert(detail::maxSymbols(Format::pdf) == 89'478'488 - 2);

int main() {
    // Synthetic 1x1 sRGB pixel. Core owns the CRC and chunk checks.
    const std::string pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAA"
                              "DElEQVR4nGOYoSwHAAIwANpr8b9QAAAAAElFTkSuQmCC";
    auto result = [](std::string reply, Format format = Format::png) {
        return decode(reinterpret_cast<uint8_t*>(reply.data()), reply.size(), format);
    };
    auto image = [&](std::string data) { return result("{\"data\":\"" + data + "\"}"); };
    assert(image(pixel) == 69);
    assert(result(" \t{ \"data\" : \""+pixel+"\" }\r\n") == 69);
    assert(image(pixel + "/w==") == 70 && image(pixel + "+/8=") == 71);
    assert(!image(pixel + "/x==") && !image(pixel + "+/9="));
    assert(!image("") && !image("====") && !image("AAAA"));
    assert(!image(pixel + "=") && !image(pixel + "\\n=="));
    assert(!image(pixel + " AA=") && !image(pixel + "A=AA"));
    assert(!image("a" + pixel.substr(1)));
    assert(!image(pixel.substr(0, 40))); // shorter than IHDR and its CRC
    assert(!image(pixel.substr(0, 18) + "A" + pixel.substr(19))); // damaged IHDR tag
    assert(!image(pixel.substr(0, 22) + "AAQAEAAAAB" + pixel.substr(32)));
    assert(!image(pixel.substr(0, 22) + "AAIAEAACAA" + pixel.substr(32)));
    assert(!result("{\"data\":\"" + pixel + "\",\"data\":\"" + pixel + "\"}"));
    assert(!result("{\"data\":\"" + pixel + "\"}{}"));
    assert(!result("{\"result\":{\"data\":\"" + pixel + "\"}}"));
    uint8_t tiny = 0;
    for (auto format : {Format::png, Format::pdf}) {
        assert(!decode(&tiny, maxReply(format) + 1, format));
        assert(!decode(&tiny, 0, format));
        assert(!decode(nullptr, 2, format));
    }
    assert(bounded(8192,8192) && bounded(16384,4096));
    assert(!bounded(16385,1) && !bounded(1,0) && !bounded(8192,8193));

    const std::string encoded = "JVBERi0xLjcKJQD/CiUlRU9G";
    const std::string body("%PDF-1.7\n%\0\xff\n%%EOF", 18);
    auto pdf = [&](const std::string& data) {
        return result("{\"data\":\"" + data + "\"}", Format::pdf);
    };
    assert(!image(encoded) && !pdf(pixel));
    assert(pdf(encoded) == body.size());
    assert(pdf(encoded + "Cg==") == body.size() + 1);
    assert(pdf(encoded + "DQo=") == body.size() + 2);
    assert(!pdf(encoded + "Ch==") && !pdf(encoded + "DQp=")); // nonzero pad bits
    assert(!pdf(encoded + "Cg=") && !pdf(encoded + "C==="));
    assert(!pdf(encoded + "Cg==AAAA") && !pdf(encoded + "Cg ="));
    assert(!pdf("JVBERi0=")); // missing trailer
    assert(!pdf("JVBERi0xLjcKJSVFTw==")); // truncated trailer
    assert(!pdf("ICVQREYtMS43CiUlRU9G")); // leading space
    assert(!pdf("JXBkZi0xLjcKJSVFT0Y=")); // lowercase header
    assert(!pdf("JVBERi0xLjcKJSVFT0Yh")); // trailing punctuation
    assert(!pdf("JVBERi0xLjcKJSVFT0YL")); // trailing vertical tab
    assert(!pdf("JVBERi0xLjcKJSVFT0YA")); // trailing NUL
    assert(!result("{\"data\":\"" + encoded + "\",\"stream\":\"x\"}", Format::pdf));
    assert(!result("{\"data\":\"" + encoded + "\"}null", Format::pdf));
    std::string reply = "\t{ \"data\" : \"" + encoded + "IAkNCg==\" }\r\n";
    const auto size = decode(reinterpret_cast<uint8_t*>(reply.data()), reply.size(), Format::pdf);
    assert(reply.substr(0, size) == body + " \t\r\n");
}
