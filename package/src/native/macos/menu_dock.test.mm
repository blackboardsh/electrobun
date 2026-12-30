#import <Cocoa/Cocoa.h>
#include <cstdio>
#include <cstring>
#include <limits>

#include "menu_builder.h"
#include "dock.h"

static int failures = 0;
#define CHECK(condition, message) do { \
  if (!(condition)) { std::fprintf(stderr, "FAIL: %s\n", message); ++failures; } \
} while (false)

@interface AttentionProbe : NSObject
@property(nonatomic) BOOL isActive;
@property(nonatomic) NSRequestUserAttentionType kind;
@end
@implementation AttentionProbe
- (NSInteger)requestUserAttention:(NSRequestUserAttentionType)kind { self.kind = kind; return 42; }
@end

@interface MenuActionProbe : NSObject
@property(nonatomic, assign) NSUInteger clicks;
@property(nonatomic, copy) NSString *lastAction;
- (void)menuItemClicked:(NSMenuItem *)item;
@end
@implementation MenuActionProbe
- (void)menuItemClicked:(NSMenuItem *)item {
  self.clicks++;
  self.lastAction = item.representedObject;
}
@end

@interface SubmenuOpenProbe : NSObject <NSMenuDelegate>
@property(nonatomic, assign) BOOL opened;
@end
@implementation SubmenuOpenProbe
- (void)menuWillOpen:(NSMenu *)menu {
  (void)menu;
  self.opened = YES;
}
@end

static bool openSubmenuThroughAppKit(NSMenu *menu) {
  NSMenuItem *parent = [menu itemAtIndex:0];
  SubmenuOpenProbe *probe = [[SubmenuOpenProbe alloc] init];
  parent.submenu.delegate = probe;
  __block NSUInteger ticks = 0;
  NSTimer *timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
    ++ticks;
    if (probe.opened || ticks >= 20) {
      [menu cancelTrackingWithoutAnimation];
      [t invalidate];
      return;
    }
    // These are application-local events, so the test doesn't need global
    // input-monitoring or Accessibility consent.
    const unichar arrow = NSRightArrowFunctionKey;
    NSString *characters = [NSString stringWithCharacters:&arrow length:1];
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
      modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:0 context:nil
      characters:characters charactersIgnoringModifiers:characters isARepeat:NO keyCode:124];
    [NSApp postEvent:event atStart:NO];
  }];
  [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSEventTrackingRunLoopMode];
  [menu popUpMenuPositioningItem:parent atLocation:NSMakePoint(350, 350) inView:nil];
  [timer invalidate];
  parent.submenu.delegate = nil;
  if (!probe.opened) std::fprintf(stderr, "Submenu popup probe: %lu timer ticks\n", (unsigned long)ticks);
  return probe.opened;
}

static NSMenu *makeMenu(id target) {
  return electrobunCreateMenuFromConfig(@[
    @{@"label": @"Parent", @"enabled": @YES, @"action": @"must-not-fire", @"role": @"quit", @"accelerator": @"Cmd+P",
      @"submenu": @[
        @{@"label": @"Child", @"enabled": @YES, @"action": @"child", @"accelerator": @"Cmd+Shift+K"},
        @{@"label": @"Nested", @"enabled": @YES, @"action": @"must-not-fire-either", @"submenu": @[
          @{@"label": @"Deep child", @"enabled": @YES, @"action": @"deep"}]}]},
    @{@"label": @"Empty parent", @"enabled": @YES, @"submenu": @[]},
    @{@"label": @"Copy", @"enabled": @YES, @"role": @"copy"},
    @{@"type": @"divider"},
    @{@"label": @"Disabled", @"enabled": @NO, @"checked": @YES, @"hidden": @YES, @"tooltip": @"Help", @"action": @"disabled"}
  ], target, @{@"quit": @"terminate:", @"copy": @"copy:"});
}

static NSData *renderDock(NSView *view) {
  NSBitmapImageRep *bitmap = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
  [view cacheDisplayInRect:view.bounds toBitmapImageRep:bitmap];
  return [NSData dataWithBytes:bitmap.bitmapData length:bitmap.bytesPerRow * bitmap.pixelsHigh];
}

