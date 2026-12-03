# iOS SDK integration

This guide targets SDK release `0.6.0`. Inspect the app's existing notification
integration before changing startup or callback ownership. Use the public project
UUID from the dashboard, never a server API key. Configure matching FCM/APNs
providers in the dashboard or use the `push-provider-setup` skill with MCP
provider tools. MCP provider setup requires `credentials:manage` and owner/admin
access. Provider secrets stay on the server.

Canonical source: [this guide](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/integration/ios.md).
The [platform README](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/ios/README.md) covers released installation and usage.

Swift API for iOS 15+, using direct APNs. Installing a published release requires Xcode; the Kotlin core is supplied as a precompiled XCFramework. Supports devices and Apple Silicon simulators; CocoaPods and Intel simulators are unsupported.

## Install with Swift Package Manager

In Xcode, choose **File > Add Package Dependencies**, enter
`https://github.com/TheBoldApps/notification.dev-SDKs`, select version `0.6.0`,
and add the `NotificationDev` product to your app target.

For another Swift package, declare:

```swift
.package(url: "https://github.com/TheBoldApps/notification.dev-SDKs", exact: "0.6.0")
```

Add `.product(name: "NotificationDev", package: "notification.dev-SDKs")` to
your target's dependencies. Swift Package Manager downloads the matching Kotlin
core automatically and verifies its archive checksum. No Gradle or Maven setup
is needed in the consuming app.

## Initialize and use

Public APIs use `@MainActor`. Keep a startup task so delegate callbacks can await initialization.

```swift
import NotificationDev

let sdk = try await NotificationDev.initialize(SdkConfig(
    projectId: "YOUR_PUBLIC_PROJECT_UUID"
))
try await sdk.login("opaque-customer-id")
try await sdk.setTags(["plan": .string("premium")])
try await sdk.setEmail("customer@example.com", optedIn: true)
try await sdk.setPushOptedIn(true)
for await state in sdk.states { /* Update your UI. */ }
```

