#pragma once

#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <UserNotifications/UserNotifications.h>

// Keep the system boundary injectable so authorization, delivery ordering and
// delegate behavior are exercised without changing the user's permissions.
@protocol ElectrobunNotificationCenter <NSObject>
@property(nonatomic, weak) id<UNUserNotificationCenterDelegate> delegate;
- (void)requestAuthorizationWithOptions:(UNAuthorizationOptions)options
                     completionHandler:(void (^)(BOOL, NSError *))completion;
- (void)getNotificationCategoriesWithCompletionHandler:(void (^)(NSSet<UNNotificationCategory *> *))completion;
- (void)setNotificationCategories:(NSSet<UNNotificationCategory *> *)categories;
- (void)getPendingNotificationRequestsWithCompletionHandler:(void (^)(NSArray<UNNotificationRequest *> *))completion;
- (void)getDeliveredNotificationsWithCompletionHandler:(void (^)(NSArray<UNNotification *> *))completion;
- (void)addNotificationRequest:(UNNotificationRequest *)request
        withCompletionHandler:(void (^)(NSError *))completion;
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@protocol ElectrobunLegacyNotificationCenter <NSObject>
@property(nonatomic, weak) id<NSUserNotificationCenterDelegate> delegate;
- (void)deliverNotification:(NSUserNotification *)notification;
@end

static NSString *const ElectrobunNotificationMetadataKey = @"electrobunNotification";
static NSString *const ElectrobunNotificationForegroundKey = @"electrobunShowWhenFocused";

static void ElectrobunNotificationOnMain(void (^block)(void)) {
  if ([NSThread isMainThread]) block();
  else dispatch_async(dispatch_get_main_queue(), block);
}

static NSString *const ElectrobunCategoryPrefix = @"electrobun.actions.";

