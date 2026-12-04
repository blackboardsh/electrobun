// Passive native measurements for the packaged display-transition regression.
// This fixture observes the app's actual NSWindow; it never changes geometry.

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

@protocol EBGeometryNativeView <NSObject>
- (NSView *)nsView;
- (BOOL)mirrorModeEnabled;
@end

static NSDictionary *EBRect(NSRect rect) {
  return @{@"x": @(rect.origin.x), @"y": @(rect.origin.y),
           @"width": @(rect.size.width), @"height": @(rect.size.height)};
}

static NSDictionary *EBWindowState(NSWindow *window) {
  NSScreen *screen = window.screen;
  CGDirectDisplayID screenID = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
  return @{
    @"windowNumber": @(window.windowNumber),
    @"windowClass": NSStringFromClass(window.class),
    @"key": @(window.keyWindow), @"main": @(window.mainWindow),
    @"visible": @(window.visible), @"miniaturized": @(window.miniaturized),
    @"canBecomeKey": @(window.canBecomeKeyWindow),
    @"canBecomeMain": @(window.canBecomeMainWindow),
    @"appActive": @(NSApp.active),
    @"appKeyWindowNumber": @(NSApp.keyWindow.windowNumber),
    @"appMainWindowNumber": @(NSApp.mainWindow.windowNumber),
    @"windowFrame": EBRect(window.frame),
    @"contentBounds": EBRect(window.contentView.bounds),
    @"screenID": screen.deviceDescription[@"NSScreenNumber"] ?: @0,
    @"screenName": screen.localizedName ?: @"",
    @"screenFrame": EBRect(screen.frame),
    @"screenVisibleFrame": EBRect(screen.visibleFrame),
    // Sample WindowServer geometry alongside AppKit, rather than comparing a
    // later app state with the display host's earlier readiness snapshot.
    @"screenCGBounds": EBRect(NSRectFromCGRect(CGDisplayBounds(screenID))),
    @"primaryCGBounds": EBRect(NSRectFromCGRect(CGDisplayBounds(CGMainDisplayID()))),
    @"backingScaleFactor": @(window.backingScaleFactor)
  };
}

@interface EBGeometryObserver : NSObject
@property(nonatomic, weak) NSWindow *window;
@property(nonatomic, strong) NSMutableArray<id> *tokens;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *events;
@property(nonatomic, assign) NSUInteger screenChanges;
@property(nonatomic, assign) NSUInteger backingChanges;
@property(nonatomic, assign) NSUInteger resizes;
@property(nonatomic, assign) NSUInteger sequence;
- (instancetype)initWithWindow:(NSWindow *)window;
- (void)record:(NSString *)kind;
- (void)detach;
@end

