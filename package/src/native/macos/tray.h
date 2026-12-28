#pragma once

#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <cmath>
#include "main_thread.h"
#include "menu_builder.h"
#include "../shared/menu_callbacks.h"

namespace electrobun {

static bool validMacTrayItems(id items, unsigned depth = 0) {
  if (depth > 32 || ![items isKindOfClass:NSArray.class]) return false;
  for (NSDictionary *item in items) {
    if (![item isKindOfClass:NSDictionary.class]) return false;
    if (item[@"submenu"] && !validMacTrayItems(item[@"submenu"], depth + 1)) return false;
    for (NSString *key in @[@"type", @"label", @"action", @"accelerator", @"role", @"tooltip"])
      if (item[key] && ![item[key] isKindOfClass:NSString.class]) return false;
    for (NSString *key in @[@"enabled", @"checked", @"hidden"])
      if (item[key] && CFGetTypeID((__bridge CFTypeRef)item[key]) != CFBooleanGetTypeID()) return false;
    NSNumber *mask = item[@"modifierMask"];
    if (mask && (![mask isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)mask) != CFNumberGetTypeID() ||
        CFNumberIsFloatType((__bridge CFNumberRef)mask) || mask.longLongValue < 0)) return false;
  }
  return true;
}

static unsigned trayModifiers(NSEventModifierFlags flags) {
  return ((flags & NSEventModifierFlagShift) ? 1 : 0) |
         ((flags & NSEventModifierFlagControl) ? 2 : 0) |
         ((flags & NSEventModifierFlagOption) ? 4 : 0) |
         ((flags & NSEventModifierFlagCommand) ? 8 : 0);
}

} // namespace electrobun

// A tray keeps its own menu even when AppKit's automatic menu handling is
// disabled. The button owns this target; the target must not retain the item.
@interface EBTrayTarget : NSObject <NSMenuDelegate>
@property(nonatomic, weak) NSStatusItem *item;
@property(nonatomic) electrobun::StatusItemHandler legacy;
@property(nonatomic) electrobun::StatusItemHandler details;
@property(nonatomic) uint32_t trayId, trigger;
@property(nonatomic, strong) NSDictionary *roles;
@property(nonatomic, strong) NSMenu *menu, *deferred;
@property(nonatomic) BOOL tracking, queued;
- (void)configure;
- (uint32_t)replace:(NSData *)json live:(BOOL)live;
- (BOOL)frame:(NSRect *)frame primaryHeight:(CGFloat *)height;
- (uint32_t)popup:(uint32_t)position x:(double)x y:(double)y;
@end

@implementation EBTrayTarget
- (void)configure {
  // Preserve AppKit's default behavior for legacy menu-only apps. An attached
  // menu intercepts the button action, so detach it for custom routing.
  if (!self.details && !self.trigger && self.menu) {
    self.item.menu = self.menu;
    return;
  }
  self.item.menu = nil;
  NSStatusBarButton *button = self.item.button;
  button.target = self;
  button.action = @selector(clicked:);
  [button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp |
      (self.details ? NSEventMaskOtherMouseUp : 0)];
}

- (void)menuWillOpen:(NSMenu *)menu { self.tracking = YES; }
- (void)menuDidClose:(NSMenu *)menu {
  self.tracking = NO;
  if (self.deferred) {
    self.menu = self.deferred;
    self.deferred = nil;
    [self configure];
  }
}

- (uint32_t)replace:(NSData *)json live:(BOOL)live {
  if (!json) return 5;
  if (live && self.tracking) return 8;
  id config = [NSJSONSerialization JSONObjectWithData:json options:0 error:nullptr];
  if (!electrobun::validMacTrayItems(config)) return 5;
  NSMenu *next = electrobunCreateMenuFromConfig(config, self, self.roles);
  if (!next) return 4;
  next.delegate = self;
  // The legacy setter has no status channel. Keep its latest pending update.
  if (self.tracking) self.deferred = next;
  else {
    self.menu = next;
    [self configure];
  }
  return 0;
}

- (BOOL)frame:(NSRect *)frame primaryHeight:(CGFloat *)height {
  NSStatusBarButton *button = self.item.button;
  NSScreen *primary = NSScreen.screens.firstObject;
  if (!self.item.visible || !button.window.visible || !button.window.screen ||
      button.isHiddenOrHasHiddenAncestor || !primary) return NO;
  *frame = [button.window convertRectToScreen:[button convertRect:button.bounds toView:nil]];
  *height = primary.frame.size.height;
  return !NSIsEmptyRect(*frame) && NSIntersectsRect(*frame, button.window.screen.frame);
}

- (void)showMenu:(NSPoint)point {
  [self.menu popUpMenuPositioningItem:nil atLocation:point inView:nil];
}

