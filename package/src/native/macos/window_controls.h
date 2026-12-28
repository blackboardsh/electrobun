#pragma once

#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <algorithm>
#include <cfloat>
#include <cmath>

// Ownership outlives visibility. AppKit would show a hidden child on
// addChildWindow: or beginSheet:, so keep a weak link while it is hidden.
@interface ElectrobunWindowOwner : NSObject
@property(nonatomic, weak) NSWindow *parent;
@property(nonatomic) BOOL modal;
@end
@implementation ElectrobunWindowOwner
@end

namespace electrobun {

// The FFI caller can race a native close before its UI block runs. Compare
// identities without retaining or messaging the caller's potentially stale ptr.
static inline NSWindow *liveWindow(void *ptr, uint32_t id, uint32_t (*identify)(NSWindow *)) {
  if (!ptr || !id) return nil;
  for (NSWindow *window in NSApp.windows)
    if ((__bridge void *)window == ptr && identify(window) == id) return window;
  return nil;
}

// AppKit enforces contentMinSize/contentMaxSize on user drags, but not on
// setFrame:. Convert the proposed outer frame, keeping its top left fixed.
static inline NSRect constrainWindowFrame(NSWindow *window, NSRect frame) {
  const NSSize lo = window.contentMinSize, hi = window.contentMaxSize;
  if (lo.width == 0 && lo.height == 0 && hi.width >= FLT_MAX && hi.height >= FLT_MAX) return frame;
  NSRect content = [window contentRectForFrameRect:frame];
  const NSSize previous = content.size;
  content.size.width = std::clamp(content.size.width, lo.width, hi.width);
  content.size.height = std::clamp(content.size.height, lo.height, hi.height);
  if (NSEqualSizes(content.size, previous)) return frame;
  const CGFloat top = NSMaxY(frame);
  frame.size = [window frameRectForContentRect:content].size;
  frame.origin.y = top - NSHeight(frame);
  return frame;
}

static inline uint32_t setContentLimits(NSWindow *window, double minW, double minH,
                                        double maxW, double maxH) {
  for (double v : {minW, minH, maxW, maxH})
    if (!std::isfinite(v) || v < 0 || v > 1000000) return 5;
  if ((maxW && maxW < minW) || (maxH && maxH < minH)) return 5;
  // Relax the old minimum before moving the maximum below it.
  window.contentMinSize = NSZeroSize;
  window.contentMaxSize = NSMakeSize(maxW ? maxW : FLT_MAX, maxH ? maxH : FLT_MAX);
  window.contentMinSize = NSMakeSize(minW, minH);
  if (!(window.styleMask & NSWindowStyleMaskFullScreen)) {
    NSRect frame = constrainWindowFrame(window, window.frame);
    if (!NSEqualRects(frame, window.frame)) [window setFrame:frame display:YES animate:NO];
  }
  return 0;
}

static inline uint32_t setResizable(NSWindow *window, bool enabled) {
  if (!!(window.styleMask & NSWindowStyleMaskResizable) == enabled) return 0;
  if (window.styleMask & NSWindowStyleMaskFullScreen) return 8;
  NSResponder *responder = window.firstResponder;
  const NSWindowButton buttons[] = {NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton};
  BOOL hidden[3];
  for (unsigned i = 0; i < 3; ++i) hidden[i] = [window standardWindowButton:buttons[i]].hidden;
  window.styleMask ^= NSWindowStyleMaskResizable;
  for (unsigned i = 0; i < 3; ++i) [window standardWindowButton:buttons[i]].hidden = hidden[i];
  if (responder && responder != window.firstResponder) [window makeFirstResponder:responder];
  return 0;
}

static char ownerKey, childrenKey;
static inline ElectrobunWindowOwner *owner(NSWindow *window) {
  return objc_getAssociatedObject(window, &ownerKey);
}
static inline NSHashTable<NSWindow *> *ownedChildren(NSWindow *window) {
  return objc_getAssociatedObject(window, &childrenKey);
}

static inline void suspendOwnership(NSWindow *child) {
  NSWindow *parent = owner(child).parent;
  if (!parent) return;
  if (child.sheetParent == parent) [parent endSheet:child];
  if (child.parentWindow == parent) [parent removeChildWindow:child];
}

static inline void attachVisibleChild(NSWindow *child) {
  ElectrobunWindowOwner *link = owner(child);
  NSWindow *parent = link.parent;
  if (!parent.visible || !child.visible || child.sheetParent || child.parentWindow) return;
  if (link.modal) [parent beginSheet:child completionHandler:nil];
  else [parent addChildWindow:child ordered:NSWindowAbove];
}

static inline void windowShown(NSWindow *window) {
  attachVisibleChild(window);
  for (NSWindow *child in ownedChildren(window).allObjects) attachVisibleChild(child);
}

static inline void dropOwnership(NSWindow *child) {
  NSWindow *parent = owner(child).parent;
  if (!parent) return;
  [ownedChildren(parent) removeObject:child];
  suspendOwnership(child);
  objc_setAssociatedObject(child, &ownerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static inline uint32_t setOwner(NSWindow *child, NSWindow *parent, bool modal) {
  if (!parent && modal) return 5;
  for (NSWindow *p = parent; p; p = owner(p).parent)
    if (p == child) return 5;
  ElectrobunWindowOwner *old = owner(child);
  if (old.parent == parent && old.modal == modal) return 0;
  if ((modal && parent.attachedSheet && parent.attachedSheet != child) ||
      (child.sheetParent && child.sheetParent != old.parent) ||
      (child.parentWindow && child.parentWindow != old.parent)) return 8;
  const bool visible = child.visible;
  dropOwnership(child);
  if (parent) {
    ElectrobunWindowOwner *link = [ElectrobunWindowOwner new];
    link.parent = parent;
    link.modal = modal;
    objc_setAssociatedObject(child, &ownerKey, link, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSHashTable<NSWindow *> *children = ownedChildren(parent);
    if (!children) {
      children = NSHashTable.weakObjectsHashTable;
      objc_setAssociatedObject(parent, &childrenKey, children, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [children addObject:child];
  }
  // endSheet: orders the child out. Detaching must leave it visible.
  if (visible && !child.visible) [child orderFront:nil];
  attachVisibleChild(child);
  return 0;
}

static inline void windowClosing(NSWindow *window) {
  NSWindow *parent = owner(window).parent;
  const bool restore = window.keyWindow && parent.visible && !parent.miniaturized;
  dropOwnership(window);
  for (NSWindow *child in ownedChildren(window).allObjects) {
    const bool visible = child.visible;
    dropOwnership(child);
    if (visible && !child.visible) [child orderFront:nil];
  }
  if (restore && parent.visible && !parent.attachedSheet) [parent makeKeyWindow];
}

} // namespace electrobun