See [shared behavior](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/README.md#shared-behavior). Observe `diagnostics` for errors. Cancel stream tasks to release observers.

### Verified login

Requires SDK 0.6.0 or later. Give the SDK an identity token provider that returns the signed-in user's ID token from your sign-in provider (Firebase Authentication, Auth0, Amazon Cognito, Clerk, Supabase, Sign in with Google or Apple, or any OpenID Connect provider):

```swift
sdk.setIdentityTokenProvider { _ in
    try await Auth.auth().currentUser?.getIDToken() // Firebase; or your provider's ID token
}
try await sdk.login(Auth.auth().currentUser!.uid)
```

Set the provider once, after initialization. The SDK calls it on every `login`, and also verifies devices that logged in earlier without a token (app versions before this one, or before the project used verification) on their next sync, so no other code is needed when the project later requires verified logins. Return `nil` when no user is signed in. The external ID you log in with must be the user ID the token is for (for Firebase, the UID). Connect the provider in the dashboard under **Settings → Login security**, or ask a coding agent connected to notification.dev; that page also shows this snippet and can test a token.

Without a sign-in provider, return a token your server signs with the project's identity secret instead (HS256 JWT: `sub` = the external ID, `aud` = your project ID, `exp` ≤ 15 minutes). Server code for common languages is in the notification.dev MCP skill reference `identity-verification.md`.

Without a provider, login still works while the project's identity verification mode is optional, but the SDK cannot read or change the tags, email or events of a user that already existed.

## Permissions and APNs

Enable Push Notifications and configure signing plus a server APNs provider matching the bundle ID and environment. Keep provider credentials on the server.

Await startup and forward these delegate callbacks on the main actor:

| Callback                  | SDK method                                        |
| ------------------------- | ------------------------------------------------- |
| APNs token                | `didRegisterForRemoteNotifications(deviceToken:)` |
| APNs registration failure | `didFailToRegisterForRemoteNotifications()`       |
| Foreground notification   | `presentationOptions(for:)`                       |
| Notification response     | `handleResponse(_:)`                              |

Call Apple's completion handlers exactly once. A `nil` presentation result means another provider's notification; empty options suppress an owned notification. The [SwiftUI example](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/example/ios-example/README.md) shows complete forwarding.

Request permission with `requestPushPermission(settingsFallback: true)`; inspect `getPushPermissionStatus()`. Settings opening does not confirm permission. APNs token registration runs automatically.

Foreground display can be disabled with `displayInForeground: false`.

Background alerts may appear before SDK checks run. Receipts cover SDK-observed messages; APNs acceptance does not confirm delivery. Pending sync resumes when iOS next allows execution.

## Handle notification opens

`pendingOpens` emits unacknowledged notification taps, including the tap that
launched the app. Subscribe once after your navigation UI is ready, route the
notification, then acknowledge it. `notifications` reports received notifications;
use `pendingOpens` for taps. The SDK does not launch deep links automatically.

```swift
let opensTask = Task { @MainActor in
    for await pending in sdk.pendingOpens {
        for open in pending {
            try Task.checkCancellation()
            try await navigateFromNotification(open.notification.deepLink, open.notification.data)
            try await sdk.acknowledgeOpen(open.interactionId)
        }
    }
}
```

The task handles opens serially. Retain it, observe errors through
`opensTask.value`, and call `opensTask.cancel()` when the navigation owner is
disposed. A thrown error ends the task. Forward notification responses using
`handleResponse(_:)` as shown in Permissions and APNs.

The app supplies `navigateFromNotification`. Navigation must complete before
acknowledgment. Route only links/data your app supports.
Snapshots can include the same open more than once, even while acknowledgment is
in progress, so routing should safely select an already-open destination. For
non-repeatable actions, deduplicate by `interactionId` in your routing layer.
If handling fails, the open stays pending; retry through your app's retry flow or
restart the observer. A new snapshot is not guaranteed immediately.

## HTTP development endpoints

HTTPS is required by default. Explicitly set `allowHttp: true` (Swift:
`allowHTTP: true`) to permit HTTP to any host, including private LAN IPs. Configure
Android cleartext policy or iOS App Transport Security in the host app as needed;
the SDK option does not override OS restrictions.

## Delegate forwarding example

Add these members to your `@MainActor` app delegate, which must conform to
`UIApplicationDelegate` and `UNUserNotificationCenterDelegate`. Import UIKit,
UserNotifications, and NotificationDev. Call `startSdk()` in
`application(_:didFinishLaunchingWithOptions:)` before returning `true`.
For SwiftUI, attach this delegate using `@UIApplicationDelegateAdaptor`.

```swift
private var startup: Task<NotificationDev, Error>?

private func report(_ error: Error) {
    // Surface initialization/callback errors in your diagnostics UI.
}

private func startSdk() {
    UNUserNotificationCenter.current().delegate = self
    startup = Task {
        try await NotificationDev.initialize(SdkConfig(
            projectId: "YOUR_PUBLIC_PROJECT_UUID"
        ))
    }
}

    func application(
        _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task {
            do {
                try await startup?.value.didRegisterForRemoteNotifications(deviceToken: deviceToken)
            } catch { report(error) }
        }
    }

    func application(
        _ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Task {
            do { try await startup?.value.didFailToRegisterForRemoteNotifications() } catch {
                report(error)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        Task { @MainActor in
            let client = try? await startup?.value
            let options = await client?.presentationOptions(for: notification)
            completionHandler(options ?? [.banner, .sound])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            let client = try? await startup?.value
            _ = await client?.handleResponse(response)
            completionHandler()
        }
    }
```

The fallback foreground options apply only when the SDK returns `nil` for an
unowned notification or initialization is unavailable. Empty options from the SDK
suppress an owned notification. Every completion handler is called exactly once.
Observe `startup.value` errors as well as the SDK diagnostics stream.

## iOS host checklist

For SwiftUI, attach a `UIApplicationDelegateAdaptor`; for UIKit, use the existing
application delegate. Set `UNUserNotificationCenter.current().delegate` during
startup, retain the initialization task, and await it before forwarding callbacks.
Use the callback signatures and completion-handler implementation in the
[SwiftUI host example](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/example/ios-example/Sources/NotificationExampleApp.swift).

Enable the Push Notifications capability on the app target. Match the APNs
provider's bundle ID and sandbox/production environment to the signed app's
`aps-environment` entitlement. Do not embed APNs keys in the app. A build with
`CODE_SIGNING_ALLOWED=NO` is a compile check only: Keychain storage requires a
signed app, including an ad-hoc signed simulator build.

## Shared identity and synchronization behavior

Initialize once per process with stable configuration. Initialization establishes
local readiness; inspect state and diagnostics for server registration and sync
failures. Setters update local state and queue synchronization rather than proving
server acceptance. `refresh()` retains pending local edits.

Tags and email belong to the user; push preference belongs to the installation.
Email preference, push preference, and OS permission are independent. Login uses
unverified external IDs: use opaque random IDs and retry the same ID after an
ambiguous result. Association changes discard pending work; logout creates a new
anonymous association without unsubscribing the old user's email.

Events persist offline and retry for up to seven days. App opens are automatic;
`notification_dev.app_opened` and `notification_dev.subscriber_created` are reserved.
Pending notification opens replay until acknowledged. Handle them serially with
routing that safely handles repeats, and acknowledge only after handling the open.
The SDK does not launch deep links automatically.

## Verify the integration

Use a disposable project and a signed app on a device with matching providers:

1. Start the app and inspect registration, push token status, sync state, and diagnostics.
2. Request permission from a user action, enable SDK push preference, and verify the
   installation appears in the dashboard. Also test denial and return from settings.
3. Send a campaign from the dashboard while foregrounded and backgrounded. Android
   requires data-only FCM; Firebase console notification messages do not exercise
   the SDK path. Provider acceptance alone does not prove device delivery.
4. Tap a notification while running, backgrounded, and after process termination.
   Verify routing, replay before acknowledgment, and no replay after acknowledgment.
   Android force-stop prevents delivery until the app is opened again.
5. Edit tags/email and track an event offline; restart and reconnect, then verify
   sync. Log in/out and verify the new association and notification handling.

## Troubleshooting

- No server registration: verify the project UUID and API host, inspect diagnostics
  and pending state, and check network access. Keep provider secrets on the server.
- Registered but no push: check OS permission, SDK push preference, token status,
  provider credentials, Android Firebase project, and iOS bundle ID/environment.
- Missing opens: check callback ownership and forwarding, subscribe to pending
  opens at app startup, and avoid acknowledging before navigation completes.
- Local storage failure: inspect the diagnostic code; iOS needs signing and
  Keychain access.
- `CONFIGURATION_CHANGED` after changing the development project or API host:
  call `try NotificationDev.resetLocalState()` before initialization and retry.
  This discards local SDK credentials and pending work, creating a fresh
  installation without reinstalling the app. Backend records and other app data
  are unchanged. Restart an already initialized client before resetting it.
- HTTP development backend: explicitly allow HTTP in SDK configuration and host OS
  transport policy. Android emulators reach the host at `10.0.2.2`; iOS simulators
  can use `localhost`. Keep production endpoints on HTTPS.

Copyright 2026 The Bold Apps, LLC. Licensed under
[Apache-2.0](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/LICENSE).

## Live Activities

For SDK versions containing Live Activities, follow the
[Live Activities guide](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/ios/LIVE_ACTIVITIES.md).
Use `sdk.liveActivities.setup(Attributes.self, providerConfigurationId:)` or
`setupDefault(providerConfigurationId:)` at every launch. The app links
`NotificationDev`; its widget links only `NotificationDevActivityKit`.
Set `NSSupportsLiveActivities` in the main app. Local starts require iOS 16.1+
and a registration grant from the customer's authenticated backend; remote starts
require iOS 17.2+. Never place a project API key in the app.

The SDK observes tokens and authorization changes, queues encrypted uploads, and
keeps activities bound to their original user association. Use fresh activity IDs
after identity changes. Server audiences can target one or up to 1,000 users; all
registrations sharing an ID receive the same complete content state. Verify the
widget on physical devices, including remote starts while backgrounded and
login/logout. The previously published 0.2.0 release predates this feature.

## Advanced push and coexistence

See the [advanced integration guide](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/advanced-push.md) for payload options, app/APNs routing, server-acknowledged `pushTokenRegistered`, foreground suppression, images, revocation, and provider forwarding. Native adapters provide these capabilities underneath Flutter and Expo.

## iOS image notifications

An `imageUrl` alone does not attach an image on iOS. The installed app must embed
an enabled **Notification Service Extension**, and the backend automatically enables image processing when
`imageUrl` is set, even if `ios.mutableContent` is omitted or false. Installing the main SDK package alone does not add
this extension.

1. Add a Notification Service Extension target to the app in Xcode. Embed its
   `.appex` in the main app and add a target dependency so it builds with the app.
2. Link only the `NotificationDevServiceExtension` Swift package product to the
   extension, with `APPLICATION_EXTENSION_API_ONLY = YES`.
3. Match the main app's signing team. Use a distinct extension bundle ID prefixed
   with the main app bundle ID, such as `<app-bundle-id>.service-extension`.
4. Set the extension's Info.plist entries under `NSExtension`:
   `NSExtensionPointIdentifier = com.apple.usernotifications.service` and
   `NSExtensionPrincipalClass = $(PRODUCT_MODULE_NAME).NotificationService`.
5. Use this extension principal class:

```swift
import NotificationDevServiceExtension

final class NotificationService: NotificationDevServiceExtension.NotificationService, @unchecked Sendable {}
```

Set the image URL alongside the title and body:

```json
{
  "title": "Image test",
  "body": "Expand to see the image",
  "imageUrl": "https://your-host.example/image.jpg"
}
```

Use a direct HTTPS JPEG, PNG, or GIF URL with no redirects, at most 2 MiB,
downloadable within five seconds. In the dashboard, just set the image URL. Build and run the updated app on a
physical device, background it, and send a fresh notification. Press and hold
the new notification to inspect its image; already delivered notifications are
not enriched retroactively. If the image is missing, check the embedded extension,
its principal class, and the image's HTTP response,
content type, size, and download time. Download failures preserve the original
alert. See the [native example](https://github.com/TheBoldApps/notification.dev-SDKs/tree/main/example/ios-example/ServiceExtension).

## Diagnose missing notification taps

Follow the [controlled notification-open trace](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/notification-open-diagnostics.md)
for sanitized capture and API correlation. `pendingOpens` is the navigation
queue; acknowledging it does not acknowledge analytics delivery. HTTP 200 is not
proof that an `opened` operation succeeded: check its individual result.
Diagnostics are live events. SDK 0.2.0 has no retrospective diagnostics export;
an installed build needs existing instrumentation or a compatible app update
to capture new evidence. Backend deployment does not update native SDKs.

## Communication sender avatars (unreleased)

A sender avatar replacing the leading app icon requires a genuine communication
notification, not a normal image attachment. The prepared SDK supports
`communication.sender.{id,name,avatarUrl}` and `communication.conversationId`.
Enable Communication Notifications and `NSUserActivityTypes = [INSendMessageIntent]`
in the host, enable the same App Group entitlement and
`NotificationDevCommunicationAppGroup` Info.plist value in the host and NSE,
embed the SDK Notification Service Extension, and use the SDK's
notification delegate forwarder for foreground delivery. App signing/capabilities
and a native rebuild are required. Requires native SDK 0.4.1 or later
(Flutter/Expo wrappers 0.4.1).

See the [release and native setup gate](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/releases/communication-notifications.md)
for account scoping, fallback behavior and end-to-end attribution checks. Do not
use communication intents for promotional offers; those use `imageUrl` thumbnails.