- (uint32_t)popup:(uint32_t)position x:(double)x y:(double)y {
  if (position > 2 || (position == 2 && (!std::isfinite(x) || !std::isfinite(y)))) return 5;
  if (self.tracking || self.queued) return 8;
  NSRect frame;
  CGFloat height;
  if (!self.menu.numberOfItems || ![self frame:&frame primaryHeight:&height]) return 1;
  NSPoint point = position == 0 ? NSMakePoint(NSMinX(frame), NSMinY(frame)) :
                  position == 1 ? NSEvent.mouseLocation : NSMakePoint(x, height - y);
  // Menu tracking starts a nested event loop. Return to the caller first so
  // it can keep pumping menu callbacks, and cancel if the tray was retired.
  self.queued = YES;
  dispatch_async(dispatch_get_main_queue(), ^{
    self.queued = NO;
    if (self.item && self.menu.numberOfItems && !self.tracking) [self showMenu:point];
  });
  return 0;
}

- (void)activate:(unsigned)button modifiers:(unsigned)modifiers {
  if (!self.item) return;
  BOOL hasMenu = self.menu != nil;
  if (self.details) {
    char json[48];
    snprintf(json, sizeof json, "{\"button\":%u,\"modifiers\":%u}", button, modifiers);
    electrobun::dispatchMenuCallback(self.details, self.trayId, json);
  }
  if (!self.item) return;
  if (!hasMenu) {
    if (button != 3) electrobun::dispatchMenuCallback(self.legacy, self.trayId, "");
  } else if ((self.trigger == 0 && button != 3) || (self.trigger == 3 && (button == 1 || button == 2)) ||
             ((self.trigger == 1 || self.trigger == 2) && button == self.trigger)) {
    [self popup:0 x:0 y:0];
  }
}

- (void)clicked:(id)sender {
  NSEvent *event = NSApp.currentEvent;
  unsigned button = 0;
  if (event.type == NSEventTypeLeftMouseUp) button = 1;
  else if (event.type == NSEventTypeRightMouseUp) button = 2;
  else if (event.type == NSEventTypeOtherMouseUp && event.buttonNumber == 2) button = 3;
  [self activate:button modifiers:electrobun::trayModifiers(event.modifierFlags)];
}

- (void)menuItemClicked:(NSMenuItem *)sender {
  NSString *action = sender.representedObject;
  if (self.item && action) electrobun::dispatchMenuCallback(self.legacy, self.trayId, action.UTF8String);
}
@end

static char trayTargetKey;
static EBTrayTarget *macTrayTarget(NSStatusItem *item) {
  return objc_getAssociatedObject(item, &trayTargetKey);
}

static uint32_t withMacTray(void *ptr, uint32_t (^operation)(EBTrayTarget *)) {
  if (!ptr) return 6;
  __block uint32_t result = 6;
  electrobun::runMacOSMainThread(^{
    @autoreleasepool {
      EBTrayTarget *target = macTrayTarget((__bridge NSStatusItem *)ptr);
      if (target.item) result = operation(target);
    }
  });
  return result;
}

extern "C" uint32_t electrobunSetTrayTooltip(void *ptr, const char *text) {
  if (!text || strnlen(text, 4097) > 4096) return 5;
  return withMacTray(ptr, ^uint32_t(EBTrayTarget *target) {
    NSString *value = [NSString stringWithUTF8String:text];
    if (!value) return 5;
    target.item.button.toolTip = value.length ? value : nil;
    return 0;
  });
}

extern "C" uint32_t electrobunSetTrayClickHandler(void *ptr, electrobun::StatusItemHandler handler) {
  return withMacTray(ptr, ^uint32_t(EBTrayTarget *target) {
    if (target.tracking) return 8;
    target.details = handler;
    [target configure];
    return 0;
  });
}

extern "C" uint32_t electrobunSetTrayMenuTrigger(void *ptr, uint32_t trigger) {
  if (trigger > 4) return 5;
  return withMacTray(ptr, ^uint32_t(EBTrayTarget *target) {
    if (target.tracking) return 8;
    target.trigger = trigger;
    [target configure];
    return 0;
  });
}

extern "C" uint32_t electrobunPopupTrayMenu(void *ptr, uint32_t position, double x, double y) {
  return withMacTray(ptr, ^uint32_t(EBTrayTarget *target) {
    return [target popup:position x:x y:y];
  });
}

extern "C" uint32_t electrobunUpdateTrayMenu(void *ptr, const char *json) {
  if (!json || strnlen(json, 1048577) > 1048576) return 5;
  return withMacTray(ptr, ^uint32_t(EBTrayTarget *target) {
    NSData *data = [[NSString stringWithUTF8String:json] dataUsingEncoding:NSUTF8StringEncoding];
    return [target replace:data live:YES];
  });
}

extern "C" uint32_t electrobunGetTrayBounds(void *ptr, double *out) {
  if (!out) return 5;
  return withMacTray(ptr, ^uint32_t(EBTrayTarget *target) {
    NSRect frame;
    CGFloat height;
    if (![target frame:&frame primaryHeight:&height]) return 1;
    out[0] = NSMinX(frame);
    out[1] = height - NSMaxY(frame);
    out[2] = NSWidth(frame);
    out[3] = NSHeight(frame);
    return 0;
  });
}
