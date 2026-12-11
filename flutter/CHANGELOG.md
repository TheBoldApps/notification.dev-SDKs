# Changelog

## 0.7.0

- Update native Android and Swift dependencies to 0.7.0.
- Notification buttons: `NotificationPayload.actions` (`NotificationAction`), `NotificationOpen.actionId`, `.action` and `.deepLink` (the button's deep link, else the notification's).
- Add `NotificationDev.onBackgroundAction`: runs a top-level `@pragma('vm:entry-point')` Dart function for buttons with `opensApp: false`, in a headless Flutter engine, without opening the app. iOS apps call `NotificationDevPlugin.setPluginRegistrantCallback` to use other plugins there. Requires native SDKs 0.7.0.

## 0.6.0

- Update native Android and Swift dependencies to 0.6.0.
- Add `setIdentityTokenProvider`: set it once and the SDK fetches an identity token for every `login`, and verifies devices that logged in earlier without one, so requiring verified logins needs no further app code. Return the signed-in user's ID token from your sign-in provider (Firebase Authentication, Auth0, Cognito, Clerk, Supabase, Sign in with Google or Apple, any OpenID Connect provider) or a token from your server.
- Keep user, push and event changes rejected with `IDENTITY_VERIFICATION_REQUIRED` and deliver them after verification, when a provider is set.
- Expose `identityVerification` (`none`, `verified`, `asserted`) in the SDK state.

## 0.5.0

- Update native Android and Swift dependencies to 0.5.0.
- Add an optional `identityToken` to `login` for identity verification: a short-lived JWT your server signs for the user. Projects in required mode reject logins without one.

## 0.4.1

- Update native Android and Swift dependencies to 0.4.1.
- Show `imageUrl` images as compact Android notification thumbnails.
- Add genuine sender-avatar communication notifications (Android MessagingStyle, iOS Communication Notifications).
- Add typed `communication` sender/conversation metadata.

## 0.3.1

- Align the example and host/widget Swift package pins with native 0.3.1.

- Use native SDK 0.3.1 notification-open queue prioritization and diagnostic codes.
- Diagnose replaced iOS notification delegates.

## 0.3.0

- Update native Android and Swift dependencies to 0.3.0.
- Add the Live Activity facade with persisted configuration and replaying activity state.
- Preserve advanced push options in notification and tap models.
- Add APNs routing configuration, foreground data filtering, and server-acknowledged push registration state.
- Forward unrelated iOS notifications to the previous delegate.

## 0.2.0

- Breaking: replace `allowLocalhostHttp` with `allowHttp`, defaulting to false. Explicit opt-in now permits HTTP for any host, including private LAN addresses.
- Update native Android and Swift dependencies to 0.2.0.
- Android cleartext and iOS App Transport Security configuration remain the host app's responsibility. Old persisted startup configuration is not migrated.

## 0.1.0

- Thin Flutter Android/iOS bridge with full user API, typed state and notification streams, permissions, durable opens, and automatic native startup/callback integration.
- Android integration using Maven Central and iOS Swift Package Manager integration using the released native SDK, plus a runnable example.
