// Run independently of the native window system.
#include "software.h"
#include <assert.h>

int main() {
#ifdef _WIN32
    auto setMode = [](const char *value) { return _putenv_s("HOP_FORCE_CPU", value); };
#else
    auto setMode = [](const char *value) { return setenv("HOP_FORCE_CPU", value, 1); };
#endif
    assert(!setMode("0"));
    assert(!forceSoftware());
    assert(!setMode("1"));
    assert(forceSoftware());
    SoftwareScene scene = {};
    // Full-screen triangle behind a smaller one, in both submission orders.
    float back[] = {-1,-1,.9,1, 0,0,1,  3,-1,.9,1, 0,0,1,  -1,3,.9,1, 0,0,1};
    float front[] = {-1,-1,.5,1, 1,0,0,  1,-1,.5,1, 1,0,0,  0,1,.5,1, 1,0,0};
    float stream[42];
    for (int i = 0; i < 2; ++i) {
        memcpy(stream, i ? front : back, sizeof(front));
        memcpy(stream + 21, i ? back : front, sizeof(front));
        assert(scene.render(5, 5, stream, 6));
        assert(scene.rgba[12] == 0xff0000ffu);
        assert(scene.rgba[0] == 0xffff0000u);
    }
    // Vary w with the same projected positions. At the center the top
    // vertex contributes 1/3 of the perspective-correct color.
    front[15] = 2;
    front[17] = 2;
    front[18] = 0;
    front[19] = 1;
    assert(scene.render(1, 1, front, 3));
    assert(scene.rgba[0] == 0xff0055aau);
    front[17] = 0;
    assert(scene.render(9, 7, front, 3));
    for (int i = 0; i < 63; ++i)
        assert(!scene.rgba[i]);
    assert(scene.render(8, 8, nullptr, 0));
    assert(!scene.render(0, 8, nullptr, 0));
    assert(!scene.render(16384, 16384, nullptr, 0));
    scene.close();
}
