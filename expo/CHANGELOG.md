# Changelog

## 0.7.0

- Update native Android and Swift dependencies to 0.7.0.
- Add notification buttons: `NotificationPayload.actions` (`NotificationAction`), `NotificationOpen.actionId` for buttons that open the app, and `NotificationActionEvent`.
- Add `NotificationDev.onBackgroundAction(handler)` for buttons that don't open the app. Call it at the top level of `index.js`. Android runs it with Headless JS (`NotificationDevBackgroundActionService`, task `NotificationDevBackgroundAction`); iOS buffers the tap until JavaScript registers the handler.
- The config plugin now adds an iOS Notification Service Extension target (`NotificationDevNotificationService`), so buttons and images work on background notifications. Opt out with `iosNotificationServiceExtension: false`; it is skipped by default next to `onesignal-expo-plugin`.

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
- Add genuine sender-avatar communication notifications (Android MessagingStyle, iOS Communication Notifications) with opt-in `iosCommunicationNotifications` and `iosCommunicationAppGroup` config plugin options.
- Add typed `communication` sender/conversation metadata.

## 0.3.1

- Use native SDK 0.3.1 notification-open queue prioritization and diagnostic codes.
- Diagnose replaced iOS notification delegates.
- Install the iOS delegate synchronously before the launch callback returns.

## 0.3.0

- Update native Android and Swift dependencies to 0.3.0.
- Add the Live Activity facade with persisted configuration and replaying activity state.
- Preserve advanced push options in notification and tap models.
- Add explicit APNs routing, foreground suppression and server-acknowledged push registration state.
- Preserve unrelated iOS notification forwarding.
