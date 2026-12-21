#include "ui_ime.h"
#include <cassert>

int main() {
    using namespace electrobun::ime;
    const std::u16string text = u"x🐇雪";
    assert(cursor(text, 0) == 0 && cursor(text, 1) == 1 && cursor(text, 2) == 1);
    assert(cursor(text, 3) == 3 && cursor(text, 99) == 4);

    ResultEcho echo;
    const auto old = echo.begin({0xd83d, 0xdc07, 0x96ea});
    assert(echo.consume(0xd83d) && echo.consume(0xdc07) && echo.consume(0x96ea));
    assert(!echo.consume(0x96ea));
    echo.begin(L"aa");
    echo.expire(old);
    assert(echo.consume('a') && !echo.consume('b') && !echo.consume('a'));
    echo.expire(echo.begin(L"abc"));
    assert(!echo.consume('a'));
    echo.begin(L"abc");
    echo.reset();
    assert(!echo.consume('a'));

    assert(lookupCommit(false, true, false, "語"));
    assert(lookupCommit(false, false, true, "語"));
    assert(lookupCommit(true, false, false, "語"));
    assert(!lookupCommit(true, false, false, "\r"));
    assert(!lookupCommit(true, false, false, ""));
    assert(!lookupCommit(false, false, false, "x"));
}
