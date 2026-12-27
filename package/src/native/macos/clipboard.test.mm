#include "clipboard.h"
#include <cassert>
#include <cstdio>
#include <string>
#include <vector>

namespace clip = electrobun::macClipboard;
using Items = std::vector<std::string>;
static uint32_t collect(void *context, const uint8_t *bytes, uint32_t length) {
  assert(bytes);
  static_cast<Items *>(context)->emplace_back(reinterpret_cast<const char *>(bytes), length);
  return 0;
}

static Items readItems(NSPasteboard *board, uint32_t format, uint32_t expected = 0) {
  Items items;
  const auto actual = clip::read(board, format, &items, collect);
  if (actual != expected) fprintf(stderr, "Private pasteboard format %u expected %u got %u at revision %ld\n",
                                  format, expected, actual, (long)board.changeCount);
  assert(actual == expected);
  return items;
}

static void test(NSPasteboard *board) {
  assert(board && ![board.name isEqualToString:NSPasteboardNameGeneral]);
  auto *pixel = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:1 pixelsHigh:1
      bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
      bytesPerRow:4 bitsPerPixel:32];
  memset(pixel.bitmapData, 255, 4);
  NSData *png = [pixel representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  assert(png.length);
  const char *files[] = {"/tmp/猫 🐇%20#?.txt", "/tmp/a\nquote\".pdf", "/tmp/subdirectory/"};
  const char *text = "café 你好 🥕\n";
  const char *html = "<strong>你好 🥕</strong>";
  assert(clip::write(board, text, html, static_cast<const uint8_t *>(png.bytes),
                     png.length, files, 3) == 0);
  assert(board.pasteboardItems.count == 3);
  assert([[board stringForType:NSPasteboardTypeString] isEqualToString:@(text)]);
  assert([[board stringForType:NSPasteboardTypeHTML] isEqualToString:@(html)]);
  assert([[board dataForType:NSPasteboardTypePNG] isEqualToData:png]);
  assert(readItems(board, 1) == Items{text});
  assert(readItems(board, 2) == Items{html});
  assert(readItems(board, 4) == Items{std::string(static_cast<const char *>(png.bytes), png.length)});
  assert(readItems(board, 8) == Items(files, files + 3));
  int calls = 0;
  assert(clip::read(board, 8, &calls, [](void *ctx, const uint8_t *, uint32_t) -> uint32_t {
    ++*static_cast<int *>(ctx);
    return 8;
  }) == 8 && calls == 1);
  assert(clip::read(board, 3, nullptr, collect) == 5);
  assert(clip::read(board, 1, nullptr, nullptr) == 5);
  assert(clip::read(nil, 8, nullptr, collect) == 1);

  // Failed staging must leave the previously published representations intact.
  const auto revision = board.changeCount;
  const char *relative[] = {files[0], "not-absolute"};
  const uint8_t byte = 0;
  assert(clip::write(board, nullptr, nullptr, nullptr, 0, nullptr, 0) == 5);
  assert(clip::write(board, nullptr, html, nullptr, 0, nullptr, 0) == 5);
  assert(clip::write(board, text, "\xFF", nullptr, 0, nullptr, 0) == 5);
  assert(clip::write(board, text, html, nullptr, 1, nullptr, 0) == 5);
  assert(clip::write(board, text, html, &byte, clip::maxPNG + 1, nullptr, 0) == 5);
  assert(clip::write(board, text, html, nullptr, 0, relative, 2) == 5);
  assert(clip::write(board, text, html, nullptr, 0, files, 65) == 5);
  std::string path(clip::maxPath, 'x');
  path[0] = '/';
  const char *many[9];
  for (auto &p : many) p = path.c_str();
  assert(clip::write(board, nullptr, nullptr, nullptr, 0, many, 9) == 5);
  std::string huge(clip::maxText + 1, 'x');
  assert(clip::write(board, huge.c_str(), nullptr, nullptr, 0, nullptr, 0) == 5);
  assert(board.changeCount == revision && readItems(board, 8) == Items(files, files + 3));

  assert(clip::write(board, nullptr, nullptr, nullptr, 0, files, 3) == 0);
  for (uint32_t format : {1, 2, 4}) assert(readItems(board, format, 1).empty());
  assert(readItems(board, 8) == Items(files, files + 3));
  assert(clip::write(board, "", nullptr, nullptr, 0, nullptr, 0) == 0);
  assert(readItems(board, 1) == Items{""});
  for (uint32_t format : {2, 4, 8}) assert(readItems(board, format, 1).empty());
  [board clearContents];
  assert([board setString:@(huge.c_str()) forType:NSPasteboardTypeString]);
  assert(readItems(board, 1, 4).empty());

  assert([ebLocalFilePath(@"file:///tmp/literal%2500") isEqualToString:@"/tmp/literal%00"]);
  assert(!ebLocalFilePath(@"file:///tmp/invalid%00suffix"));
  assert(!ebLocalFilePath(@"file:///tmp/invalid%FFsuffix"));
  for (NSString *url in @[@"https://example.com/a", @"file://server/path", @"file:relative",
                          @"file://%FF/path", @"file:///bad%00path", @"file:///a?query", @"file:///bad%FFpath"]) {
    assert(!ebLocalFilePath(url));
    [board clearContents];
    assert([board setString:url forType:NSPasteboardTypeFileURL]);
    assert([board setString:@"public text" forType:NSPasteboardTypeString]);
    assert(readItems(board, 1) == Items{"public text"});
    assert(readItems(board, 8, 4).empty());
  }
  [board clearContents];
  NSMutableArray *tooMany = [NSMutableArray array];
  for (unsigned i = 0; i <= clip::maxFiles; ++i) {
    NSPasteboardItem *item = [NSPasteboardItem new];
    assert([item setString:@"file:///tmp/file" forType:NSPasteboardTypeFileURL]);
    [tooMany addObject:item];
  }
  assert([board writeObjects:tooMany]);
  assert(readItems(board, 8, 4).size() <= clip::maxFiles);
  [board clearContents];
  assert([board setString:@"file://localhost/tmp/a%20b" forType:NSPasteboardTypeFileURL]);
  assert(readItems(board, 8) == Items{"/tmp/a b"});
}

int main() {
  @autoreleasepool {
    NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
    test(board);
    [board releaseGlobally];
    puts("macOS private clipboard passed");
  }
}
