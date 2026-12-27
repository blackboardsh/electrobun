#pragma once
#import <AppKit/AppKit.h>
#include "file_drag.h"

// UI Core assigns a never-reused token per gesture. Returning to this view
// uses the same retained gesture as before it crossed the window edge.
using EBFileDropCallback = bool (*)(void *, double, double, const char *);
using EBTextDragCallback = bool (*)(uintptr_t, uint32_t, double, double, uint32_t);
enum : uint32_t { EBDragMove, EBDragDrop, EBDragEnd, EBDragAuthorize };
@class EBTextDragView;

@interface EBTextDrag : NSObject <NSDraggingSource, NSPasteboardItemDataProvider>
@property(nonatomic, weak) EBTextDragView *owner;
@property(nonatomic, assign) uintptr_t token;
@property(nonatomic, assign) BOOL allowMove;
@property(atomic, assign) EBTextDragCallback send;
@property(atomic, copy) NSString *text;
- (void)invalidate;
@end

@interface EBTextDragView : NSView
@property(nonatomic, strong) EBFileReceiver *ebReceiver;
@property(nonatomic, strong) EBFileDrag *ebFileDrag;
@property(nonatomic, strong) NSEvent *ebFileMouseDown;
- (void)ebCloseFileDrags;
@property(nonatomic, assign) EBFileDropCallback ebFileDrop;
@property(nonatomic, assign) void *ebFileContext;
- (void)ebUpdateDragTypes;
@property(nonatomic, strong) NSEvent *ebDragEvent;
@property(nonatomic, strong) EBTextDrag *ebTextDrag;
- (uint32_t)modifierMaskFromEvent:(NSEvent *)event;
- (BOOL)ebBeginDrag:(NSString *)text allowMove:(BOOL)move
              token:(uintptr_t)token callback:(EBTextDragCallback)send;
- (void)ebCancelDrag:(uintptr_t)token;
@end

@implementation EBTextDrag
- (void)invalidate {
  self.send = nullptr;
  self.text = nil;
  self.owner = nil;
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
  EBTextDragCallback send = self.send;
  if (!send || !send(self.token, EBDragAuthorize, 0, 0, 0))
    return NSDragOperationNone;
  return self.allowMove ? NSDragOperationCopy | NSDragOperationMove : NSDragOperationCopy;
}
// Never copy to the general pasteboard. Promise only plain text to this
// drag's own item, rechecking the source when a receiver requests bytes.
- (void)pasteboard:(NSPasteboard *)pasteboard item:(NSPasteboardItem *)item
    provideDataForType:(NSPasteboardType)type {
  EBTextDragCallback send = self.send;
  if (![type isEqualToString:NSPasteboardTypeString] || !send ||
      !send(self.token, EBDragAuthorize, 0, 0, 0))
    return;
  NSString *text = self.text;
  if (text) [item setString:text forType:type];
}
- (void)draggingSession:(NSDraggingSession *)session endedAtPoint:(NSPoint)point
               operation:(NSDragOperation)operation {
  EBTextDragCallback send = self.send;
  if (send) send(self.token, EBDragEnd, 0, 0, 0);
  [self.owner ebCancelDrag:self.token];
  [self invalidate];
}
@end

