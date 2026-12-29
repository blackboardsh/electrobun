#pragma once
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>

NS_ASSUME_NONNULL_BEGIN

/// Retain one instance per app and install it as the notification center delegate at launch.
/// Initialization never prompts, registers, stores tokens, or changes the center's delegate.
/// Call the public API on the main thread. All callbacks run there too.
API_AVAILABLE(ios(15.0))
NS_SWIFT_UI_ACTOR
@interface EBPushNotifications : NSObject <UNUserNotificationCenterDelegate>

- (instancetype)initWithApplication:(UIApplication *)application
                 notificationCenter:(UNUserNotificationCenter *)center NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Permission result, separate from APNs registration. A denial has no error.
@property(nonatomic, copy, nullable) void (^onAuthorization)(BOOL granted, NSError *_Nullable error);
/// Forward every update securely to your provider. Never persist the device token.
@property(nonatomic, copy, nullable) void (^onToken)(NSString *hexToken);
@property(nonatomic, copy, nullable) void (^onRegistrationError)(NSError *error);
@property(nonatomic, copy, nullable) void (^onForeground)(UNNotification *notification);
@property(nonatomic, copy, nullable) void (^onResponse)(UNNotificationResponse *response);
/// Defaults to no system UI while foregrounded. The app still receives onForeground.
@property(nonatomic) UNNotificationPresentationOptions foregroundPresentationOptions;

/// Only call in response to explicit opt-in. Registers with APNs on approval.
- (void)requestAuthorization;
/// Call each launch for an already opted-in account. Checks Settings without prompting.
- (void)restoreOptIn;

/// Forward the two UIApplicationDelegate remote registration callbacks.
- (void)didRegisterWithDeviceToken:(NSData *)deviceToken NS_SWIFT_NAME(didRegister(deviceToken:));
- (void)didFailToRegisterWithError:(NSError *)error NS_SWIFT_NAME(didFailToRegister(_:));
/// For apps that receive a launch action through UIScene.ConnectionOptions.
- (void)handleResponse:(UNNotificationResponse *)response NS_SWIFT_NAME(handleResponse(_:));

/// Immediately stop accepting updates. Invoke removed() on any queue only after
/// provider removal succeeds. That completion triggers app-wide APNs unregistration.
- (void)optOutWithRemoval:(void (^)(dispatch_block_t removed))remove
    NS_SWIFT_NAME(optOut(removingRegistration:));

@end

NS_ASSUME_NONNULL_END
