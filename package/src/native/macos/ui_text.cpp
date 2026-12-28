#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <cmath>
#include <cstdint>
#include <cstdlib>

// CoreText-backed text for the UI runtime: measure a single-line string and
// rasterize it (white glyphs on transparent, alpha = coverage) at a given
// scale so the GPU can tint it with the text color.

static CTFontRef uiCreateFont(const char *fontName, double size) {
  // CoreText accepts zero to request the default size.
  if (!std::isfinite(size) || size < 0 || size > INT32_MAX)
    return nullptr;
  if (fontName && fontName[0] != '\0') {
    CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault, fontName,
                                                 kCFStringEncodingUTF8);
    if (name) {
      CTFontRef font = CTFontCreateWithName(name, size, nullptr);
      CFRelease(name);
      if (font)
        return font;
    }
  }
  return CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, nullptr);
}

static CTLineRef uiCreateLine(const char *text, CTFontRef font) {
  CFStringRef string = CFStringCreateWithCString(
      kCFAllocatorDefault, text ? text : "", kCFStringEncodingUTF8);
  if (!string)
    return nullptr;
  CGColorRef white = CGColorCreateGenericRGB(1, 1, 1, 1);
  if (!white) {
    CFRelease(string);
    return nullptr;
  }
  const void *keys[] = {kCTFontAttributeName, kCTForegroundColorAttributeName};
  const void *values[] = {font, white};
  CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, values,
                                             2, &kCFTypeDictionaryKeyCallBacks,
                                             &kCFTypeDictionaryValueCallBacks);
  CGColorRelease(white);
  CFAttributedStringRef attributed = attrs
      ? CFAttributedStringCreate(kCFAllocatorDefault, string, attrs)
      : nullptr;
  if (attrs)
    CFRelease(attrs);
  CFRelease(string);
  if (!attributed)
    return nullptr;
  CTLineRef line = CTLineCreateWithAttributedString(attributed);
  CFRelease(attributed);
  return line;
}

extern "C" void uiMeasureText(const char *text, const char *fontName,
                              double size, double *outWidth, double *outHeight,
                              double *outAscent) {
  CTFontRef font = uiCreateFont(fontName, size);
  CTLineRef line = font ? uiCreateLine(text, font) : nullptr;
  CGFloat ascent = 0, descent = 0, leading = 0;
  double width = 0;
  if (line) {
    width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    CFRelease(line);
  } else if (font) {
    ascent = CTFontGetAscent(font);
    descent = CTFontGetDescent(font);
  }
  if (outWidth)
    *outWidth = width;
  if (outHeight)
    *outHeight = (double)(ascent + descent);
  if (outAscent)
    *outAscent = (double)ascent;
  if (font)
    CFRelease(font);
}

static uint8_t *uiDrawLine(CTLineRef line, double scale, int32_t *outWidth,
                           int32_t *outHeight) {
  CGFloat ascent = 0, descent = 0;
  const double width = CTLineGetTypographicBounds(line, &ascent, &descent, nullptr);
  const double pxWidth = std::ceil(width * scale);
  const double pxHeight = std::ceil((ascent + descent) * scale);
  // Check before narrowing to the signed dimensions exposed through FFI.
  if (!(pxWidth >= 0 && pxWidth <= INT32_MAX &&
        pxHeight >= 0 && pxHeight <= INT32_MAX))
    return nullptr;
  const int32_t w = pxWidth > 0 ? static_cast<int32_t>(pxWidth) : 1;
  const int32_t h = pxHeight > 0 ? static_cast<int32_t>(pxHeight) : 1;
  // Match UI-core's RGBA byte budget without clipping long, narrow labels.
  if (uint64_t(w) * h > 16384u * 16384u)
    return nullptr;
  const size_t stride = static_cast<size_t>(w) * 4;
  auto *pixels = static_cast<uint8_t *>(std::calloc(h, stride));
  if (!pixels)
    return nullptr;
  CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = colorSpace
      ? CGBitmapContextCreate(pixels, w, h, 8, stride, colorSpace,
                              static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedLast))
      : nullptr;
  if (colorSpace)
    CGColorSpaceRelease(colorSpace);
  if (!ctx) {
    std::free(pixels);
    return nullptr;
  }
  CGContextScaleCTM(ctx, scale, scale);
  CGContextSetTextPosition(ctx, 0, descent);
  CTLineDraw(line, ctx);
  CGContextRelease(ctx);
  if (outWidth)
    *outWidth = w;
  if (outHeight)
    *outHeight = h;
  return pixels;
}

// Rasterize at `scale` device pixels per point. Returns a malloc'd RGBA
// buffer (premultiplied white-on-transparent); caller frees with
// uiFreeTextBitmap.
extern "C" uint8_t *uiRasterizeText(const char *text, const char *fontName,
                                    double size, double scale,
                                    int32_t *outWidth, int32_t *outHeight) {
  if (outWidth)
    *outWidth = 0;
  if (outHeight)
    *outHeight = 0;
  if (!std::isfinite(scale) || scale <= 0)
    return nullptr;
  CTFontRef font = uiCreateFont(fontName, size);
  if (!font)
    return nullptr;
  CTLineRef line = uiCreateLine(text, font);
  CFRelease(font);
  if (!line)
    return nullptr;
  uint8_t *pixels = uiDrawLine(line, scale, outWidth, outHeight);
  CFRelease(line);
  return pixels;
}

extern "C" void uiFreeTextBitmap(uint8_t *pixels) { std::free(pixels); }
