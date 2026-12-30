#include "notifications.h"
#include <cstdio>
#include <cstdlib>

#define CHECK(value) do { if (!(value)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #value); abort(); } } while (0)

@interface TestNotificationCenter : NSObject <ElectrobunNotificationCenter>
@property(nonatomic, weak) id<UNUserNotificationCenterDelegate> delegate;
@property(nonatomic, copy) void (^authorization)(BOOL, NSError *);
@property(nonatomic) NSUInteger authorizationCount;
@property(nonatomic, strong) NSMutableArray<UNNotificationRequest *> *requests;
@property(nonatomic, copy) NSArray *delivered;
@property(nonatomic, copy) NSSet<UNNotificationCategory *> *categories;
@property(nonatomic, copy) void (^categoryQuery)(void);
@end
@implementation TestNotificationCenter
- (instancetype)init { if ((self = [super init])) _requests = [NSMutableArray array]; return self; }
- (void)requestAuthorizationWithOptions:(UNAuthorizationOptions)options completionHandler:(void (^)(BOOL, NSError *))completion {
  CHECK(options == (UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge));
  self.authorizationCount++;
  self.authorization = completion;
}
- (void)addNotificationRequest:(UNNotificationRequest *)request withCompletionHandler:(void (^)(NSError *))completion {
  CHECK([NSThread isMainThread]);
  [self.requests addObject:request];
  completion(nil);
}
- (void)getDeliveredNotificationsWithCompletionHandler:(void (^)(NSArray<UNNotification *> *))completion { completion(self.delivered ?: @[]); }
- (void)getNotificationCategoriesWithCompletionHandler:(void (^)(NSSet<UNNotificationCategory *> *))completion {
  NSSet<UNNotificationCategory *> *existing = self.categories ?: [NSSet set];
  self.categoryQuery = ^{ completion(existing); };
}
- (void)setNotificationCategories:(NSSet<UNNotificationCategory *> *)categories { _categories = [categories copy]; }
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@interface TestLegacyCenter : NSObject <ElectrobunLegacyNotificationCenter>
@property(nonatomic, weak) id<NSUserNotificationCenterDelegate> delegate;
@property(nonatomic, strong) NSMutableArray<NSUserNotification *> *requests;
@end
@implementation TestLegacyCenter
- (instancetype)init { if ((self = [super init])) _requests = [NSMutableArray array]; return self; }
- (void)deliverNotification:(NSUserNotification *)notification { [self.requests addObject:notification]; }
@end

// The system creates these readonly callback objects. Doubles supply the same
// properties while retaining real UNNotificationRequest/content instances.
@interface TestNotification : NSObject
@property(nonatomic, strong) UNNotificationRequest *request;
@end
@implementation TestNotification
@end
@interface TestResponse : NSObject
@property(nonatomic, strong) TestNotification *notification;
@property(nonatomic, copy) NSString *actionIdentifier;
@end
@implementation TestResponse
@end
@interface TestLegacyActivation : NSObject
@property(nonatomic, copy) NSDictionary *userInfo;
@end
@implementation TestLegacyActivation
- (NSUserNotificationActivationType)activationType { return NSUserNotificationActivationTypeContentsClicked; }
@end

static NSDictionary *options(NSString *identifier, BOOL foreground, BOOL silent) {
  return @{@"id": identifier, @"title": @"Export ✓", @"body": @"Ready", @"subtitle": @"Report",
    @"data": @{@"path": @"a\"b\n.pdf", @"missing": NSNull.null, @"sequence": @[@1, @YES]},
    @"showWhenFocused": @(foreground), @"silent": @(silent)};
}

static UNNotificationPresentationOptions present(ElectrobunNotificationController *controller, UNNotificationRequest *request) {
  TestNotification *notification = [TestNotification new];
  notification.request = request;
  __block NSUInteger completions = 0;
  __block UNNotificationPresentationOptions result = 0;
  [controller userNotificationCenter:(UNUserNotificationCenter *)[TestNotificationCenter new] willPresentNotification:(UNNotification *)notification withCompletionHandler:^(UNNotificationPresentationOptions value) {
    result = value;
    completions++;
  }];
  CHECK(completions == 1);
  return result;
}