@implementation EBGeometryObserver
- (instancetype)initWithWindow:(NSWindow *)window {
  self = [super init];
  if (!self) return nil;
  self.window = window;
  self.tokens = [NSMutableArray array];
  self.events = [NSMutableArray array];
  __weak EBGeometryObserver *weakSelf = self;
  NSArray<NSNotificationName> *names = @[
    NSWindowDidChangeScreenNotification,
    NSWindowDidChangeBackingPropertiesNotification,
    NSWindowDidResizeNotification,
    NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification,
    NSWindowDidBecomeMainNotification, NSWindowDidResignMainNotification
  ];
  NSArray<NSString *> *kinds = @[@"screen", @"backing", @"resize",
    @"become-key", @"resign-key", @"become-main", @"resign-main"];
  for (NSUInteger i = 0; i < names.count; ++i) {
    NSString *kind = kinds[i];
    id token = [NSNotificationCenter.defaultCenter addObserverForName:names[i]
      object:window queue:nil usingBlock:^(NSNotification *notification) {
        (void)notification;
        [weakSelf record:kind];
      }];
    [self.tokens addObject:token];
  }
  for (NSNotificationName name in @[NSApplicationDidBecomeActiveNotification,
    NSApplicationDidResignActiveNotification]) {
    id token = [NSNotificationCenter.defaultCenter addObserverForName:name object:NSApp
      queue:nil usingBlock:^(NSNotification *notification) {
        [weakSelf record:[notification.name isEqualToString:NSApplicationDidBecomeActiveNotification]
          ? @"app-active" : @"app-inactive"];
      }];
    [self.tokens addObject:token];
  }
  id close = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification
    object:window queue:nil usingBlock:^(NSNotification *notification) {
      (void)notification;
      [weakSelf detach];
    }];
  [self.tokens addObject:close];
  return self;
}
- (void)record:(NSString *)kind {
  NSWindow *window = self.window;
  if (!window) return;
  if ([kind isEqualToString:@"screen"]) self.screenChanges++;
  if ([kind isEqualToString:@"backing"]) self.backingChanges++;
  if ([kind isEqualToString:@"resize"]) self.resizes++;
  NSMutableDictionary *event = [EBWindowState(window) mutableCopy];
  event[@"kind"] = kind;
  event[@"sequence"] = @(++self.sequence);
  event[@"timestamp"] = @(NSDate.date.timeIntervalSince1970);
  event[@"uptime"] = @(NSProcessInfo.processInfo.systemUptime);
  [self.events addObject:event];
  if (self.events.count > 256) [self.events removeObjectAtIndex:0];
}
- (void)detach {
  for (id token in self.tokens) [NSNotificationCenter.defaultCenter removeObserver:token];
  [self.tokens removeAllObjects];
}
- (void)dealloc {
  for (id token in _tokens) [NSNotificationCenter.defaultCenter removeObserver:token];
}
@end

static char EBGeometryObserverKey;
static NSData *EBGeometryLastJSON;

