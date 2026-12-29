// Run on Mac Catalyst without instantiating UIApplication or a real notification center.
#import "EBPushNotifications.h"
#include <assert.h>

@interface TestSystem : NSObject
@property(nonatomic) int requests, checks, registrations, removals;
@property(nonatomic) UNAuthorizationStatus authorizationStatus;
@property(nonatomic, copy) void (^answer)(BOOL, NSError *);
@property(nonatomic, copy) void (^settings)(UNNotificationSettings *);
@end

@implementation TestSystem
- (void)requestAuthorizationWithOptions:(UNAuthorizationOptions)options
                     completionHandler:(void (^)(BOOL, NSError *))completion {
    assert(options == (UNAuthorizationOptionAlert | UNAuthorizationOptionBadge | UNAuthorizationOptionSound));
    _requests++;
    self.answer = completion;
}
- (void)getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings *))completion {
    _checks++;
    self.settings = completion;
}
- (void)registerForRemoteNotifications {
    assert(NSThread.isMainThread);
    _registrations++;
}
- (void)unregisterForRemoteNotifications {
    assert(NSThread.isMainThread);
    _removals++;
}
@end

// The SDK checks notification.request.trigger and response.notification.request.trigger.
@interface TestMessage : NSObject
@property(nonatomic) BOOL remote;
@end
@implementation TestMessage
- (id)notification { return self; }
- (id)request { return self; }
- (id)trigger { return self; }
- (BOOL)isKindOfClass:(Class)type {
    return type == UNPushNotificationTrigger.class ? _remote : [super isKindOfClass:type];
}
@end

static void drainMainQueue(void) {
    __block BOOL drained = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ drained = YES; });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
    while (!drained && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:deadline];
    }
    assert(drained);
}

static void testAuthorization(void) {
    TestSystem *sys = [TestSystem new];
    EBPushNotifications *push = [[EBPushNotifications alloc] initWithApplication:(id)sys notificationCenter:(id)sys];
    __block int results = 0, failures = 0;
    __block BOOL granted = NO;
    __block NSError *failure = nil;
    NSError *error = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
    push.onAuthorization = ^(BOOL allowed, NSError *reason) {
        assert(NSThread.isMainThread);
        granted = allowed;
        failure = reason;
        results++;
    };
    push.onRegistrationError = ^(NSError *reason) {
        assert(reason == error);
        failures++;
    };
    NSMutableArray *tokens = [NSMutableArray array];
    push.onToken = ^(NSString *token) { [tokens addObject:token]; };
    NSData *token = [NSData dataWithBytes:(uint8_t[]){0, 14, 128, 255} length:4];
    [push didRegisterWithDeviceToken:token];
    [push didFailToRegisterWithError:error];
    assert(!sys.requests && !sys.checks && !sys.registrations && !tokens.count && !failures);

    [push requestAuthorization];
    [push requestAuthorization];
    assert(sys.requests == 1 && !sys.registrations);
    sys.answer(NO, nil);
    drainMainQueue();
    assert(results == 1 && !granted && !failure && !sys.registrations);
    [push requestAuthorization];
    sys.answer(NO, error);
    drainMainQueue();
    assert(results == 2 && !granted && failure == error && !sys.registrations);

    [push requestAuthorization];
    sys.answer(YES, nil);
    drainMainQueue();
    assert(results == 3 && granted && !failure && sys.registrations == 1);
    [push didRegisterWithDeviceToken:NSData.data];
    [push didRegisterWithDeviceToken:token];
    [push didRegisterWithDeviceToken:[NSData dataWithBytes:"\x01" length:1]];
    [push didFailToRegisterWithError:error];
    assert(([tokens isEqual:@[@"000e80ff", @"01"]]) && failures == 1);

    [push restoreOptIn];
    sys.authorizationStatus = UNAuthorizationStatusDenied;
    sys.settings((id)sys);
    drainMainQueue();
    [push didRegisterWithDeviceToken:token];
    assert(!granted && results == 4 && tokens.count == 2 && sys.registrations == 1);
    sys.answer = nil;
    sys.settings = nil;
}

