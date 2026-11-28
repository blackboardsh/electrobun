#include "notifications.h"
#include <cstdio>
#include <cstdlib>

#define CHECK(value) do { if (!(value)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #value); abort(); } } while (0)

@interface TestNotificationCenter : NSObject <ElectrobunNotificationCenter>
@property(nonatomic, weak) id<UNUserNotificationCenterDelegate> delegate;
@property(nonatomic, copy) void (^authorization)(BOOL, NSError *);
@property(nonatomic) NSUInteger authorizationCount;
@property(nonatomic, strong) NSMutableArray<UNNotificationRequest *> *requests;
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
    [development shutdown];
    puts("PASS: notification authorization, metadata, foreground policy, callbacks and shutdown");
  }
  return 0;
}
#pragma clang diagnostic pop