static void respond(ElectrobunNotificationController *controller, UNNotificationRequest *request, NSString *action) {
  TestResponse *response = [TestResponse new];
  response.notification = [TestNotification new];
  response.notification.request = request;
  response.actionIdentifier = action;
  __block NSUInteger completions = 0;
  [controller userNotificationCenter:(UNUserNotificationCenter *)[TestNotificationCenter new] didReceiveNotificationResponse:(UNNotificationResponse *)response withCompletionHandler:^{ completions++; }];
  CHECK(completions == 1);
}

static void pumpUntil(BOOL (^ready)(void)) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!ready() && [deadline timeIntervalSinceNow] > 0) {
    [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  CHECK(ready());
}

static NSDictionary *withActions(NSString *identifier, NSArray *actions) {
  return @{@"id": identifier, @"title": @"Export", @"actions": actions};
}

static UNNotificationCategory *category(TestNotificationCenter *center, NSString *identifier) {
  for (UNNotificationCategory *entry in center.categories) {
    if ([entry.identifier isEqual:identifier]) return entry;
  }
  return nil;
}

static void testActions() {
  TestNotificationCenter *center = [TestNotificationCenter new];
  ElectrobunNotificationController *controller = [[ElectrobunNotificationController alloc] initWithCenter:center legacyCenter:nil];
  NSArray *actions = @[@{@"id": @"open", @"title": @"Open"}, @{@"id": @"later", @"title": @"Later"}];
  center.categories = [NSSet setWithObject:[UNNotificationCategory categoryWithIdentifier:@"app-owned" actions:@[] intentIdentifiers:@[] options:0]];

  // Delivery waits for registration, and later submissions keep their order.
  CHECK([controller submit:withActions(@"first", actions)]);
  center.authorization(YES, nil);
  CHECK([controller submit:options(@"plain", YES, NO)]);
  CHECK(center.requests.count == 0 && center.authorizationCount == 1);
  center.categoryQuery();
  CHECK(center.requests.count == 2);
  CHECK([center.requests[0].identifier isEqual:@"first"] && [center.requests[1].identifier isEqual:@"plain"]);
  CHECK(center.requests[1].content.categoryIdentifier.length == 0);
  NSString *first = center.requests[0].content.categoryIdentifier;
  CHECK(([[category(center, first).actions valueForKey:@"identifier"] isEqual:@[@"open", @"later"]]));
  CHECK(([[category(center, first).actions valueForKey:@"title"] isEqual:@[@"Open", @"Later"]]));

  // Categories survive while their notification is delivered, then are dropped.
  TestNotification *delivered = [TestNotification new];
  delivered.request = center.requests[0];
  center.delivered = @[delivered];
  CHECK([controller submit:withActions(@"second", actions)]);
  center.authorization(YES, nil);
  center.categoryQuery();
  CHECK(center.categories.count == 3 && category(center, first) && category(center, @"app-owned"));
  // Reusing an identifier replaces its actions.
  CHECK([controller submit:withActions(@"first", @[actions[1]])]);
  center.authorization(YES, nil);
  center.categoryQuery();
  CHECK(center.categories.count == 2 && category(center, first).actions.count == 1 && category(center, @"app-owned"));

  for (id invalid in @[@"open", @[@"open"], @[@{@"id": @"open"}], @[@{@"id": @"", @"title": @"Open"}],
                       @[@{@"id": @"open", @"title": @""}], @[@{@"id": @"default", @"title": @"Open"}],
                       @[actions[0], actions[0]]]) {
    CHECK(![controller submit:withActions(@"bad", invalid)]);
  }

  CHECK([controller submit:withActions(@"denied", actions)]);
  center.authorization(NO, nil);
  CHECK([controller submit:withActions(@"shutdown", actions)]);
  center.authorization(YES, nil);
  [controller shutdown];
  center.categoryQuery();
  CHECK(center.requests.count == 4 && center.categories.count == 2);
}

int main() {
  @autoreleasepool {
    TestNotificationCenter *center = [TestNotificationCenter new];
    TestLegacyCenter *legacy = [TestLegacyCenter new];
    ElectrobunNotificationController *controller = [[ElectrobunNotificationController alloc] initWithCenter:center legacyCenter:legacy];
    __block NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
    controller.eventHandler = ^(NSString *json) {
      CHECK([NSThread isMainThread]);
      NSDictionary *event = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
      CHECK(event != nil);
      [events addObject:event];
    };
    CHECK(center.delegate == controller);
    CHECK([controller submit:options(@"first", YES, NO)]);
    CHECK([controller submit:options(@"second", NO, YES)]);
    CHECK(center.authorizationCount == 1);
    CHECK(center.requests.count == 0); // never race delivery ahead of permission
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ center.authorization(YES, nil); });
    pumpUntil(^BOOL { return center.requests.count == 2; });
    CHECK(center.requests.count == 2);
    CHECK([center.requests[0].identifier isEqual:@"first"]);
    CHECK([center.requests[0].content.title isEqual:@"Export ✓"]);
    CHECK([NSPropertyListSerialization propertyList:center.requests[0].content.userInfo isValidForFormat:NSPropertyListBinaryFormat_v1_0]);
    CHECK(present(controller, center.requests[0]) == (UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList | UNNotificationPresentationOptionSound));
    CHECK(present(controller, center.requests[1]) == 0);
    CHECK([controller submit:options(@"silent", YES, YES)]);
    center.authorization(YES, nil);
    CHECK(present(controller, center.requests[2]) == (UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList));
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      respond(controller, center.requests[0], UNNotificationDefaultActionIdentifier);
    });
    pumpUntil(^BOOL { return events.count == 1; });
    CHECK(events.count == 1);
    CHECK([events[0][@"id"] isEqual:@"first"]);
    CHECK([events[0][@"data"] isEqual:options(@"first", YES, NO)[@"data"]]);
    CHECK([events[0][@"actionIdentifier"] isEqual:@"default"]);
    respond(controller, center.requests[0], UNNotificationDismissActionIdentifier);
    CHECK(events.count == 1);
    respond(controller, center.requests[1], @"custom-action");
    CHECK(events.count == 2);
    CHECK([events[1][@"actionIdentifier"] isEqual:@"custom-action"]);

    CHECK([controller submit:options(@"denied", YES, NO)]);
    center.authorization(NO, nil);
    CHECK(center.requests.count == 3);
    CHECK(legacy.requests.count == 0); // denial cannot escape through legacy
    CHECK([controller submit:options(@"authorization-error", YES, NO)]);
    center.authorization(NO, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
    CHECK(center.requests.count == 3 && legacy.requests.count == 0);
    CHECK((![controller submit:@{@"id": @"bad", @"title": @1}]));
    CHECK((![controller submit:@{@"id": @"bad", @"title": @"T", @"data": NSDate.date}]));

    CHECK([controller submit:options(@"shutdown-pending", YES, NO)]);
    [controller shutdown];
    CHECK(center.delegate == nil);
    CHECK(![controller submit:options(@"too-late", YES, NO)]);
    center.authorization(YES, nil);
    respond(controller, center.requests[0], UNNotificationDefaultActionIdentifier);
    CHECK(center.requests.count == 3 && events.count == 2);

    ElectrobunNotificationController *development = [[ElectrobunNotificationController alloc] initWithCenter:nil legacyCenter:legacy];
    development.eventHandler = ^(NSString *json) {
      NSDictionary *event = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
      [events addObject:event];
    };
    CHECK([development submit:options(@"legacy", NO, YES)]);
    CHECK(legacy.requests.count == 1);
    CHECK(legacy.requests[0].soundName == nil);
    CHECK(![development userNotificationCenter:(NSUserNotificationCenter *)legacy shouldPresentNotification:legacy.requests[0]]);
    TestLegacyActivation *click = [TestLegacyActivation new];
    click.userInfo = legacy.requests[0].userInfo;
    [development userNotificationCenter:(NSUserNotificationCenter *)legacy didActivateNotification:(NSUserNotification *)click];
    CHECK(events.count == 3 && [events.lastObject[@"id"] isEqual:@"legacy"]);
    CHECK(([development submit:withActions(@"legacy-actions", @[@{@"id": @"open", @"title": @"Open"}])]));
    CHECK(legacy.requests.count == 2); // delivered without buttons
    [development shutdown];
    testActions();
    puts("PASS: notification authorization, metadata, foreground policy, callbacks, actions and shutdown");
  }
  return 0;
}
#pragma clang diagnostic pop
