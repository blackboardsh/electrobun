#include "cef_viewport_png.h"
#include <cassert>
#include <string>

using namespace electrobun::cef_png;

int main() {
    // Synthetic 1x1 sRGB pixel. Core owns the CRC and chunk checks.
    const std::string pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAA"
                              "DElEQVR4nGOYoSwHAAIwANpr8b9QAAAAAElFTkSuQmCC";
    auto result = [](std::string reply) {
        return decode(reinterpret_cast<uint8_t*>(reply.data()), reply.size());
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
    assert(!image(pixel.substr(0, 22) + "AAQAEAAAAB" + pixel.substr(32)));
    assert(!image(pixel.substr(0, 22) + "AAIAEAACAA" + pixel.substr(32)));
    assert(!result("{\"data\":\"" + pixel + "\",\"data\":\"" + pixel + "\"}"));
    assert(!result("{\"data\":\"" + pixel + "\"}{}"));
    assert(!result("{\"result\":{\"data\":\"" + pixel + "\"}}"));
    uint8_t tiny = 0;
    assert(!decode(&tiny, maxReply + 1));
    assert(!decode(nullptr, 2));
    assert(bounded(8192,8192) && bounded(16384,4096));
    assert(!bounded(16385,1) && !bounded(1,0) && !bounded(8192,8193));
}
