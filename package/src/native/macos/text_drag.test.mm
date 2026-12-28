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
           [NSURL URLWithString:@"file://other/tmp/remote.png"], [NSURL URLWithString:@"file:///tmp/embedded%00nul"], [NSURL fileURLWithPath:@"/tmp/image two.png"]];
}
- (NSPoint)draggingLocation { return NSMakePoint(50, 80); }
@end

@interface TextViewProbe : EBTextDragView
@end
@implementation TextViewProbe
- (NSPoint)convertPoint:(NSPoint)point fromView:(NSView *)view { return point; }
- (void)unregisterDraggedTypes {}
- (void)registerForDraggedTypes:(NSArray *)types {}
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

// A fake URL lets us count successful scope acquisitions and releases
// without reading files, asking for sandbox permissions or touching Finder.
@interface ScopedFile : NSObject
@property(nonatomic) unsigned starts, stops;
@end
@implementation ScopedFile
- (BOOL)isFileURL { return YES; }
- (NSString *)path { return @"/tmp/image 🐝.png"; }
- (NSString *)absoluteString { return @"file:///tmp/image%20%F0%9F%90%9D.png"; }
- (NSString *)host { return nil; }
- (NSString *)user { return nil; }
- (NSString *)password { return nil; }
- (NSNumber *)port { return nil; }
- (NSString *)query { return nil; }
- (NSString *)fragment { return nil; }
- (BOOL)startAccessingSecurityScopedResource { self.starts++; return YES; }
- (void)stopAccessingSecurityScopedResource { self.stops++; }
@end

@interface FileOffer : TextTarget
@property(nonatomic) NSDragOperation offered;
@property(nonatomic, copy) NSArray *files;
@property(nonatomic) unsigned reads;
@end
@implementation FileOffer
- (NSDragOperation)draggingSourceOperationMask { return self.offered; }
- (NSArray *)readObjectsForClasses:(NSArray *)classes options:(NSDictionary *)options {
  assert([classes.firstObject isEqual:NSURL.class] && [options[NSPasteboardURLReadingFileURLsOnlyKey] boolValue]);
  self.reads++;
  return self.files;
}
@end

static unsigned deliveries, probes, requested, completions, result, action;
static __weak EBTextDragView *detach;
static bool rejectFile;
static uint32_t deliver(uint32_t id, uint64_t generation, double x, double y,
                        uint32_t offered, const char *path) {
  assert(id == 42 && generation == UINT64_MAX && x == 50 && y == 20);
  if (!path) { probes++; return requested; }
  if (strcmp(path, "/tmp/image 🐝.png")) fprintf(stderr, "Unexpected synthetic path: %s\n", path);
  assert(!strcmp(path, "/tmp/image 🐝.png"));
  deliveries++;
  detach.ebReceiver = nil;
  return rejectFile ? 0 : requested & offered;
}
static void completed(uint64_t token, uint32_t status, uint32_t selected) {
  assert(token == UINT64_MAX);
  completions++;
  result = status;
  action = selected;
}
static EBFileReceiver *receiver() {
  EBFileReceiver *receiver = [EBFileReceiver new];
  receiver.viewId = 42;
  receiver.generation = UINT64_MAX;
  receiver.deliver = deliver;
  return receiver;
}
static void fileDrags(TextViewProbe *view) {
  FileOffer *offer = [FileOffer new];
  ScopedFile *file = [ScopedFile new];
  offer.files = @[file, [NSURL URLWithString:@"https://example.test/img"],
                  [NSURL URLWithString:@"file://other/tmp/remote.png"],
                  [NSURL URLWithString:@"file:///tmp/embedded%00nul"]];
  int legacy = 0;
  view.ebFileContext = &legacy;
  view.ebReceiver = receiver();
  requested = 3;
  offer.offered = NSDragOperationMove;
  assert(![view performDragOperation:(id)offer] && !probes);
  offer.offered = NSDragOperationCopy | NSDragOperationLink;
  assert([view draggingEntered:(id)offer] == NSDragOperationCopy && !offer.reads);
  requested = 2;
  assert([view draggingUpdated:(id)offer] == NSDragOperationLink && !offer.reads);
  offer.offered = NSDragOperationCopy;
  assert(![view performDragOperation:(id)offer] && !offer.reads);
  offer.offered = NSDragOperationLink;
  assert([view performDragOperation:(id)offer] && deliveries == 1);
  assert([view performDragOperation:(id)offer] && deliveries == 2 && !legacy);
  assert(file.starts == 1 && file.stops == 0);
  view.ebReceiver = receiver();
  assert(file.stops == 1);
  rejectFile = true;
  assert(![view performDragOperation:(id)offer] && file.starts == 2 && file.stops == 2);
  rejectFile = false;
  detach = view;
  offer.files = @[file, file];
  assert([view performDragOperation:(id)offer] && deliveries == 4 && !view.ebReceiver);
  assert(file.starts == 3 && file.stops == 3);
  assert([view performDragOperation:(id)[TextTarget new]] && legacy == 2);
  view.ebFileContext = nullptr;
  detach = nil;
  view.ebReceiver = receiver();
  NSMutableArray<ScopedFile *> *many = [NSMutableArray array];
  for (unsigned i = 0; i < 65; ++i) [many addObject:[ScopedFile new]];
  offer.files = many;
  assert(![view performDragOperation:(id)offer] && !many.firstObject.starts);
  offer.files = [many subarrayWithRange:NSMakeRange(0, 64)];
  assert([view performDragOperation:(id)offer] && view.ebReceiver.scopes.count == 64);
  offer.files = @[many.lastObject];
  assert(![view performDragOperation:(id)offer] && many.lastObject.stops == 1);
  [view viewWillMoveToWindow:nil];
  for (ScopedFile *url in many) assert(url.starts == 1 && url.stops == 1);

  char first[] = "/tmp/first file.png";
  const char *paths[] = {first, "/tmp/second.png"};
  NSArray<NSDraggingItem *> *items = ebFileDragItems(paths, 2, NSZeroPoint);
  first[1] = 'x';
  assert(items.count == 2 && [[items[0].item path] isEqual:@"/tmp/first file.png"]);
  paths[0] = "relative";
  assert(!ebFileDragItems(paths, 1, NSZeroPoint) && !ebFileDragItems(paths, 65, NSZeroPoint));
  EBFileDrag *source = [EBFileDrag new];
  source.token = UINT64_MAX;
  source.actions = 3;
  source.done = completed;
  assert([source draggingSession:(id)offer sourceOperationMaskForDraggingContext:NSDraggingContextOutsideApplication] ==
         (NSDragOperationCopy | NSDragOperationLink));
  [source draggingSession:(id)offer endedAtPoint:NSZeroPoint operation:NSDragOperationLink];
  assert(completions == 1 && result == 0 && action == 2);
  source.done = completed;
  [source draggingSession:(id)offer endedAtPoint:NSZeroPoint operation:NSDragOperationNone];
  assert(completions == 2 && result == 3 && !action);
  source.done = completed;
  view.ebFileDrag = source;
  [view ebCloseFileDrags];
  [source draggingSession:(id)offer endedAtPoint:NSZeroPoint operation:NSDragOperationCopy];
  assert(completions == 3 && result == 9 && !action);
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
    fileDrags(view);
    view.ebFileDrop = nullptr;
    assert(![view performDragOperation:(id)target] && files == 2);
  }
}
