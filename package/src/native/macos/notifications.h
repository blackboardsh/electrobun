#pragma once

#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>

// Keep the system boundary injectable so authorization, delivery ordering and
// delegate behavior are exercised without changing the user's permissions.
@protocol ElectrobunNotificationCenter <NSObject>
@property(nonatomic, weak) id<UNUserNotificationCenterDelegate> delegate;
- (void)requestAuthorizationWithOptions:(UNAuthorizationOptions)options
                     completionHandler:(void (^)(BOOL, NSError *))completion;
- (void)addNotificationRequest:(UNNotificationRequest *)request
        withCompletionHandler:(void (^)(NSError *))completion;
- (void)getDeliveredNotificationsWithCompletionHandler:(void (^)(NSArray<UNNotification *> *))completion;
- (void)getNotificationCategoriesWithCompletionHandler:(void (^)(NSSet<UNNotificationCategory *> *))completion;
- (void)setNotificationCategories:(NSSet<UNNotificationCategory *> *)categories;
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@protocol ElectrobunLegacyNotificationCenter <NSObject>
@property(nonatomic, weak) id<NSUserNotificationCenterDelegate> delegate;
- (void)deliverNotification:(NSUserNotification *)notification;
@end

static NSString *const ElectrobunNotificationMetadataKey = @"electrobunNotification";
static NSString *const ElectrobunNotificationForegroundKey = @"electrobunShowWhenFocused";
static NSString *const ElectrobunNotificationCategoryPrefix = @"electrobunNotification.";

static void ElectrobunNotificationOnMain(void (^block)(void)) {
  if ([NSThread isMainThread]) block();
  else dispatch_async(dispatch_get_main_queue(), block);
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
  NSMutableDictionary<NSString *, UNNotificationCategory *> *_pendingCategories;
  BOOL _requestingAuthorization;
  BOOL _stopped;
}

- (instancetype)initWithCenter:(id<ElectrobunNotificationCenter>)center
                  legacyCenter:(id<ElectrobunLegacyNotificationCenter>)legacyCenter {
  if ((self = [super init])) {
    _center = center;
    _legacyCenter = legacyCenter;
    _pending = [NSMutableArray array];
    _pendingCategories = [NSMutableDictionary dictionary];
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
  NSArray<UNNotificationAction *> *actions = [self parseActions:options[@"actions"]];
  if (!actions) return NO;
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
  if (actions.count) {
    content.categoryIdentifier = [ElectrobunNotificationCategoryPrefix stringByAppendingString:options[@"id"]];
  }
  UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:options[@"id"]
                                                                     content:content trigger:nil];
  if (!_center) {
    if (!_legacyCenter) return NO;
    if (actions.count) NSLog(@"[Electrobun notifications] Actions require an app with a bundle identifier");
    [self deliverLegacy:request];
    return YES;
  }
  if (_pending.count >= 1024) return NO;
  [_pending addObject:request];
  if (actions.count) {
    _pendingCategories[content.categoryIdentifier] =
        [UNNotificationCategory categoryWithIdentifier:content.categoryIdentifier actions:actions
                                     intentIdentifiers:@[] options:UNNotificationCategoryOptionNone];
  }
  if (_requestingAuthorization) return YES;
  _requestingAuthorization = YES;
  __weak ElectrobunNotificationController *weakSelf = self;
  [_center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                        completionHandler:^(BOOL granted, NSError *error) {
    ElectrobunNotificationOnMain(^{
      ElectrobunNotificationController *controller = weakSelf;
      if (!controller || controller->_stopped) return;
      // Denial is final. A legacy fallback must never bypass user consent.
      if (!granted || error) {
        if (error) NSLog(@"[Electrobun notifications] Authorization failed: %@", error);
        controller->_requestingAuthorization = NO;
        [controller->_pending removeAllObjects];
        [controller->_pendingCategories removeAllObjects];
        return;
      }
      if (controller->_pendingCategories.count) [controller registerCategoriesAndDeliver];
      else [controller deliverPending];
    });
  }];
  return YES;
}

// Returns nil when the actions are invalid and an empty array when there are none.
- (NSArray<UNNotificationAction *> *)parseActions:(id)value {
  if (value && ![value isKindOfClass:[NSArray class]]) return nil;
  NSMutableArray<UNNotificationAction *> *actions = [NSMutableArray array];
  NSMutableSet<NSString *> *ids = [NSMutableSet setWithObject:@"default"];
  for (NSDictionary *action in value) {
    if (![action isKindOfClass:[NSDictionary class]]) return nil;
    NSString *identifier = action[@"id"], *title = action[@"title"];
    if (![identifier isKindOfClass:[NSString class]] || ![title isKindOfClass:[NSString class]]) return nil;
    if (!identifier.length || [identifier lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 256) return nil;
    if (!title.length || [ids containsObject:identifier]) return nil;
    [ids addObject:identifier];
    [actions addObject:[UNNotificationAction actionWithIdentifier:identifier title:title
                                                          options:UNNotificationActionOptionNone]];
  }
  return actions;
}

// Setting categories replaces the whole set, which outlives this process. Keep
// those still used by delivered notifications and drop the rest of our own.
// Submissions made meanwhile stay pending, so they are delivered in order.
- (void)registerCategoriesAndDeliver {
  id<ElectrobunNotificationCenter> center = _center;
  __weak ElectrobunNotificationController *weakSelf = self;
  [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
    NSArray *used = [delivered valueForKeyPath:@"request.content.categoryIdentifier"];
    [center getNotificationCategoriesWithCompletionHandler:^(NSSet<UNNotificationCategory *> *existing) {
      ElectrobunNotificationOnMain(^{
        ElectrobunNotificationController *controller = weakSelf;
        if (!controller || controller->_stopped) return;
        NSMutableSet *categories = [NSMutableSet setWithArray:controller->_pendingCategories.allValues];
        for (UNNotificationCategory *category in existing) {
          NSString *identifier = category.identifier;
          if (controller->_pendingCategories[identifier]) continue;
          if (![identifier hasPrefix:ElectrobunNotificationCategoryPrefix] || [used containsObject:identifier]) {
            [categories addObject:category];
          }
        }
        [center setNotificationCategories:categories];
        [controller deliverPending];
      });
    }];
  }];
}

- (void)deliverPending {
  _requestingAuthorization = NO;
  NSArray<UNNotificationRequest *> *requests = [_pending copy];
  [_pending removeAllObjects];
  [_pendingCategories removeAllObjects];
  for (UNNotificationRequest *request in requests) {
    [_center addNotificationRequest:request withCompletionHandler:^(NSError *error) {
      if (error) NSLog(@"[Electrobun notifications] Delivery failed: %@", error);
    }];
  }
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
  [_pending removeAllObjects];
  [_pendingCategories removeAllObjects];
  if (_center.delegate == self) _center.delegate = nil;
  if (_legacyCenter.delegate == self) _legacyCenter.delegate = nil;
}
@end
#pragma clang diagnostic pop