static UNNotificationCategory *ElectrobunCategory(NSArray *buttons) {
  NSMutableArray *actions = [NSMutableArray array];
  NSMutableSet *ids = [NSMutableSet set];
  NSMutableArray *signature = [NSMutableArray array];
  for (NSDictionary *button in buttons) {
    if (![button isKindOfClass:NSDictionary.class]) return nil;
    NSString *identifier = button[@"id"], *title = button[@"title"];
    if (![identifier isKindOfClass:NSString.class] || !identifier.length ||
        [identifier lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 256 ||
        [identifier isEqual:@"default"] || [identifier isEqual:UNNotificationDefaultActionIdentifier] ||
        [identifier isEqual:UNNotificationDismissActionIdentifier] || [ids containsObject:identifier] ||
        ![title isKindOfClass:NSString.class] || !title.length) return nil;
    [ids addObject:identifier];
    [signature addObject:@[identifier, title]];
    [actions addObject:[UNNotificationAction actionWithIdentifier:identifier title:title options:0]];
  }
  NSData *json = [NSJSONSerialization dataWithJSONObject:signature options:0 error:nil];
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(json.bytes, (CC_LONG)json.length, digest);
  NSString *key = [[NSData dataWithBytes:digest length:sizeof digest] base64EncodedStringWithOptions:0];
  return [UNNotificationCategory categoryWithIdentifier:[ElectrobunCategoryPrefix stringByAppendingString:key]
                                               actions:actions intentIdentifiers:@[] options:0];
}

@interface ElectrobunNotificationController : NSObject
    <UNUserNotificationCenterDelegate, NSUserNotificationCenterDelegate>
@property(nonatomic, copy) void (^eventHandler)(NSString *);
- (instancetype)initWithCenter:(id<ElectrobunNotificationCenter>)center
                  legacyCenter:(id<ElectrobunLegacyNotificationCenter>)legacyCenter;
- (BOOL)submit:(NSDictionary *)options;
- (void)shutdown;
@end

@implementation ElectrobunNotificationController {
  id<ElectrobunNotificationCenter> _center;
  id<ElectrobunLegacyNotificationCenter> _legacyCenter;
  NSMutableArray<UNNotificationRequest *> *_pending;
  NSMutableDictionary<NSString *, UNNotificationCategory *> *_categories;
  NSCountedSet *_inFlight;
  NSMutableArray<UNNotificationRequest *> *_authorized;
  BOOL _registering;
  BOOL _requestingAuthorization;
  BOOL _stopped;
}

- (instancetype)initWithCenter:(id<ElectrobunNotificationCenter>)center
                  legacyCenter:(id<ElectrobunLegacyNotificationCenter>)legacyCenter {
  if ((self = [super init])) {
    _center = center;
    _legacyCenter = legacyCenter;
    _pending = [NSMutableArray array];
    _authorized = [NSMutableArray array];
    _categories = [NSMutableDictionary dictionary];
    _inFlight = [NSCountedSet new];
    _center.delegate = self;
    _legacyCenter.delegate = self;
  }
  return self;
}

- (BOOL)submit:(NSDictionary *)options {
  NSAssert([NSThread isMainThread], @"Notification state belongs to the UI thread");
  if (_stopped || ![options isKindOfClass:[NSDictionary class]]) return NO;
  for (NSString *key in @[@"title", @"id"]) {
    if (![options[key] isKindOfClass:[NSString class]]) return NO;
  }
  if ([options[@"id"] length] == 0 || [options[@"id"] lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 256) return NO;
  for (NSString *key in @[@"body", @"subtitle"]) {
    if (options[key] && ![options[key] isKindOfClass:[NSString class]]) return NO;
  }
  for (NSString *key in @[@"silent", @"showWhenFocused"]) {
    if (options[key] && ![options[key] isKindOfClass:[NSNumber class]]) return NO;
  }
  NSMutableDictionary *metadata = [@{@"id": options[@"id"]} mutableCopy];
  if (options[@"data"]) metadata[@"data"] = options[@"data"];
  if (![NSJSONSerialization isValidJSONObject:metadata]) return NO;
  NSData *metadataData = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:nil];
  if (!metadataData || metadataData.length > 64 * 1024) return NO;
  // A string is a property-list value even when the application's JSON data
  // contains nulls. Storing arbitrary JSON directly in userInfo is not safe.
  NSString *metadataJSON = [[NSString alloc] initWithData:metadataData encoding:NSUTF8StringEncoding];
  UNMutableNotificationContent *content = [UNMutableNotificationContent new];
  content.title = options[@"title"];
  content.body = options[@"body"] ?: @"";
  content.subtitle = options[@"subtitle"] ?: @"";
  if (![options[@"silent"] boolValue]) content.sound = UNNotificationSound.defaultSound;
  content.userInfo = @{
    ElectrobunNotificationMetadataKey: metadataJSON,
    ElectrobunNotificationForegroundKey: options[@"showWhenFocused"] ?: @YES,
  };
  NSArray *buttons = options[@"actions"];
  if (buttons && (![buttons isKindOfClass:NSArray.class] || buttons.count > 4)) return NO;
  UNNotificationCategory *category = buttons.count ? ElectrobunCategory(buttons) : nil;
  if (buttons.count && !category) return NO;
  if (_center && category) content.categoryIdentifier = category.identifier;
  UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:options[@"id"]
                                                                     content:content trigger:nil];
  if (!_center) {
    if (!_legacyCenter) return NO;
    [self deliverLegacy:request];
    return YES;
  }
  if (_pending.count + _authorized.count >= 1024) return NO;
  if (category) _categories[category.identifier] = category;
  [_pending addObject:request];
  if (_requestingAuthorization) return YES;
  _requestingAuthorization = YES;
  __weak ElectrobunNotificationController *weakSelf = self;
  [_center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                        completionHandler:^(BOOL granted, NSError *error) {
    ElectrobunNotificationOnMain(^{
      ElectrobunNotificationController *controller = weakSelf;
      if (!controller || controller->_stopped) return;
      controller->_requestingAuthorization = NO;
      NSArray<UNNotificationRequest *> *requests = [controller->_pending copy];
      [controller->_pending removeAllObjects];
      // Denial is final. A legacy fallback must never bypass user consent.
      if (!granted || error) {
        [controller discardUnusedCategories];
        if (error) NSLog(@"[Electrobun notifications] Authorization failed: %@", error);
        return;
      }
      [controller->_authorized addObjectsFromArray:requests];
      [controller flushAuthorized];
    });
  }];
  return YES;
}

- (void)discardUnusedCategories {
  NSMutableSet *unused = [NSMutableSet setWithArray:_categories.allKeys];
  for (UNNotificationRequest *request in _pending) [unused removeObject:request.content.categoryIdentifier];
  for (UNNotificationRequest *request in _authorized) [unused removeObject:request.content.categoryIdentifier];
  [unused minusSet:_inFlight];
  [_categories removeObjectsForKeys:unused.allObjects];
}

- (void)deliverAuthorized {
  NSArray *requests = [_authorized copy];
  [_authorized removeAllObjects];
  for (UNNotificationRequest *request in requests) {
    if (request.content.categoryIdentifier.length) [_inFlight addObject:request.content.categoryIdentifier];
  }
  for (UNNotificationRequest *request in requests) {
    NSString *key = request.content.categoryIdentifier;
    __weak ElectrobunNotificationController *weakSelf = self;
    [_center addNotificationRequest:request withCompletionHandler:^(NSError *error) {
      if (error) NSLog(@"[Electrobun notifications] Delivery failed: %@", error);
      if (key.length) ElectrobunNotificationOnMain(^{
        ElectrobunNotificationController *controller = weakSelf;
        if (controller) {
          [controller->_inFlight removeObject:key];
          if (![controller->_inFlight containsObject:key]) [controller discardUnusedCategories];
        }
      });
    }];
  }
}

