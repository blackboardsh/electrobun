#pragma once
#import <AppKit/AppKit.h>

using EBDeliverFile = uint32_t (*)(uint32_t, uint64_t, double, double, uint32_t, const char *);
using EBFileDragDone = void (*)(uint64_t, uint32_t, uint32_t);

static uint32_t ebFileActions(NSDragOperation operations) {
  return ((operations & NSDragOperationCopy) ? 1 : 0) |
         ((operations & NSDragOperationLink) ? 2 : 0);
}
static NSDragOperation ebFileOperations(uint32_t actions) {
  return NSDragOperation(((actions & 1) ? NSDragOperationCopy : 0) |
                         ((actions & 2) ? NSDragOperationLink : 0));
}
static uint32_t ebFileAction(uint32_t mask) {
  return (mask & 1) ? 1 : (mask & 2);
}

// Scope ownership belongs to this exact registration. The Core callback
// copies paths for later use, so access must outlive performDragOperation:.
@interface EBFileReceiver : NSObject
@property(nonatomic) uint32_t viewId;
@property(nonatomic) uint64_t generation;
@property(nonatomic) EBDeliverFile deliver;
@property(nonatomic, strong) NSMutableSet<NSURL *> *scopes;
- (void)invalidate;
- (NSDragOperation)route:(id<NSDraggingInfo>)info at:(NSPoint)p drop:(BOOL)drop;
@end

@implementation EBFileReceiver
- (void)invalidate {
  _deliver = nullptr;
  for (NSURL *url in _scopes) [url stopAccessingSecurityScopedResource];
  _scopes = nil;
}
- (void)dealloc { [self invalidate]; }
- (NSDragOperation)route:(id<NSDraggingInfo>)info at:(NSPoint)p drop:(BOOL)drop {
  uint32_t offered = ebFileActions(info.draggingSourceOperationMask);
  if (!offered || ![info.draggingPasteboard.types containsObject:NSPasteboardTypeFileURL] ||
      !_deliver)
    return NSDragOperationNone;
  uint32_t action = ebFileAction(_deliver(_viewId, _generation, p.x, p.y, offered, nullptr) & offered);
  if (!action || !_deliver) return NSDragOperationNone;
  if (!drop) return ebFileOperations(action);

  NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
    options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
  if (urls.count > 64) return NSDragOperationNone;
  BOOL accepted = NO;
  size_t remaining = 1 << 20;
  for (NSURL *url in urls) {
    if (!_deliver) break; // A previous delivery can synchronously detach.
    if (!url.isFileURL || (url.host.length && ![url.host isEqual:@"localhost"]) ||
        url.user || url.password || url.port || url.query || url.fragment) continue;
    NSString *path = url.path;
    const char *bytes = path.UTF8String;
    NSUInteger length = [path lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (!bytes || bytes[0] != '/' || length > 131072 || length > remaining ||
        strlen(bytes) != length) continue;
    remaining -= length;
    // Non-sandboxed URLs commonly need no scope. Only successful starts
    // must be balanced, and repeated drops share the original grant.
    BOOL started = ![_scopes containsObject:url] && [url startAccessingSecurityScopedResource];
    if (!_deliver) {
      if (started) [url stopAccessingSecurityScopedResource];
      break;
    }
    if (started) {
      if (_scopes.count >= 64) {
        [url stopAccessingSecurityScopedResource];
        continue;
      }
      if (!_scopes) _scopes = [NSMutableSet set];
      [_scopes addObject:url];
    }
    if (_deliver(_viewId, _generation, p.x, p.y, action, bytes) & action) {
      accepted = YES;
    } else if (started && _deliver) {
      [_scopes removeObject:url];
      [url stopAccessingSecurityScopedResource];
    }
  }
  return accepted ? ebFileOperations(action) : NSDragOperationNone;
}
@end

@interface EBFileDrag : NSObject <NSDraggingSource>
@property(nonatomic) uint64_t token;
@property(nonatomic) uint32_t actions;
@property(nonatomic) EBFileDragDone done;
- (void)finish:(uint32_t)status action:(uint32_t)action;
@end

@implementation EBFileDrag
- (NSDragOperation)draggingSession:(NSDraggingSession *)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
  return _done ? ebFileOperations(_actions) : NSDragOperationNone;
}
- (void)finish:(uint32_t)status action:(uint32_t)action {
  EBFileDragDone done = _done;
  _done = nullptr;
  if (done) done(_token, status, action);
}
- (void)draggingSession:(NSDraggingSession *)session endedAtPoint:(NSPoint)point
               operation:(NSDragOperation)operation {
  uint32_t action = ebFileAction(ebFileActions(operation) & _actions);
  [self finish:action ? 0 : 3 action:action];
}
@end

static NSArray<NSDraggingItem *> *ebFileDragItems(const char *const *paths, uint32_t count,
                                                  NSPoint at) {
  if (!paths || !count || count > 64) return nil;
  NSMutableArray *items = [NSMutableArray arrayWithCapacity:count];
  NSImage *icon = [NSImage imageNamed:NSImageNameMultipleDocuments];
  size_t remaining = 1 << 20;
  for (uint32_t i = 0; i < count; ++i) {
    if (!paths[i] || paths[i][0] != '/') return nil;
    size_t length = strnlen(paths[i], 131073);
    if (length > 131072 || length > remaining) return nil;
    remaining -= length;
    NSString *path = [[NSString alloc] initWithBytes:paths[i] length:length encoding:NSUTF8StringEncoding];
    if (!path) return nil;
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:NO];
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:url];
    [item setDraggingFrame:NSMakeRect(at.x - 4, at.y - 4, 24, 24) contents:icon];
    [items addObject:item];
  }
  return items;
}