static EBGeometryObserver *EBObserverForWindow(NSWindow *window) {
  EBGeometryObserver *observer = objc_getAssociatedObject(window, &EBGeometryObserverKey);
  if (!observer) {
    observer = [[EBGeometryObserver alloc] initWithWindow:window];
    objc_setAssociatedObject(window, &EBGeometryObserverKey, observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  return observer;
}

static const char *EBGeometrySnapshot(void *windowPointer, void *abstractViewPointer, void *peerPointer) {
  __block NSString *jsonText = nil;
  void (^snapshot)(void) = ^{
    @autoreleasepool {
      @try {
        NSWindow *window = (__bridge NSWindow *)windowPointer;
        if (!window || ![window isKindOfClass:NSWindow.class]) {
          jsonText = @"{\"error\":\"Expected a live NSWindow pointer\"}";
          return;
        }
        EBGeometryObserver *observer = EBObserverForWindow(window);
        id abstractView = (__bridge id)abstractViewPointer;
        NSView *nativeView = nil;
        if (abstractView && [abstractView respondsToSelector:@selector(nsView)])
          nativeView = [(id<EBGeometryNativeView>)abstractView nsView];
        NSMutableDictionary *result = [EBWindowState(window) mutableCopy];
        result[@"timestamp"] = @(NSDate.date.timeIntervalSince1970);
        result[@"uptime"] = @(NSProcessInfo.processInfo.systemUptime);
        result[@"notifications"] = @{
          @"screen": @(observer.screenChanges),
          @"backing": @(observer.backingChanges),
          @"resize": @(observer.resizes)
        };
        result[@"events"] = [observer.events copy];
        result[@"eventCount"] = @(observer.sequence);
        result[@"eventLimit"] = @256;
        result[@"droppedEvents"] = @(observer.sequence - observer.events.count);
        // Capture both windows in the same existing main-queue snapshot. A
        // second synchronous FFI probe could itself alter activation ordering.
        NSWindow *peer = (__bridge NSWindow *)peerPointer;
        if (peer && [peer isKindOfClass:NSWindow.class]) {
          EBGeometryObserver *peerObserver = EBObserverForWindow(peer);
          NSMutableDictionary *peerState = [EBWindowState(peer) mutableCopy];
          peerState[@"timestamp"] = @(NSDate.date.timeIntervalSince1970);
          peerState[@"uptime"] = @(NSProcessInfo.processInfo.systemUptime);
          peerState[@"events"] = [peerObserver.events copy];
          peerState[@"eventCount"] = @(peerObserver.sequence);
          peerState[@"eventLimit"] = @256;
          peerState[@"droppedEvents"] = @(peerObserver.sequence - peerObserver.events.count);
          result[@"peer"] = peerState;
        }
        result[@"viewPresent"] = @(nativeView != nil);
        if ([abstractView respondsToSelector:@selector(mirrorModeEnabled)])
          result[@"mirrorModeEnabled"] = @([(id<EBGeometryNativeView>)abstractView mirrorModeEnabled]);
        if (nativeView) {
          result[@"viewClass"] = NSStringFromClass(nativeView.class);
          result[@"viewFrame"] = EBRect(nativeView.frame);
          result[@"viewBounds"] = EBRect(nativeView.bounds);
          result[@"viewBackingBounds"] = EBRect([nativeView convertRectToBacking:nativeView.bounds]);
          result[@"viewWindowMatches"] = @(nativeView.window == window);
          result[@"superviewIsContent"] = @(nativeView.superview == window.contentView);
          result[@"viewHidden"] = @(nativeView.hidden);
          CALayer *layer = nativeView.layer;
          if (layer) {
            result[@"layerClass"] = NSStringFromClass(layer.class);
            result[@"layerContentsScale"] = @(layer.contentsScale);
            result[@"layerBounds"] = EBRect(NSRectFromCGRect(layer.bounds));
            result[@"layerPosition"] = @{@"x": @(layer.position.x), @"y": @(layer.position.y)};
            if ([layer isKindOfClass:CAMetalLayer.class]) {
              CGSize size = ((CAMetalLayer *)layer).drawableSize;
              result[@"drawableSize"] = @{@"width": @(size.width), @"height": @(size.height)};
            }
          }
        }
        NSError *error = nil;
        NSData *json = [NSJSONSerialization dataWithJSONObject:result
          options:NSJSONWritingSortedKeys error:&error];
        jsonText = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]
                        : [NSString stringWithFormat:@"{\"error\":\"JSON serialization failed: %ld\"}", (long)error.code];
      } @catch (NSException *exception) {
        NSData *json = [NSJSONSerialization dataWithJSONObject:
          @{@"error": exception.reason ?: exception.name} options:0 error:nil];
        jsonText = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
      }
    }
  };
  if (NSThread.isMainThread) snapshot();
  else dispatch_sync(dispatch_get_main_queue(), snapshot);
  // Calls are serialized by the JS fixture. Retain only the latest JSON so the
  // returned UTF-8 pointer stays valid until the next call, with bounded memory.
  NSData *encoded = [(jsonText ?: @"{\"error\":\"No geometry snapshot\"}") dataUsingEncoding:NSUTF8StringEncoding];
  NSMutableData *terminated = [encoded mutableCopy];
  const char terminator = '\0';
  [terminated appendBytes:&terminator length:1];
  EBGeometryLastJSON = terminated;
  return (const char *)EBGeometryLastJSON.bytes;
}

__attribute__((visibility("default")))
const char *electrobunGeometrySnapshot(void *windowPointer, void *abstractViewPointer) {
  return EBGeometrySnapshot(windowPointer, abstractViewPointer, NULL);
}

__attribute__((visibility("default")))
const char *electrobunGeometrySnapshotWithPeer(void *windowPointer, void *abstractViewPointer, void *peerPointer) {
  return EBGeometrySnapshot(windowPointer, abstractViewPointer, peerPointer);
}
