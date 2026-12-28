// Link with ui_text.cpp and CoreText, CoreGraphics and CoreFoundation.
// Optionally pass the previous implementation's dylib for byte-for-byte
// parity on the same host. Fonts and fallback glyphs vary across systems.
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <initializer_list>
#include <limits>
#include <string>

extern "C" void uiMeasureText(const char *, const char *, double, double *,
                              double *, double *);
extern "C" uint8_t *uiRasterizeText(const char *, const char *, double, double,
                                    int32_t *, int32_t *);
extern "C" void uiFreeTextBitmap(uint8_t *);

struct Renderer {
  decltype(&uiMeasureText) measure;
  decltype(&uiRasterizeText) draw;
  decltype(&uiFreeTextBitmap) release;
};

static void checkLabel(const Renderer &reference, const char *text,
                       const char *font, double size, double scale) {
  double width = -1, height = -1, ascent = -1;
  uiMeasureText(text, font, size, &width, &height, &ascent);
  assert(width >= 0 && height >= 0 && ascent >= 0);
  int32_t w = 0, h = 0;
  auto *pixels = uiRasterizeText(text, font, size, scale, &w, &h);
  assert(pixels && w > 0 && h > 0);
  assert(w == (width ? std::ceil(width * scale) : 1));
  assert(h == (height ? std::ceil(height * scale) : 1));
  const size_t bytes = size_t(w) * h * 4;
  bool ink = false;
  for (size_t i = 3; i < bytes; i += 4)
    ink = ink || pixels[i] > 0;
  assert(ink == (text && *text));
  if (reference.draw) {
    double rw, rh, ra;
    reference.measure(text, font, size, &rw, &rh, &ra);
    assert(rw == width && rh == height && ra == ascent);
    int32_t oldWidth, oldHeight;
    auto *old = reference.draw(text, font, size, scale, &oldWidth, &oldHeight);
    assert(old && oldWidth == w && oldHeight == h);
    assert(std::memcmp(old, pixels, bytes) == 0);
    reference.release(old);
  }
  uiFreeTextBitmap(pixels);
}

static void rejected(const char *text, double size, double scale) {
  int32_t w = 1, h = 1;
  auto *pixels = uiRasterizeText(text, "", size, scale, &w, &h);
  assert(!pixels && !w && !h);
}

int main(int argc, char **argv) {
  assert(argc == 1 || argc == 2);
  Renderer reference{};
  void *library = nullptr;
  if (argc == 2) {
    library = dlopen(argv[1], RTLD_LOCAL | RTLD_NOW | RTLD_FIRST);
    assert(library);
    reference.measure = reinterpret_cast<decltype(&uiMeasureText)>(dlsym(library, "uiMeasureText"));
    reference.draw = reinterpret_cast<decltype(&uiRasterizeText)>(dlsym(library, "uiRasterizeText"));
    reference.release = reinterpret_cast<decltype(&uiFreeTextBitmap)>(dlsym(library, "uiFreeTextBitmap"));
    assert(reference.measure && reference.draw && reference.release);
  }
  checkLabel(reference, nullptr, nullptr, 18, 2);
  checkLabel(reference, "", "", 18, 1);
  checkLabel(reference, "Default", "", 0, 1);
  checkLabel(reference, "Reset", "", 18, 2);
  checkLabel(reference, "A\u0301 · 東京", "Helvetica", 13.5, 1.5);
  checkLabel(reference, "العربية", nullptr, 22, 1);
  checkLabel(reference, std::string(512, 'M').c_str(), "Menlo", 14, 2);
  if (library) dlclose(library);

  const double huge = std::numeric_limits<double>::max();
  for (double value : {-1., huge, std::numeric_limits<double>::quiet_NaN(),
                        std::numeric_limits<double>::infinity()}) {
    double w = 1, h = 1, a = 1;
    uiMeasureText("X", "", value, &w, &h, &a);
    assert(!w && !h && !a);
    rejected("X", value, 1);
    rejected("X", 18, value);
  }
  rejected("X", 18, 0);
  rejected("X", 18, 1e9); // Cannot narrow the dimensions to int32_t.
  rejected("Label", 18, 2048); // Representable dimensions, excess RGBA bytes.
  rejected("\xFF", 18, 1);
  uiMeasureText("X", "", 18, nullptr, nullptr, nullptr);
  auto *pixels = uiRasterizeText("X", "", 18, 1, nullptr, nullptr);
  assert(pixels);
  uiFreeTextBitmap(pixels);
  uiFreeTextBitmap(nullptr);
  std::puts("PASS CoreText metrics, RGBA and invalid dimensions");
}
