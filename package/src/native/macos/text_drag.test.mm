// Offline test. No NSWindow, system drag session or pasteboard is created.
// xcrun clang++ -std=c++20 -fobjc-arc -framework Cocoa text_drag.test.mm -o /tmp/text-drag-test
#include "text_drag.h"
#include <cassert>

static uintptr_t current = 0;
static unsigned int moves, drops, ends;
static bool receive(uintptr_t token, uint32_t kind, double x, double y, uint32_t) {
  if (!token || token != current) return false;
  if (kind == EBDragAuthorize) return true;
  if (kind == EBDragEnd) {
    ++ends;
    return false;
  }
  assert(x == 50 && y == 20);
  if (kind == EBDragMove) ++moves;
  if (kind == EBDragDrop) ++drops;
  return true;
}

static bool fileDrop(void *ctx, double x, double y, const char *path) {
  assert(x == 50 && y == 20);
  if (path) {
    assert(!strcmp(path, "/tmp/image one.png") || !strcmp(path, "/tmp/image two.png"));
    ++*static_cast<int *>(ctx);
  }
  return true;
}

@interface TextTarget : NSObject
@property(nonatomic, copy) NSString *received;
@property(nonatomic, strong) id draggingSource;
@end
@implementation TextTarget
- (BOOL)setString:(NSString *)value forType:(NSPasteboardType)type {
  assert([type isEqual:NSPasteboardTypeString]);
  self.received = value;
  return YES;
}
- (NSDragOperation)draggingSourceOperationMask { return NSDragOperationCopy; }
- (id)draggingPasteboard { return self; }
- (NSArray *)types { return @[NSPasteboardTypeFileURL]; }
- (NSArray *)readObjectsForClasses:(NSArray *)classes options:(NSDictionary *)options {
  assert([classes.firstObject isEqual:[NSURL class]] && [options[NSPasteboardURLReadingFileURLsOnlyKey] boolValue]);
  return @[[NSURL fileURLWithPath:@"/tmp/image one.png"], [NSURL URLWithString:@"https://example.test/img"],
           [NSURL URLWithString:@"file://other/tmp/remote.png"], [NSURL fileURLWithPath:@"/tmp/image two.png"]];
}
- (NSPoint)draggingLocation { return NSMakePoint(50, 80); }
@end

@interface TextViewProbe : EBTextDragView
@end
@implementation TextViewProbe
- (NSPoint)convertPoint:(NSPoint)point fromView:(NSView *)view { return point; }
- (void)unregisterDraggedTypes {}
@end

static EBTextDrag *attach(EBTextDragView *view) {
  EBTextDrag *drag = [EBTextDrag new];
  drag.owner = view;
  drag.token = ++current;
  drag.send = receive;
  drag.text = @"/project/example.txt";
  view.ebTextDrag = drag;
  return drag;
}

int main() {
  @autoreleasepool {
    TextViewProbe *view = [[TextViewProbe alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
    assert(![view ebBeginDrag:@"no mouse" allowMove:NO token:1 callback:receive]);
    EBTextDrag *drag = attach(view);
    TextTarget *target = [TextTarget new];
    [drag pasteboard:nil item:(id)target provideDataForType:NSPasteboardTypeFileURL];
    assert(!target.received);
    [drag pasteboard:nil item:(id)target provideDataForType:NSPasteboardTypeString];
    assert([target.received isEqual:drag.text]);
    target.received = nil;
    assert([view draggingEntered:(id)target] == NSDragOperationNone);
    target.draggingSource = drag;
    assert([view draggingEntered:(id)target] == NSDragOperationCopy);
    drag.allowMove = YES;
    assert([view draggingUpdated:(id)target] == NSDragOperationMove);
    assert([view performDragOperation:(id)target]);
    assert(moves == 2 && drops == 1);

    // A retired token fails even before queued AppKit cleanup arrives.
    ++current;
    [drag pasteboard:nil item:(id)target provideDataForType:NSPasteboardTypeString];
    assert(!target.received);
    assert(![view performDragOperation:(id)target]);
    [view ebCancelDrag:drag.token];
    assert(!drag.text && !drag.owner && !drag.send && !view.ebTextDrag);
    EBTextDrag *replacement = attach(view);
    [view ebCancelDrag:drag.token];
    assert(view.ebTextDrag == replacement && ![view performDragOperation:(id)target]);
    [drag pasteboard:nil item:(id)target provideDataForType:NSPasteboardTypeString];
    assert(!target.received && drops == 1);
    [replacement draggingSession:(id)target endedAtPoint:NSZeroPoint operation:NSDragOperationNone];
    assert(ends == 1 && !view.ebTextDrag && !replacement.text && !replacement.send);
    int files = 0;
    target.draggingSource = nil;
    view.ebFileContext = &files;
    view.ebFileDrop = fileDrop;
    assert([view draggingEntered:(id)target] == NSDragOperationCopy && !files);
    assert([view performDragOperation:(id)target] && files == 2);
    view.ebFileDrop = nullptr;
    assert(![view performDragOperation:(id)target] && files == 2);
  }
}
