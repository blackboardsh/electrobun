#include "native_image.h"
#include <atomic>
#include <cassert>
#include <cstdio>

using namespace electrobun::macImage;

struct Result {
  NSData *data = nil;
  uint32_t width = 0, height = 0;
  static uint32_t collect(void *ctx, const uint8_t *p, uint32_t n, uint32_t w, uint32_t h) {
    auto &result = *static_cast<Result *>(ctx);
    assert(p && n && !result.data && !NSThread.isMainThread);
    result = {[NSData dataWithBytes:p length:n], w, h};
    return 8; // also test propagation of the consumer's status
  }
};

static Result roundtrip(NSData *input, uint32_t edge = 0) {
  Result output;
  assert(decode(static_cast<const uint8_t *>(input.bytes), input.length, edge,
                &output, Result::collect) == 8);
  assert(output.data.length == output.width * output.height * 4);
  return output;
}

static NSData *fixture(uint32_t width, uint32_t height, bool jpeg, int orientation) {
  NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
  auto *data = static_cast<uint8_t *>(pixels.mutableBytes);
  for (size_t i = 0; i < width * height; ++i) {
    data[i*4 + ((i%width < width/2) ? 0 : 2)] = 255;
    data[i*4 + 3] = 255;
  }
  CGImageRef frame = image(data, width, height, false);
  NSMutableData *result = [NSMutableData data];
  auto writer = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)result,
      jpeg ? CFSTR("public.jpeg") : CFSTR("public.png"), 1, nullptr);
  NSDictionary *meta = @{(__bridge NSString *)kCGImagePropertyOrientation: @(orientation)};
  CGImageDestinationAddImage(writer, frame, (__bridge CFDictionaryRef)meta);
  assert(CGImageDestinationFinalize(writer));
  CFRelease(writer);
  CGImageRelease(frame);
  return result;
}

static void codecs() {
  const uint8_t pixels[] = {1,2,3,4, 127,12,27,0, 255,0,37,128, 110,9,52,255};
  Result png;
  assert(encode(pixels, 2, 2, 2, 0, &png, Result::collect) == 8);
  assert(png.width == 2 && png.height == 2);
  auto full = roundtrip(png.data, 32);
  assert(full.width == 2 && full.height == 2 && !memcmp(full.data.bytes, pixels, sizeof(pixels)));
  assert(roundtrip(png.data, 1).data.length == 4);

  uint8_t opaque[64*32*4];
  for (size_t i = 0; i < sizeof(opaque); i += 4) {
    opaque[i] = i < sizeof(opaque)/2 ? 255 : 0;
    opaque[i+1] = 0;
    opaque[i+2] = 255 - opaque[i];
    opaque[i+3] = 255;
  }
  Result jpeg;
  assert(encode(opaque, 64, 32, 3, 92, &jpeg, Result::collect) == 8);
  auto thumb = roundtrip(jpeg.data, 16);
  assert(thumb.width == 16 && thumb.height == 8);
  const auto *p = static_cast<const uint8_t *>(thumb.data.bytes);
  assert(p[0] > 220 && p[2] < 30 && p[3] == 255);
  assert(p[thumb.data.length-2] > 220);
  auto rotated = roundtrip(fixture(64, 32, true, 6), 32);
  assert(rotated.width == 16 && rotated.height == 32);
  p = static_cast<const uint8_t *>(rotated.data.bytes);
  assert(p[0] > 220 && p[2] < 30 && p[rotated.data.length-2] > 220);

  Result bad;
  assert(encode(pixels, 2, 2, 3, 101, &bad, Result::collect) == 5);
  assert(encode(pixels, 2, 2, 2, 1, &bad, Result::collect) == 5);
  assert(encode(pixels, 8192, 8192, 2, 0, &bad, Result::collect) == 5);
  assert(decode(pixels, sizeof(pixels), 0, &bad, Result::collect) == 4);
  assert(decode(pixels, maxEncoded+1, 0, &bad, Result::collect) == 5);
  NSData *wide = fixture(8193, 1, false, 1);
  assert(decode(static_cast<const uint8_t *>(wide.bytes), wide.length, 1, &bad, Result::collect) == 4);
  assert(decode(static_cast<const uint8_t *>(jpeg.data.bytes), 12, 0, &bad, Result::collect) == 4);
  Sink sink{[NSMutableData data], false};
  assert(!Sink::append(&sink, pixels, maxEncoded+1) && sink.overflow && !sink.bytes.length);
  assert(!bad.data);
}

@interface MockStatus : NSObject
@property(nonatomic, strong) NSButton *button;
@end
@implementation MockStatus
@end

int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    MockStatus *status = [MockStatus new];
    status.button = [NSButton new];
    void *tray = (__bridge void *)status;
    traySizes()[tray] = NSMakeSize(17, 18);
    std::atomic<bool> done{false};
    auto *finished = &done;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      @autoreleasepool {
        codecs();
        uint8_t pixel[] = {21, 22, 23, 255};
        assert(setTray(tray, pixel, 1, 1, 1000, 1) == 0);
        memset(pixel, 0, sizeof(pixel));
      }
      finished->store(true);
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!done.load() && deadline.timeIntervalSinceNow > 0)
      [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(done.load());
    NSImage *icon = status.button.image;
    assert(icon.isTemplate && NSEqualSizes(icon.size, NSMakeSize(17, 18)));
    auto copy = [icon CGImageForProposedRect:nullptr context:nil hints:nil];
    NSData *backing = CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(copy)));
    const uint8_t expected[] = {21, 22, 23, 255};
    assert(backing.length == 4 && !memcmp(backing.bytes, expected, 4));
    assert(setTray(tray, expected, 1, 1, 0, 0) == 5 && status.button.image == icon);
    traySizes().erase(tray);
    assert(setTray(tray, expected, 1, 1, 1000, 0) == 6 && status.button.image == icon);
    status.button.image = nil;
    traySizes()[tray] = NSZeroSize;
    assert(setTray(tray, expected, 1, 1, 2000, 0) == 0);
    assert(!status.button.image.isTemplate && status.button.image.size.width == 0.5);
    traySizes().erase(tray);
    puts("macOS native image codecs and synthetic tray passed");
  }
}
