#pragma once

#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#include <cmath>

// These helpers are only called on the AppKit thread. Keeping the state and
// drawing in one production header allows native tests without loading CEF.
@interface ElectrobunDockProgressBar : NSView
@property(nonatomic, assign) double progress;
@end

@implementation ElectrobunDockProgressBar
- (void)drawRect:(NSRect)dirtyRect {
  (void)dirtyRect;
  const NSRect bounds = self.bounds;
  const CGFloat inset = bounds.size.width * 0.12;
  const CGFloat height = fmax(6, bounds.size.height * 0.10);
  NSRect track = NSMakeRect(inset, bounds.size.height * 0.08,
                           fmax(0, bounds.size.width - 2 * inset), height);
  [[NSColor colorWithWhite:0 alpha:0.75] setFill];
  [[NSBezierPath bezierPathWithRoundedRect:track xRadius:height / 2 yRadius:height / 2] fill];
  NSRect fill = NSInsetRect(track, 2, 2);
  fill.size.width *= fmax(0, fmin(1, self.progress));
  if (fill.size.width > 0) {
    [[NSColor whiteColor] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:fill.size.height / 2 yRadius:fill.size.height / 2] fill];
  }
}
@end

@interface ElectrobunDockState : NSObject
@property(nonatomic, strong) NSMenu *menu;
@property(nonatomic, strong) NSView *previousContentView;
@property(nonatomic, assign) NSRect previousContentFrame;
@property(nonatomic, assign) NSAutoresizingMaskOptions previousContentMask;
@property(nonatomic, strong) NSView *progressContainer;
@property(nonatomic, strong) ElectrobunDockProgressBar *progressBar;
@property(nonatomic, assign) BOOL badgeChanged;
@property(nonatomic, copy) NSString *previousBadge;
@end

@implementation ElectrobunDockState
@end

static bool electrobunSetAppAppearance(NSApplication *app, uint32_t mode) {
  if (mode > 2) return false;
  NSAppearance *appearance = nil;
  if (mode) {
    appearance = [NSAppearance appearanceNamed:mode == 1 ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
    if (!appearance) return false;
  }
  app.appearance = appearance;
  return true;
}

static NSInteger electrobunRequestAttention(NSApplication *app, bool critical) {
  if (app.isActive) return -1;
  return [app requestUserAttention:critical ? NSCriticalRequest : NSInformationalRequest];
}

static char electrobunDockStateKey;
static char electrobunDockMenuTargetKey;

static ElectrobunDockState *electrobunDockState(NSApplication *app, BOOL create) {
  ElectrobunDockState *state = objc_getAssociatedObject(app, &electrobunDockStateKey);
  if (!state && create) {
    state = [[ElectrobunDockState alloc] init];
    objc_setAssociatedObject(app, &electrobunDockStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  return state;
}

static NSMenu *electrobunDockMenu(NSApplication *app) {
  return electrobunDockState(app, NO).menu;
}

static void electrobunSetDockMenu(NSApplication *app, NSMenu *menu, id target) {
  // AppKit can retain a menu while tracking it. Keep its target alive for the
  // same lifetime even when the application replaces its Dock menu.
  if (menu) objc_setAssociatedObject(menu, &electrobunDockMenuTargetKey, target,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  electrobunDockState(app, YES).menu = menu;
}

static void electrobunSetDockBadge(NSApplication *app, NSString *label) {
  ElectrobunDockState *state = electrobunDockState(app, YES);
  if (!state.badgeChanged) {
    state.previousBadge = app.dockTile.badgeLabel;
    state.badgeChanged = YES;
  }
  app.dockTile.badgeLabel = label;
  [app.dockTile display];
}

static bool electrobunSetDockProgress(NSApplication *app, double progress) {
  if (!std::isfinite(progress) || (progress != -1 && (progress < 0 || progress > 1))) return false;
  ElectrobunDockState *state = electrobunDockState(app, progress != -1);
  if (!state) return true;
  NSDockTile *tile = app.dockTile;
  if (progress == -1) {
    if (state.progressContainer) {
      // Native code may already have moved the saved view to a new owner.
      BOOL ownsPreviousContent = state.previousContentView.superview == state.progressContainer;
      if (ownsPreviousContent) {
        [state.previousContentView removeFromSuperview];
        state.previousContentView.frame = state.previousContentFrame;
        state.previousContentView.autoresizingMask = state.previousContentMask;
      }
      // Do not overwrite a different content view installed by application
      // code after the Electrobun progress overlay was created.
      if (tile.contentView == state.progressContainer) {
        tile.contentView = ownsPreviousContent ? state.previousContentView : nil;
      }
      state.previousContentView = nil;
      state.progressBar = nil;
      state.progressContainer = nil;
      [tile display];
    }
    return true;
  }

  if (state.progressContainer && tile.contentView != state.progressContainer) {
    // A native caller replaced the Dock content. Start a new overlay around
    // that content rather than silently updating a detached view.
    electrobunSetDockProgress(app, -1);
  }
  if (!state.progressContainer) {
    NSSize size = tile.size;
    if (size.width <= 0 || size.height <= 0) size = NSMakeSize(128, 128);
    NSRect frame = NSMakeRect(0, 0, size.width, size.height);
    NSView *container = [[NSView alloc] initWithFrame:frame];
    // NSDockTile requires its root content view to resize with the tile, not
    // only the image and progress bar beneath it.
    container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    state.previousContentView = tile.contentView;
    state.previousContentFrame = state.previousContentView.frame;
    state.previousContentMask = state.previousContentView.autoresizingMask;
    NSView *content = state.previousContentView;
    if (!content) {
      NSImageView *image = [[NSImageView alloc] initWithFrame:frame];
      image.image = app.applicationIconImage ?: [NSImage imageNamed:NSImageNameApplicationIcon];
      image.imageScaling = NSImageScaleProportionallyUpOrDown;
      content = image;
    }
    // NSDockTile detaches its previous content when replaced, so install the
    // container before reparenting the previous view beneath the overlay.
    tile.contentView = container;
    content.frame = frame;
    content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [container addSubview:content];
    ElectrobunDockProgressBar *bar = [[ElectrobunDockProgressBar alloc] initWithFrame:frame];
    bar.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [container addSubview:bar];
    state.progressContainer = container;
    state.progressBar = bar;
  }
  state.progressBar.progress = progress;
  state.progressBar.accessibilityLabel = [NSString stringWithFormat:@"Progress %.0f percent", progress * 100];
  state.progressBar.needsDisplay = YES;
  [tile display];
  return true;
}

static void electrobunResetDock(NSApplication *app) {
  ElectrobunDockState *state = electrobunDockState(app, NO);
  if (!state) return;
  electrobunSetDockProgress(app, -1);
  if (state.badgeChanged) app.dockTile.badgeLabel = state.previousBadge;
  state.menu = nil;
  objc_setAssociatedObject(app, &electrobunDockStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [app.dockTile display];
}
