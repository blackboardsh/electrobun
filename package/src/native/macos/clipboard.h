#pragma once

#import <AppKit/AppKit.h>
#include <cstring>

namespace electrobun::macClipboard {

using Emit = uint32_t (*)(void *, const uint8_t *, uint32_t);
constexpr size_t maxText = 4 * 1024 * 1024, maxPNG = 32 * 1024 * 1024;
constexpr size_t maxPath = 128 * 1024, maxPaths = 1024 * 1024, maxFiles = 64;

static inline NSString *boundedString(const char *value, size_t limit) {
  if (!value) return nil;
  const size_t length = strnlen(value, limit + 1);
  if (length > limit) return nil;
  return [[NSString alloc] initWithBytes:value length:length encoding:NSUTF8StringEncoding];
}

static inline uint32_t write(NSPasteboard *board, const char *text, const char *html,
                             const uint8_t *png, uint32_t pngLength,
                             const char *const *files, uint32_t fileCount) {
  if ((!text && !png && !files) || (html && !text) ||
      (!!png != !!pngLength) || pngLength > maxPNG ||
      (!!files != !!fileCount) || fileCount > maxFiles) return 5;
  if (!board) return 1;

  // Representations belong on the first item. Each additional file needs
  // its own item so Finder can consume the complete file selection.
  NSPasteboardItem *first = [NSPasteboardItem new];
  if (text) {
    NSString *value = boundedString(text, maxText);
    if (!value) return 5;
    if (![first setString:value forType:NSPasteboardTypeString]) return 4;
  }
  if (html) {
    NSString *value = boundedString(html, maxText);
    if (!value) return 5;
    if (![first setString:value forType:NSPasteboardTypeHTML]) return 4;
  }
  // Core checks the PNG structure and dimensions. Copy the encoded bytes
  // into native storage without decoding pixels or retaining SDK pointers.
  if (png && ![first setData:[NSData dataWithBytes:png length:pngLength]
                     forType:NSPasteboardTypePNG]) return 4;
  NSMutableArray *items = [NSMutableArray arrayWithObject:first];
  size_t total = 0;
  for (uint32_t i = 0; i < fileCount; ++i) {
    NSString *path = boundedString(files[i], maxPath);
    if (![path hasPrefix:@"/"]) return 5;
    total += [path lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (total > maxPaths) return 5;
    NSURLComponents *url = [NSURLComponents new];
    url.scheme = @"file";
    url.host = @"";
    url.path = path;
    NSPasteboardItem *item = i ? [NSPasteboardItem new] : first;
    NSString *value = url.string;
    if (!value || ![item setString:value forType:NSPasteboardTypeFileURL]) return 4;
    if (i) [items addObject:item];
  }

  // Stage every representation before claiming the pasteboard.
  [board clearContents];
  return [board writeObjects:items] ? 0 : 4;
}

static inline NSData *localPath(NSData *data) {
  // A UTF-8 byte may occupy three bytes in a percent-encoded file URL.
  if (!data.length || data.length > 3 * maxPath + 32) return nil;
  NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (!string) return nil;
  NSURLComponents *url = [[NSURLComponents alloc] initWithString:string encodingInvalidCharacters:NO];
  if (![url.scheme.lowercaseString isEqualToString:@"file"] || url.port ||
      url.percentEncodedUser || url.percentEncodedPassword ||
      url.percentEncodedQuery || url.percentEncodedFragment ||
      (url.encodedHost.length && ![url.encodedHost.lowercaseString isEqualToString:@"localhost"])) return nil;
  NSString *path = url.path;
  if (![path hasPrefix:@"/"]) return nil;
  NSData *bytes = [path dataUsingEncoding:NSUTF8StringEncoding];
  if (!bytes.length || bytes.length > maxPath || memchr(bytes.bytes, 0, bytes.length)) return nil;
  return bytes;
}

static inline uint32_t read(NSPasteboard *board, uint32_t format, void *context, Emit emit) {
  if (!emit) return 5;
  NSPasteboardType type;
  switch (format) {
    case 1: type = NSPasteboardTypeString; break;
    case 2: type = NSPasteboardTypeHTML; break;
    case 4: type = NSPasteboardTypePNG; break;
    case 8: type = NSPasteboardTypeFileURL; break;
    default: return 5;
  }
  if (!board) return 1;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150400
  if (@available(macOS 15.4, *)) {
    if ([board.name isEqualToString:NSPasteboardNameGeneral] &&
        board.accessBehavior == NSPasteboardAccessBehaviorAlwaysDeny) return 2;
  }
#endif
  // Ask for exactly one representation. Never synthesize plain text by
  // reading a file URL, or rasterize an arbitrary native image here.
  NSArray<NSPasteboardItem *> *items = board.pasteboardItems;
  if (!items) return 4;
  size_t count = 0, total = 0;
  for (NSPasteboardItem *item in items) {
    if (![item.types containsObject:type]) continue;
    if (++count > maxFiles) return 4;
    @autoreleasepool {
      __attribute__((objc_precise_lifetime)) NSData *data = [item dataForType:type];
      if (!data) return 4;
      if (format == 8) {
        data = localPath(data);
        if (!data || (total += data.length) > maxPaths) return 4;
      } else if (format == 4) {
        if (!data.length || data.length > maxPNG) return 4;
      } else if (data.length > maxText) return 4;
      // Core validates UTF-8 and PNG structure while these bytes are borrowed.
      const auto *bytes = static_cast<const uint8_t *>(data.bytes);
      static constexpr uint8_t empty = 0;
      const uint32_t status = emit(context, bytes ? bytes : &empty, uint32_t(data.length));
      if (status || format != 8) return status;
    }
  }
  return count ? 0 : 1;
}

} // namespace electrobun::macClipboard