static void testDelivery(void) {
    TestSystem *sys = [TestSystem new];
    EBPushNotifications *push = [[EBPushNotifications alloc] initWithApplication:(id)sys notificationCenter:(id)sys];
    TestMessage *message = [TestMessage new];
    message.remote = YES;
    __block int foreground = 0, taps = 0, completions = 0;
    push.onForeground = ^(UNNotification *notification) {
        assert(notification == (id)message && NSThread.isMainThread);
        foreground++;
    };
    push.onResponse = ^(UNNotificationResponse *response) {
        assert(response == (id)message && NSThread.isMainThread);
        taps++;
    };
    void (^deliver)(UNNotificationPresentationOptions) = ^(UNNotificationPresentationOptions expected) {
        [push userNotificationCenter:(id)sys willPresentNotification:(id)message
               withCompletionHandler:^(UNNotificationPresentationOptions options) {
            assert(options == expected);
            completions++;
        }];
        [push userNotificationCenter:(id)sys didReceiveNotificationResponse:(id)message
               withCompletionHandler:^{ completions++; }];
        drainMainQueue();
    };
    deliver(0);
    assert(!taps && !foreground && completions == 2);
    [push restoreOptIn];
    deliver(0); // Cold launch from a notification before the settings reply.
    assert(taps == 1 && !foreground && completions == 4);
    sys.authorizationStatus = UNAuthorizationStatusAuthorized;
    sys.settings((id)sys);
    drainMainQueue();
    assert(!sys.requests && sys.checks == 1 && sys.registrations == 1);
    deliver(0);
    assert(taps == 2 && foreground == 1 && completions == 6);
    push.foregroundPresentationOptions = UNNotificationPresentationOptionBanner;
    deliver(UNNotificationPresentationOptionBanner);
    assert(taps == 3 && foreground == 2 && completions == 8);
    message.remote = NO;
    deliver(0);
    assert(taps == 3 && foreground == 2 && completions == 10);
    message.remote = YES;
    [push handleResponse:(id)message]; // Scene connection options.
    assert(taps == 4);
    [push optOutWithRemoval:^(dispatch_block_t removed) { removed(); }];
    deliver(0);
    assert(taps == 4 && foreground == 2 && completions == 12);
    sys.settings = nil;
}

static void testRemoval(void) {
    TestSystem *sys = [TestSystem new];
    EBPushNotifications *push = [[EBPushNotifications alloc] initWithApplication:(id)sys notificationCenter:(id)sys];
    push.onToken = ^(NSString *token) { (void)token; assert(false); };
    push.onRegistrationError = ^(NSError *error) { (void)error; assert(false); };
    [push requestAuthorization];
    sys.answer(YES, nil);
    drainMainQueue();
    assert(sys.registrations == 1);

    [push restoreOptIn];
    __block dispatch_block_t removed;
    [push optOutWithRemoval:^(dispatch_block_t done) { removed = done; }];
    sys.authorizationStatus = UNAuthorizationStatusAuthorized;
    sys.settings((id)sys);
    [push requestAuthorization];
    [push restoreOptIn];
    [push didRegisterWithDeviceToken:[NSData dataWithBytes:"x" length:1]];
    [push didFailToRegisterWithError:[NSError errorWithDomain:@"test" code:2 userInfo:nil]];
    drainMainQueue();
    assert(removed && !sys.removals && sys.registrations == 1 && sys.checks == 1 && sys.requests == 1);
    removed();
    removed();
    drainMainQueue();
    assert(sys.removals == 1);

    // A delayed permission reply must not resurrect an opted-out installation.
    [push requestAuthorization];
    [push optOutWithRemoval:^(dispatch_block_t done) { done(); }];
    sys.answer(YES, nil);
    drainMainQueue();
    assert(sys.requests == 2 && sys.registrations == 1 && sys.removals == 2);

    // The authorization callback may synchronously change the account.
    __weak EBPushNotifications *weakPush = push;
    push.onAuthorization = ^(BOOL allowed, NSError *error) {
        assert(allowed && !error);
        [weakPush optOutWithRemoval:^(dispatch_block_t done) { done(); }];
    };
    [push requestAuthorization];
    sys.answer(YES, nil);
    drainMainQueue();
    drainMainQueue();
    assert(sys.requests == 3 && sys.registrations == 1 && sys.removals == 3);
    sys.answer = nil;
    sys.settings = nil;
}

int main(void) {
    @autoreleasepool {
        testAuthorization();
        testDelivery();
        testRemoval();
    }
    puts("APNs opt-in, token rotation, delivery, responses and opt-out passed (offline)");
}
