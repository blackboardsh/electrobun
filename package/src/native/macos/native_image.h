#pragma once

#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>
#include <map>
#include "main_thread.h"

namespace electrobun::macImage {

using Emit = uint32_t (*)(void *, const uint8_t *, uint32_t, uint32_t, uint32_t);
static constexpr size_t maxEncoded = 32 * 1024 * 1024;

static inline bool dimensions(size_t width, size_t height) {
  return width && height && width <= 8192 && height <= 8192 && width * height <= 16777216;
}

// Encode consumes borrowed storage synchronously. A tray image can be drawn
// later, so give its provider an immutable copy before returning to Core.
static inline CGImageRef image(const uint8_t *rgba, uint32_t width, uint32_t height, bool copy) {
  const size_t length = size_t(width) * height * 4;
  CFDataRef data = copy ? CFDataCreate(nullptr, rgba, length) :
      CFDataCreateWithBytesNoCopy(nullptr, rgba, length, kCFAllocatorNull);
  if (!data) return nullptr;
  auto provider = CGDataProviderCreateWithCFData(data);
  CFRelease(data);
  if (!provider) return nullptr;
  auto space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  const auto info = CGBitmapInfo(kCGBitmapByteOrder32Big | CGBitmapInfo(kCGImageAlphaLast));
  auto result = CGImageCreate(width, height, 8, 32, size_t(width)*4, space, info,
                              provider, nullptr, false, kCGRenderingIntentDefault);
  CGColorSpaceRelease(space);
  CGDataProviderRelease(provider);
  return result;
}

struct Sink {
  NSMutableData *bytes;
  bool overflow;
  static size_t append(void *context, const void *data, size_t length) {
    auto &sink = *static_cast<Sink *>(context);
    if (sink.overflow || length > maxEncoded - sink.bytes.length) {
      sink.overflow = true;
      return 0;
    }
    [sink.bytes appendBytes:data length:length];
    return length;
  }
};

static inline uint32_t encode(const uint8_t *rgba, uint32_t width, uint32_t height,
                              uint32_t format, uint32_t quality, void *context, Emit emit) {
  if (!rgba || !emit || !dimensions(width, height) ||
      !((format == 2 && !quality) || (format == 3 && quality && quality <= 100))) return 5;
  @autoreleasepool {
    Sink sink{[NSMutableData data], false};
    const CGDataConsumerCallbacks callbacks{Sink::append, nullptr};
    auto consumer = CGDataConsumerCreate(&sink, &callbacks);
    if (!consumer) return 4;
    auto destination = CGImageDestinationCreateWithDataConsumer(
        consumer, format == 2 ? CFSTR("public.png") : CFSTR("public.jpeg"), 1, nullptr);
    CGDataConsumerRelease(consumer);
    if (!destination) return 4;
    auto pixels = image(rgba, width, height, false);
    if (!pixels) { CFRelease(destination); return 4; }
    NSDictionary *options = format == 3 ?
        @{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(quality / 100.0)} : nil;
    CGImageDestinationAddImage(destination, pixels, (__bridge CFDictionaryRef)options);
    bool ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(pixels);
    if (!ok || sink.overflow || !sink.bytes.length) return 4;
    return emit(context, static_cast<const uint8_t *>(sink.bytes.bytes),
                uint32_t(sink.bytes.length), width, height);
  }
}

static inline uint32_t emitPixels(CGImageRef frame, void *context, Emit emit) {
  const size_t width = CGImageGetWidth(frame), height = CGImageGetHeight(frame);
  if (!dimensions(width, height)) return 4;
  const size_t length = width * height * 4;
  // A straight RGBA PNG can preserve low-alpha colors and RGB at alpha zero.
  // Drawing through a premultiplied bitmap would destroy that information.
  if (CGImageGetBitsPerComponent(frame) == 8 && CGImageGetBitsPerPixel(frame) == 32 &&
      CGImageGetBytesPerRow(frame) == width * 4 && CGImageGetAlphaInfo(frame) == kCGImageAlphaLast &&
      (CGImageGetBitmapInfo(frame) & kCGBitmapByteOrderMask) != kCGBitmapByteOrder32Little &&
      [(__bridge NSString *)CGColorSpaceGetName(CGImageGetColorSpace(frame)) isEqual:(__bridge NSString *)kCGColorSpaceSRGB]) {
    __attribute__((objc_precise_lifetime)) NSData *data =
        CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(frame)));
    if (data.length == length)
      return emit(context, static_cast<const uint8_t *>(data.bytes), uint32_t(length), width, height);
  }
  auto space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  const auto info = CGBitmapInfo(kCGBitmapByteOrder32Big | CGBitmapInfo(kCGImageAlphaPremultipliedLast));
  auto bitmap = CGBitmapContextCreate(nullptr, width, height, 8, width * 4, space, info);
  CGColorSpaceRelease(space);
  if (!bitmap) return 4;
  CGContextSetBlendMode(bitmap, kCGBlendModeCopy);
  CGContextDrawImage(bitmap, CGRectMake(0, 0, width, height), frame);
  auto *rgba = static_cast<uint8_t *>(CGBitmapContextGetData(bitmap));
  for (size_t i = 0; i < length; i += 4) {
    unsigned alpha = rgba[i + 3];
    if (alpha && alpha != 255)
      for (unsigned c = 0; c < 3; ++c)
        rgba[i + c] = uint8_t(MIN(255u, (rgba[i + c] * 255u + alpha / 2) / alpha));
  }
  uint32_t status = emit(context, rgba, uint32_t(length), width, height);
  CGContextRelease(bitmap);
  return status;
}

