#import "EBPushNotifications.h"

typedef NS_ENUM(NSUInteger, EBPushState) {
    EBPushOff,
    EBPushRestoring,
    EBPushRequesting,
    EBPushAuthorized,
    EBPushRemoving,
};

@implementation EBPushNotifications {
    UIApplication *_application;
    UNUserNotificationCenter *_center;
    EBPushState _state;
    NSUInteger _generation;
}

- (instancetype)initWithApplication:(UIApplication *)application
                 notificationCenter:(UNUserNotificationCenter *)center {
    if ((self = [super init])) {
        _application = application;
        _center = center;
    }
    return self;
}

- (void)requestAuthorization {
    if (_state == EBPushRequesting || _state == EBPushRemoving) return;
    _state = EBPushRequesting;
    NSUInteger generation = ++_generation;
    UNAuthorizationOptions options = UNAuthorizationOptionAlert | UNAuthorizationOptionSound |
                                     UNAuthorizationOptionBadge;
    [_center requestAuthorizationWithOptions:options completionHandler:^(BOOL granted, NSError *error) {
        [self finishAuthorization:granted error:error generation:generation];
    }];
}

- (void)restoreOptIn {
    if (_state != EBPushOff && _state != EBPushAuthorized) return;
    _state = EBPushRestoring;
    NSUInteger generation = ++_generation;
    [_center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        // Only full authorization is sufficient for this explicit opt-in flow.
        [self finishAuthorization:settings.authorizationStatus == UNAuthorizationStatusAuthorized
                            error:nil generation:generation];
    }];
}

- (void)finishAuthorization:(BOOL)granted error:(NSError *)error generation:(NSUInteger)generation {
    dispatch_async(dispatch_get_main_queue(), ^{
        // A newer request or opt-out supersedes this asynchronous result.
        if (generation != self->_generation) return;
        BOOL allowed = granted && error == nil;
        self->_state = allowed ? EBPushAuthorized : EBPushOff;
        if (self.onAuthorization) self.onAuthorization(allowed, error);
        // The app can opt out inside onAuthorization.
        if (allowed && generation == self->_generation) {
            [self->_application registerForRemoteNotifications];
        }
    });
}

- (void)didRegisterWithDeviceToken:(NSData *)deviceToken {
    if (_state != EBPushAuthorized || !self.onToken || !deviceToken.length) return;
    const uint8_t *bytes = deviceToken.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:2 * deviceToken.length];
    for (NSUInteger i = 0; i < deviceToken.length; ++i) {
        [hex appendFormat:@"%02x", (unsigned)bytes[i]];
    }
    self.onToken([hex copy]);
}

- (void)didFailToRegisterWithError:(NSError *)error {
    if (_state == EBPushAuthorized && self.onRegistrationError) self.onRegistrationError(error);
}

- (void)optOutWithRemoval:(void (^)(dispatch_block_t removed))remove {
    _state = EBPushRemoving;
    NSUInteger generation = ++_generation;
    remove(^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_generation || self->_state != EBPushRemoving) return;
            self->_state = EBPushOff;
            [self->_application unregisterForRemoteNotifications];
        });
    });
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL remote = [notification.request.trigger isKindOfClass:UNPushNotificationTrigger.class];
        if (remote && self->_state == EBPushAuthorized && self.onForeground) {
            self.onForeground(notification);
        }
        completion(remote && self->_state == EBPushAuthorized ? self.foregroundPresentationOptions : 0);
    });
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self handleResponse:response];
        completion();
    });
}

- (void)handleResponse:(UNNotificationResponse *)response {
    // A cold-start tap can precede the settings reply for a restored opt-in.
    BOOL active = _state == EBPushAuthorized || _state == EBPushRestoring;
    if (active && self.onResponse &&
        [response.notification.request.trigger isKindOfClass:UNPushNotificationTrigger.class]) {
        self.onResponse(response);
    }
}

@end