@implementation EBTextDragView
- (void)ebUpdateDragTypes {
  if (self.ebTextDrag) [self registerForDraggedTypes:@[NSPasteboardTypeString]];
  else if (self.ebReceiver || self.ebFileDrop) [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
  else [self unregisterDraggedTypes];
}
- (uint32_t)modifierMaskFromEvent:(NSEvent *)event {
  uint32_t mods = 0;
  if ([event modifierFlags] & NSEventModifierFlagShift) mods |= 1;
  if ([event modifierFlags] & NSEventModifierFlagControl) mods |= 2;
  if ([event modifierFlags] & NSEventModifierFlagOption) mods |= 4;
  if ([event modifierFlags] & NSEventModifierFlagCommand) mods |= 8;
  return mods;
}
- (void)ebCancelDrag:(uintptr_t)token {
  EBTextDrag *drag = self.ebTextDrag;
  if (!drag || drag.token != token) return;
  [drag invalidate];
  self.ebTextDrag = nil;
  [self ebUpdateDragTypes];
}
- (void)setEbReceiver:(EBFileReceiver *)receiver {
  if (_ebReceiver == receiver) return;
  [_ebReceiver invalidate];
  _ebReceiver = receiver;
  [self ebUpdateDragTypes];
}
- (void)ebCloseFileDrags {
  self.ebReceiver = nil;
  self.ebFileMouseDown = nil;
  [self.ebFileDrag finish:9 action:0];
  self.ebFileDrag = nil;
}
- (void)viewWillMoveToWindow:(NSWindow *)window {
  if (!window) {
    [self ebCloseFileDrags];
    [self ebCancelDrag:self.ebTextDrag.token];
  }
  [super viewWillMoveToWindow:window];
}
- (BOOL)ebBeginDrag:(NSString *)text allowMove:(BOOL)move
              token:(uintptr_t)token callback:(EBTextDragCallback)send {
  NSEvent *event = self.ebDragEvent;
  if (!event || event != NSApp.currentEvent || event.type != NSEventTypeLeftMouseDragged ||
      !self.window || event.window != self.window || self.ebTextDrag || self.ebFileDrag.done ||
      !text.length || !token || !send || !send(token, EBDragAuthorize, 0, 0, 0))
    return NO;
  NSPoint at = [self convertPoint:event.locationInWindow fromView:nil];
  if (NSPointInRect(at, self.bounds)) return NO;

  EBTextDrag *drag = [EBTextDrag new];
  drag.token = token;
  drag.owner = self;
  drag.send = send;
  drag.text = text;
  drag.allowMove = move;
  NSPasteboardItem *item = [NSPasteboardItem new];
  if (![item setDataProvider:drag forTypes:@[NSPasteboardTypeString]]) return NO;
  NSDraggingItem *image = [[NSDraggingItem alloc] initWithPasteboardWriter:item];
  [image setDraggingFrame:NSMakeRect(at.x - 4, at.y - 4, 24, 24)
                 contents:[NSImage imageNamed:NSImageNameMultipleDocuments]];
  self.ebTextDrag = drag;
  [self ebUpdateDragTypes];
  if (![self beginDraggingSessionWithItems:@[image] event:event source:drag]) {
    [self ebCancelDrag:token];
    return NO;
  }
  return YES;
}
// Never read arbitrary incoming pasteboard data or confuse another
// window's source with the one that temporarily registered this view.
- (NSDragOperation)ebRouteDrag:(id<NSDraggingInfo>)info kind:(uint32_t)kind {
  EBTextDrag *drag = self.ebTextDrag;
  NSPoint p = [self convertPoint:info.draggingLocation fromView:nil];
  double y = self.isFlipped ? p.y : self.bounds.size.height - p.y;
  if (!drag) {
    __attribute__((objc_precise_lifetime)) EBFileReceiver *receiver = self.ebReceiver;
    if (receiver) {
      NSRect bounds = self.bounds;
      NSPoint local = NSMakePoint(p.x - NSMinX(bounds),
          self.isFlipped ? p.y - NSMinY(bounds) : NSMaxY(bounds) - p.y);
      return [receiver route:info at:local drop:kind == EBDragDrop];
    }
    EBFileDropCallback callback = self.ebFileDrop;
    void *ctx = self.ebFileContext;
    if (!callback || !(info.draggingSourceOperationMask & NSDragOperationCopy) ||
        ![info.draggingPasteboard.types containsObject:NSPasteboardTypeFileURL] ||
        !callback(ctx, p.x, y, nullptr)) return NSDragOperationNone;
    if (kind != EBDragDrop) return NSDragOperationCopy;
    NSArray *files = [info.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
      options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    bool accepted = false;
    for (NSURL *url in files) {
      if (!url.isFileURL || (url.host.length && ![url.host isEqualToString:@"localhost"])) continue;
      const char *path = url.fileSystemRepresentation;
      if (path && path[0] == '/') accepted |= callback(ctx, p.x, y, path);
    }
    return accepted ? NSDragOperationCopy : NSDragOperationNone;
  }
  if (info.draggingSource != drag || !drag.send) return NSDragOperationNone;
  uint32_t mods = [self modifierMaskFromEvent:NSApp.currentEvent];
  if (!drag.send(drag.token, kind, p.x, y, mods)) return NSDragOperationNone;
  return drag.allowMove && !(mods & (2 | 4)) ? NSDragOperationMove : NSDragOperationCopy;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
  return [self ebRouteDrag:info kind:EBDragMove];
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info {
  return [self ebRouteDrag:info kind:EBDragMove];
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
  return [self ebRouteDrag:info kind:EBDragDrop] != NSDragOperationNone;
}
@end