- (void)flushAuthorized {
  if (_registering) return;
  BOOL needsCategories = NO;
  for (UNNotificationRequest *request in _authorized) {
    if (request.content.categoryIdentifier.length) { needsCategories = YES; break; }
  }
  if (!needsCategories) { [self deliverAuthorized]; return; }

  // setNotificationCategories replaces the entire registry. Serialize snapshots,
  // pin unfinished adds before querying pending then delivered, and merge any
  // newly authorized requests into this batch before publishing the registry.
  _registering = YES;
  NSMutableDictionary *registry = [NSMutableDictionary dictionary];
  for (NSString *key in _inFlight) registry[key] = _categories[key];
  NSMutableSet *live = [NSMutableSet set];
  id<ElectrobunNotificationCenter> center = _center;
  __weak ElectrobunNotificationController *weakSelf = self;
  [center getNotificationCategoriesWithCompletionHandler:^(NSSet<UNNotificationCategory *> *existing) {
    [center getPendingNotificationRequestsWithCompletionHandler:^(NSArray<UNNotificationRequest *> *pending) {
      for (UNNotificationRequest *request in pending) [live addObject:request.content.categoryIdentifier];
      [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
        for (UNNotification *item in delivered) [live addObject:item.request.content.categoryIdentifier];
        ElectrobunNotificationOnMain(^{
          ElectrobunNotificationController *controller = weakSelf;
          if (!controller || controller->_stopped) return;
          for (UNNotificationCategory *category in existing) {
            if (![category.identifier hasPrefix:ElectrobunCategoryPrefix] || [live containsObject:category.identifier])
              registry[category.identifier] = category;
          }
          for (UNNotificationRequest *request in controller->_authorized) {
            NSString *key = request.content.categoryIdentifier;
            if (key.length) registry[key] = controller->_categories[key];
          }
          [center setNotificationCategories:[NSSet setWithArray:registry.allValues]];
          controller->_registering = NO;
          [controller deliverAuthorized];
        });
      }];
    }];
  }];
}

- (void)deliverLegacy:(UNNotificationRequest *)request {
  NSUserNotification *notification = [NSUserNotification new];
  notification.identifier = request.identifier;
  notification.title = request.content.title;
  notification.subtitle = request.content.subtitle;
  notification.informativeText = request.content.body;
  notification.soundName = request.content.sound ? NSUserNotificationDefaultSoundName : nil;
  notification.userInfo = request.content.userInfo;
  [_legacyCenter deliverNotification:notification];
}

- (void)emitResponseWithUserInfo:(NSDictionary *)userInfo action:(NSString *)action {
  NSString *rawMetadata = userInfo[ElectrobunNotificationMetadataKey];
  if (![rawMetadata isKindOfClass:[NSString class]]) return;
  NSData *data = [rawMetadata dataUsingEncoding:NSUTF8StringEncoding];
  if (data.length > 64 * 1024) return;
  id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![decoded isKindOfClass:[NSDictionary class]] || ![decoded[@"id"] isKindOfClass:[NSString class]]) return;
  NSMutableDictionary *event = [decoded mutableCopy];
  event[@"actionIdentifier"] = action;
  NSData *eventData = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
  NSString *eventJSON = [[NSString alloc] initWithData:eventData encoding:NSUTF8StringEncoding];
  ElectrobunNotificationOnMain(^{
    if (!self->_stopped && self.eventHandler) self.eventHandler(eventJSON);
  });
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
      willPresentNotification:(UNNotification *)notification
        withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
  UNNotificationContent *content = notification.request.content;
  UNNotificationPresentationOptions options = 0;
  if ([content.userInfo[ElectrobunNotificationForegroundKey] boolValue]) {
    options = UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList;
    if (content.sound) options |= UNNotificationPresentationOptionSound;
  }
  completionHandler(options);
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
 didReceiveNotificationResponse:(UNNotificationResponse *)response
        withCompletionHandler:(void (^)(void))completionHandler {
  NSString *action = response.actionIdentifier;
  if (![action isEqualToString:UNNotificationDismissActionIdentifier]) {
    [self emitResponseWithUserInfo:response.notification.request.content.userInfo
                           action:[action isEqualToString:UNNotificationDefaultActionIdentifier] ? @"default" : action];
  }
  completionHandler();
}

- (BOOL)userNotificationCenter:(NSUserNotificationCenter *)center
    shouldPresentNotification:(NSUserNotification *)notification {
  return [notification.userInfo[ElectrobunNotificationForegroundKey] boolValue];
}

- (void)userNotificationCenter:(NSUserNotificationCenter *)center
      didActivateNotification:(NSUserNotification *)notification {
  if (notification.activationType != NSUserNotificationActivationTypeNone) {
    [self emitResponseWithUserInfo:notification.userInfo action:@"default"];
  }
}

- (void)shutdown {
  NSAssert([NSThread isMainThread], @"Notification state belongs to the UI thread");
  _stopped = YES;
  self.eventHandler = nil;
  [_authorized removeAllObjects];
  [_categories removeAllObjects];
  [_pending removeAllObjects];
  if (_center.delegate == self) _center.delegate = nil;
  if (_legacyCenter.delegate == self) _legacyCenter.delegate = nil;
}
@end
#pragma clang diagnostic pop