int main() {
  @autoreleasepool {
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    CHECK(electrobunSetAppAppearance(app, 1) && [app.appearance.name isEqual:NSAppearanceNameAqua], "light chrome");
    CHECK(electrobunSetAppAppearance(app, 2) && [app.appearance.name isEqual:NSAppearanceNameDarkAqua], "dark chrome");
    CHECK(!electrobunSetAppAppearance(app, 3), "reject invalid appearance");
    CHECK(electrobunSetAppAppearance(app, 0) && !app.appearance, "restore system chrome");
    AttentionProbe *attention = [AttentionProbe new];
    CHECK(electrobunRequestAttention((NSApplication *)attention, false) == 42 && attention.kind == NSInformationalRequest, "informational attention");
    CHECK(electrobunRequestAttention((NSApplication *)attention, true) == 42 && attention.kind == NSCriticalRequest, "critical attention");
    attention.isActive = YES;
    CHECK(electrobunRequestAttention((NSApplication *)attention, true) == -1, "no bounce in foreground");
    MenuActionProbe *target = [[MenuActionProbe alloc] init];
    NSMenu *menu = makeMenu(target);
    NSMenuItem *parent = [menu itemAtIndex:0];
    CHECK(parent.hasSubmenu && parent.enabled, "submenu parent is enabled and has submenu");
    CHECK(parent.action == @selector(submenuAction:) && parent.target == parent.submenu && parent.representedObject == nil, "submenu parent uses AppKit routing instead of an application command");
    CHECK(parent.keyEquivalent.length == 0, "submenu parent does not steal a command accelerator");
    NSMenuItem *child = [parent.submenu itemAtIndex:0];
    CHECK(child.target == target && child.action == @selector(menuItemClicked:), "leaf retains command routing");
    CHECK([child.keyEquivalent isEqualToString:@"k"] && child.keyEquivalentModifierMask == (NSEventModifierFlagCommand | NSEventModifierFlagShift), "leaf accelerator preserved");
    [parent.submenu performActionForItemAtIndex:0];
    [parent.submenu performActionForItemAtIndex:0];
    CHECK(target.clicks == 2 && [target.lastAction isEqualToString:@"child"], "repeat leaf actions dispatch");
    NSMenuItem *nested = [parent.submenu itemAtIndex:1];
    CHECK(nested.action == @selector(submenuAction:) && nested.target == nested.submenu, "nested parent uses AppKit routing");
    [nested.submenu performActionForItemAtIndex:0];
    CHECK(target.clicks == 3 && [target.lastAction isEqualToString:@"deep"], "nested leaf dispatches");
    CHECK([menu itemAtIndex:1].hasSubmenu && [menu itemAtIndex:1].action == @selector(submenuAction:), "empty submenu is a native container");
    NSMenuItem *copy = [menu itemAtIndex:2];
    CHECK(copy.action == @selector(copy:) && copy.target == nil && [copy.keyEquivalent isEqualToString:@"c"], "role uses responder chain and standard shortcut");
    CHECK([menu itemAtIndex:3].separatorItem, "divider remains a separator");
    NSMenuItem *disabled = [menu itemAtIndex:4];
    CHECK(!disabled.enabled && disabled.hidden && disabled.state == NSControlStateValueOn && [disabled.toolTip isEqualToString:@"Help"], "menu state survives serialization");
    CHECK(openSubmenuThroughAppKit(menu), "AppKit opens submenu through normal menu tracking");
    CHECK(target.clicks == 3, "opening the submenu never dispatches a parent command");

    electrobunSetDockMenu(app, menu, target);
    CHECK(electrobunDockMenu(app) == menu, "Dock menu is returned to app delegate");
    __weak MenuActionProbe *retainedTarget;
    NSMenu *oldMenu;
    @autoreleasepool {
      MenuActionProbe *oldTarget = [[MenuActionProbe alloc] init];
      retainedTarget = oldTarget;
      oldMenu = makeMenu(oldTarget);
      electrobunSetDockMenu(app, oldMenu, oldTarget);
    }
    CHECK(retainedTarget != nil, "menu retains its action target");
    electrobunSetDockMenu(app, menu, target);
    CHECK(retainedTarget != nil, "replacing Dock menu preserves a still-tracked old target");
    oldMenu = nil;
    CHECK(retainedTarget == nil, "old target releases with its menu");
    electrobunSetDockMenu(app, nil, nil);
    CHECK(electrobunDockMenu(app) == nil, "clearing removes custom Dock items");

    NSDockTile *tile = app.dockTile;
    NSString *initialBadge = tile.badgeLabel;
    NSView *initialContent = tile.contentView;
    electrobunSetDockBadge(app, @"12 🐇");
    CHECK([tile.badgeLabel isEqualToString:@"12 🐇"], "Unicode Dock badge round-trips");
    electrobunSetDockBadge(app, @"");
    CHECK(tile.badgeLabel.length == 0, "empty badge clears");
    CHECK(!electrobunSetDockProgress(app, std::numeric_limits<double>::quiet_NaN()), "NaN progress rejected");
    CHECK(!electrobunSetDockProgress(app, 1.1) && !electrobunSetDockProgress(app, -0.1), "out-of-range progress rejected");
    electrobunSetDockBadge(app, @"3");
    CHECK(electrobunSetDockProgress(app, 0), "zero progress accepted");
    NSView *progressContent = tile.contentView;
    CHECK(progressContent != nil && progressContent != initialContent, "progress installs overlay content");
    CHECK(progressContent.autoresizingMask == (NSViewWidthSizable | NSViewHeightSizable), "Dock overlay root resizes with the tile");
    [progressContent setFrameSize:NSMakeSize(64, 64)];
    for (NSView *childView in progressContent.subviews) {
      CHECK(NSEqualRects(childView.frame, progressContent.bounds), "icon and progress follow resized Dock content");
    }
    NSData *emptyProgress = renderDock(progressContent);
    CHECK(electrobunSetDockProgress(app, 1), "complete progress accepted");
    CHECK(tile.contentView == progressContent, "updates reuse the progress view");
    NSData *fullProgress = renderDock(progressContent);
    CHECK(![emptyProgress isEqualToData:fullProgress], "progress changes actual rendered pixels after resizing");
    CHECK([tile.badgeLabel isEqualToString:@"3"], "progress redraw preserves the native badge label");
    electrobunSetDockBadge(app, @"");
    CHECK(tile.contentView == progressContent, "clearing the badge preserves progress content");
    electrobunSetDockBadge(app, @"3");
    CHECK(electrobunSetDockProgress(app, -1), "clear progress accepted");
    CHECK(tile.contentView == initialContent && [tile.badgeLabel isEqualToString:@"3"], "clear restores original Dock content and preserves the badge");
    CHECK(electrobunSetDockProgress(app, -1), "repeated clear is safe");

    NSView *custom = [[NSView alloc] initWithFrame:NSMakeRect(3, 4, 91, 92)];
    custom.autoresizingMask = NSViewNotSizable;
    tile.contentView = custom;
    NSRect priorFrame = custom.frame;
    CHECK(electrobunSetDockProgress(app, 0.25), "progress can wrap custom content");
    CHECK(custom.superview == tile.contentView, "existing custom content remains visible under overlay");
    [tile.contentView setFrameSize:NSMakeSize(48, 48)];
    CHECK(NSEqualRects(custom.frame, tile.contentView.bounds), "custom content follows resized overlay");
    electrobunSetDockProgress(app, -1);
    CHECK(tile.contentView == custom && NSEqualRects(custom.frame, priorFrame) && custom.autoresizingMask == NSViewNotSizable, "custom content and geometry restored");
    electrobunSetDockProgress(app, 0.25);
    NSView *externalContainer = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 128, 128)];
    [externalContainer addSubview:custom];
    tile.contentView = externalContainer;
    NSRect externalFrame = NSMakeRect(7, 8, 45, 46);
    custom.frame = externalFrame;
    custom.autoresizingMask = NSViewWidthSizable;
    electrobunSetDockProgress(app, -1);
    CHECK(custom.superview == externalContainer && NSEqualRects(custom.frame, externalFrame) && custom.autoresizingMask == NSViewWidthSizable, "clear preserves externally reparented content and its new geometry");
    tile.contentView = custom;
    electrobunSetDockProgress(app, 0.75);
    NSView *external = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 128, 128)];
    tile.contentView = external;
    electrobunSetDockProgress(app, -1);
    CHECK(tile.contentView == external, "clear preserves a newer external content view");
    electrobunSetDockProgress(app, 0.5);
    NSView *replacement = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 128, 128)];
    tile.contentView = replacement;
    electrobunSetDockProgress(app, 0.75);
    CHECK(replacement.superview == tile.contentView, "updating after external replacement wraps the latest content");
    electrobunSetDockProgress(app, -1);
    CHECK(tile.contentView == replacement, "latest external content restored after update");
    tile.contentView = initialContent;
    electrobunSetDockProgress(app, 0.5);
    electrobunSetDockMenu(app, menu, target);
    electrobunSetDockBadge(app, @"1");
    electrobunResetDock(app);
    CHECK(tile.contentView == initialContent && electrobunDockMenu(app) == nil && electrobunDockState(app, NO) == nil, "shutdown releases Dock state and restores content");
    CHECK((initialBadge == nil && tile.badgeLabel == nil) || [initialBadge isEqualToString:tile.badgeLabel], "shutdown restores previous badge");
    electrobunResetDock(app);
    std::printf("macOS menu and Dock tests: %s\n", failures ? "FAILED" : "passed");
  }
  return failures ? 1 : 0;
}