static inline uint32_t decode(const uint8_t *encoded, uint32_t length, uint32_t maxEdge,
                              void *context, Emit emit) {
  if (!encoded || !length || length > maxEncoded || maxEdge > 8192 || !emit) return 5;
  // Core validates the PNG chunk envelope or JPEG frame and terminator.
  // ImageIO can otherwise recover a truncated JPEG as a successful decode.
  bool png = length >= 8 && !memcmp(encoded, "\x89PNG\r\n\x1a\n", 8);
  if (!png && !(length >= 3 && !memcmp(encoded, "\xff\xd8\xff", 3))) return 4;
  @autoreleasepool {
    auto data = CFDataCreateWithBytesNoCopy(nullptr, encoded, length, kCFAllocatorNull);
    if (!data) return 4;
    auto source = CGImageSourceCreateWithData(data, nullptr);
    CFRelease(data);
    if (!source) return 4;
    auto type = CGImageSourceGetType(source);
    if (!type || !CFEqual(type, png ? CFSTR("public.png") : CFSTR("public.jpeg")) ||
        CGImageSourceGetStatus(source) != kCGImageStatusComplete) {
      CFRelease(source);
      return 4;
    }
    NSDictionary *meta = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr));
    const size_t w = [meta[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    const size_t h = [meta[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    const size_t orientation = [meta[(__bridge NSString *)kCGImagePropertyOrientation] unsignedIntegerValue];
    if (!dimensions(w, h) || orientation > 8) { CFRelease(source); return 4; }
    const size_t edge = MAX(w, h);
    const size_t target = maxEdge ? MIN(maxEdge, edge) : edge;
    CGImageRef frame;
    if (target < edge || orientation > 1) {
      NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(target),
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
      };
      frame = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    } else {
      frame = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
    }
    bool complete = CGImageSourceGetStatusAtIndex(source, 0) == kCGImageStatusComplete;
    CFRelease(source);
    if (!frame) return 4;
    uint32_t status = complete && MAX(CGImageGetWidth(frame), CGImageGetHeight(frame)) <= target
        ? emitPixels(frame, context, emit) : 4;
    CGImageRelease(frame);
    return status;
  }
}

// NSStatusItem pointers are borrowed from the UI-thread tray registry.
// Remember configured point sizes even for trays created without an icon.
static inline std::map<void *, NSSize> &traySizes() {
  static std::map<void *, NSSize> sizes;
  return sizes;
}

static inline uint32_t setTray(void *tray, const uint8_t *rgba, uint32_t width, uint32_t height,
                               uint32_t scale, uint32_t isTemplate) {
  if (!tray) return 6;
  if (!rgba || !dimensions(width, height) || !scale || scale > 16000 || isTemplate > 1) return 5;
  auto pixels = image(rgba, width, height, true);
  if (!pixels) return 4;
  __block uint32_t status = 6;
  runMacOSMainThread(^{
    @autoreleasepool {
      const auto it = traySizes().find(tray);
      if (it == traySizes().end()) return;
      NSButton *button = ((__bridge NSStatusItem *)tray).button;
      if (!button) return;
      NSSize size = it->second;
      if (size.width <= 0 || size.height <= 0) size = button.image.size;
      if (size.width <= 0 || size.height <= 0)
        size = NSMakeSize(width * 1000.0 / scale, height * 1000.0 / scale);
      NSImage *replacement = [[NSImage alloc] initWithCGImage:pixels size:size];
      if (!replacement) { status = 4; return; }
      [replacement setTemplate:isTemplate != 0];
      button.image = replacement;
      status = 0;
    }
  });
  CGImageRelease(pixels);
  return status;
}

} // namespace electrobun::macImage
