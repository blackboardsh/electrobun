# Native iOS push notifications

`EBPushNotifications` connects UIKit and UserNotifications to an app's own account and provider. It handles visible APNs notifications on iOS 15+. It does no networking, logging, or persistence. Adding the source alone never requests permission or registers a device.

## Add to an app

1. Include `EBPushNotifications.h` and compile **only** `EBPushNotifications.m` with ARC. Link Foundation, UIKit, and UserNotifications. For Swift, add `#import "EBPushNotifications.h"` to the target's Objective-C bridging header.
2. Enable [Push Notifications for the app's explicit App ID and Xcode target](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns). Use a matching provisioning profile. The signed iOS [`aps-environment` entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/aps-environment) selects `development` (APNs sandbox) or `production` (including TestFlight). Send the matching environment and app identity to your provider. Keep provider credentials on the server.
3. Retain one instance for the app's lifetime. Set the center's weak delegate before returning from launch. If another delegate handles local notifications, keep it installed and forward only remote notifications and their completions to this instance. The SDK ignores local notifications and completes them with no foreground presentation.

## Swift integration

The example uses a single active account. Supply your own account implementation and restore it before launch completes. Save the app preference separately from iOS permission. Install handlers before checking that preference so a cold-start tap can reach the app.

```swift
import UIKit
import UserNotifications

@MainActor
protocol NotificationAccount: AnyObject {
    var optedIn: Bool { get set }
    var removalPending: Bool { get }
    func replaceRegistration(token: String)
    func removeRegistration(onSuccess: @escaping () -> Void)
    func reportNotificationError(_ error: Error)
    func refreshInbox()
    func openInbox()
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    let push = EBPushNotifications(application: .shared, notificationCenter: .current())
    var account: NotificationAccount?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = push
        push.onAuthorization = { [weak self] allowed, error in
            guard let self, let account = self.account else { return }
            if let error {
                account.reportNotificationError(error)
            } else if allowed {
                account.optedIn = true
            } else if account.optedIn {
                self.disableNotifications()
            }
        }
        push.onToken = { [weak self] token in
            self?.account?.replaceRegistration(token: token)
        }
        push.onRegistrationError = { [weak self] error in
            self?.account?.reportNotificationError(error)
        }
        push.onForeground = { [weak self] _ in self?.account?.refreshInbox() }
        push.onResponse = { [weak self] response in
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
            self?.account?.openInbox()
        }
        if account?.removalPending == true {
            disableNotifications()
        } else if account?.optedIn == true {
            push.restoreOptIn()
        }
        return true
    }

    func enableNotifications() {
        guard let account, !account.removalPending else { return }
        push.requestAuthorization()
    }

    func disableNotifications() {
        guard let account else { return }
        account.optedIn = false
        push.optOut { removed in account.removeRegistration(onSuccess: removed) }
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        push.didRegister(deviceToken: token)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        push.didFailToRegister(error)
    }
}
```

For Objective-C, construct with `[[EBPushNotifications alloc] initWithApplication:application notificationCenter:center]`, then assign `center.delegate = self.push`. Forward registration through `[self.push didRegisterWithDeviceToken:token]` and `[self.push didFailToRegisterWithError:error]`. The header declares the same block properties and permission methods.

## Account and delivery behavior

- Call `requestAuthorization()` from an explicit user action. It requests alert, sound, and badge permission. After denial, [iOS remembers the decision](https://developer.apple.com/documentation/usernotifications/asking-permission-to-use-notifications). Explain how to change it in Settings. Call `restoreOptIn()` at each launch for an opted-in account, after returning from Settings, or to retry a failed registration. Restoration checks for full authorization without prompting.
- Send **every** lowercase hex token to your authenticated provider over HTTPS, including rotations. Serialize writes and retain the provider's latest registration ID for removal. Never cache or log the token. Treat notifications as hints and recheck access to the current account's data before navigating. Keep callbacks short. [Foreground delivery and notification actions](https://developer.apple.com/documentation/usernotifications/handling-notifications-and-notification-related-actions) run on the main thread. To show a system banner too, set `push.foregroundPresentationOptions = [.banner, .sound]`.
- When a scene receives a launch action in [`connectionOptions.notificationResponse`](https://developer.apple.com/documentation/uikit/uiscene/connectionoptions/notificationresponse), forward it with `push.handleResponse(response)`. If you route through both a scene and the notification center delegate, deduplicate by notification request ID and action before navigating.
- Before logout, account changes, or opt-out, keep the current account available until removal succeeds. Persist a pending removal, drain outstanding uploads, and delete the provider registration. Call `removed()` only after confirmation, including when no registration exists. On failure retry the pending operation, including after relaunch. The SDK ignores new updates while removal is pending. Completion [unregisters the whole app from APNs](https://developer.apple.com/documentation/uikit/uiapplication/unregisterforremotenotifications%28%29). Apps with multiple simultaneous accounts should do this only when the last subscription ends. iOS notification permission remains under the user's control.

## Offline checks

Run `sh test.sh` in this directory on macOS with Mac Catalyst headers. It exercises the production class against fake app and notification objects, then type-checks the Swift example. It never requests permission, accesses signing credentials, or sends a push. Device provisioning and actual delivery require a separately signed app and provider.
