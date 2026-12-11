# Flutter SDK integration

This guide targets SDK release `0.7.0`. Inspect the app's existing notification
integration before changing startup or callback ownership. Use the public project
UUID from the dashboard, never a server API key. Configure matching FCM/APNs
providers in the dashboard or use the `push-provider-setup` skill with MCP
provider tools. MCP provider setup requires `credentials:manage` and owner/admin
access. Provider secrets stay on the server.

Canonical source: [this guide](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/integration/flutter.md).
The [platform README](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/flutter/README.md) covers released installation and usage.

Android/iOS plugin over the native SDKs. Requires Flutter 3.44+, Dart 3.12+, JDK 17, Android SDK 36, and Swift Package Manager for iOS. Supports Android API 23+, iOS 15+, and Apple Silicon simulators.

## Install

```yaml
dependencies:
  notification_dev: ^0.7.0
```

Run `flutter pub get`. Android downloads the native SDK from Maven Central; iOS downloads the released Swift package from GitHub. No native SDK checkout or local Gradle composite build is required.

Enable Swift Package Manager for iOS with `flutter config --enable-swift-package-manager`.

## Host setup

- Android: configure Firebase and the Google Services plugin. Add a monochrome `ic_notification` drawable and retain it during resource shrinking, as in the example. Default integration cannot be combined with `firebase_messaging`.
- iOS: enable Push Notifications, configure signing and a matching APNs provider, and retain standard `FlutterAppDelegate` forwarding. Exclude `x86_64` simulator architecture after including `Generated.xcconfig`: `EXCLUDED_ARCHS[sdk=iphonesimulator*] = $(inherited) x86_64`.

See the [full example](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/example/flutter-example/README.md) for complete platform configuration. CocoaPods and web/desktop are unsupported.

## Native host configuration

In `android/settings.gradle.kts`, add the Google Services plugin using the
version selected for your host project, alongside its existing plugin declarations.
Apply `id("com.google.gms.google-services")` in `android/app/build.gradle.kts`.
Place the Firebase client configuration at `android/app/google-services.json`;
its package must match `applicationId`. Keep `google()` and `mavenCentral()` in
dependency repositories.

Add `android/app/src/main/res/drawable/ic_notification.xml` (or a PNG) with a
monochrome icon. Retain the icon through resource shrinking with
`android/app/src/main/res/raw/keep.xml`:

```xml
<resources xmlns:tools="http://schemas.android.com/tools"
    tools:keep="@drawable/ic_notification" />
```

In Xcode, enable Push Notifications on Runner and select the signing team and
bundle ID. Configure a matching sandbox/production APNs provider in the dashboard.
Retain standard Flutter application delegate forwarding; automatic integration
installs SDK callback handling. Use a signed app for Keychain access.

## Initialize and use

See the [minimal Flutter app](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/flutter/example/main.dart) for initialization and a permission button.

```dart
import 'package:notification_dev/notification_dev.dart';

WidgetsFlutterBinding.ensureInitialized();
final sdk = await NotificationDev.initialize(const SdkConfig(
  projectId: 'YOUR_PUBLIC_PROJECT_UUID',
  androidSmallIcon: 'ic_notification',
));
await sdk.login('opaque-customer-id');
await sdk.setTags({'plan': 'premium'});
await sdk.setEmail('customer@example.com', optedIn: true);
await sdk.setPushOptedIn(true);
await sdk.track('checkout', properties: {'total': 42});
final subscription = sdk.states.listen((state) { /* Update your UI. */ });
```

Initialization waits for local readiness, not server registration. Automatic integration handles native startup and push callbacks without host code edits. Use the same configuration each startup. See [shared behavior](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/README.md#shared-behavior).

### Verified login

Requires SDK 0.6.0 or later. Give the SDK an identity token provider that returns the signed-in user's ID token from your sign-in provider (Firebase Authentication, Auth0, Amazon Cognito, Clerk, Supabase, Sign in with Google or Apple, or any OpenID Connect provider):

```dart
await sdk.setIdentityTokenProvider(
  (_) => FirebaseAuth.instance.currentUser?.getIdToken(), // Firebase; or your provider's ID token
);
await sdk.login(FirebaseAuth.instance.currentUser!.uid);
```

Set the provider once, after initialization. The SDK calls it on every `login`, and also verifies devices that logged in earlier without a token (app versions before this one, or before the project used verification) on their next sync, so no other code is needed when the project later requires verified logins. Return `null` when no user is signed in. The external ID you log in with must be the user ID the token is for (for Firebase, the UID). Connect the provider in the dashboard under **Settings → Login security**, or ask a coding agent connected to notification.dev; that page also shows this snippet and can test a token.

Without a sign-in provider, return a token your server signs with the project's identity secret instead (HS256 JWT: `sub` = the external ID, `aud` = your project ID, `exp` ≤ 15 minutes). Server code for common languages is in the notification.dev MCP skill reference `identity-verification.md`.

Without a provider, login still works while the project's identity verification mode is optional, but the SDK cannot read or change the tags, email or events of a user that already existed.

`getState()`, `getTags()`, and `getEmail()` read local values; `refresh()` fetches server state. Tags accept strings, booleans, and finite numbers; event properties accept JSON. Failures throw `SdkException`. Cancel stream subscriptions when finished.

## Permissions

```dart
await sdk.requestPushPermission(settingsFallback: true);
final status = await sdk.getPushPermissionStatus();
```

`notifications` and `diagnostics` are live streams without replay; `states` and
`pendingOpens` replay current values.

## Handle notification opens

`pendingOpens` emits unacknowledged notification taps, including the tap that
launched the app. Subscribe once after your navigation UI is ready, route the
notification, then acknowledge it. `notifications` reports received notifications;
use `pendingOpens` for taps. The SDK does not launch deep links automatically.

```dart
final opensSubscription = sdk.pendingOpens.asyncMap((pending) async {
  for (final open in pending) {
    await navigateFromNotification(open.deepLink, open.notification.data);
    await sdk.acknowledgeOpen(open.interactionId);
  }
}).listen((_) {}, onError: reportOpenError);
```

`asyncMap` keeps handling serial. Cancel with `await opensSubscription.cancel()`
when the navigation owner is disposed. Automatic integration forwards tap callbacks.

The app supplies `navigateFromNotification` and `reportOpenError`. Navigation
must complete before acknowledgment. Route only links/data your app supports.
Snapshots can include the same open more than once, even while acknowledgment is
in progress, so routing should safely select an already-open destination. For
non-repeatable actions, deduplicate by `interactionId` in your routing layer.
If handling fails, the open stays pending; retry through your app's retry flow or
restart the observer. A new snapshot is not guaranteed immediately.

## Notification buttons

Requires SDK 0.7.0 or later. A push can carry up to 4 buttons (`actions`). iOS shows all 4; Android shows
only the first 3, so put the most important buttons first. Button labels arrive
already translated. `NotificationPayload.actions` lists them; each
`NotificationAction` has `id`, `title`, `deepLink`, `opensApp`, `destructive`
and `requiresUnlock`.

On iOS, buttons on notifications that arrive while the app is in the background
or not running need the Notification Service Extension from
[Images on iOS](#images-on-ios): iOS reads the buttons when it displays the
notification, and only the extension can register them in time. Android needs no
extra setup.

Every button tap is recorded with its button id. What happens next depends on
the button:

- **`opensApp: true`** (the default) opens the app, and `pendingOpens` emits a
  `NotificationOpen` whose `actionId` is the button id and whose
  `interactionId` is `action:<deliveryId>:<actionId>`. `open.deepLink` is the
  button's `deepLink` if it has one, otherwise the notification's;
  `open.action` is the tapped button. Route and acknowledge it like any other
  open. A tap on the notification body has a `null` `actionId`.
- **`opensApp: false`** runs your Dart handler without opening the app. No open
  is added.

### Run Dart code for background buttons

Register a top-level (or static) function annotated with
`@pragma('vm:entry-point')`, in `main()` on every launch. It doesn't need
`initialize`:

```dart
@pragma('vm:entry-point')
Future<void> onNotificationAction(NotificationActionEvent action) async {
  // action.actionId, action.deliveryId, action.notification.data, action.occurredAt
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  NotificationDev.onBackgroundAction(onNotificationAction);
  runApp(const MyApp());
}
```

Closures and instance methods are rejected with `INVALID_ARGUMENT`. Pass `null`
to remove the handler.

**It runs in a separate isolate.** The plugin starts a headless Flutter engine
for the first tap and keeps it for later taps. The handler shares no memory with
your UI isolate, even when the app is open: no providers, singletons or
in-memory caches. Set up whatever it needs inside the handler, and keep that
setup idempotent, because the isolate is reused.

**Time limits.** The tap is recorded before your handler runs, so it is counted
even if the handler fails. The whole tap, including starting the engine, has
about **9 seconds on Android** and **25 seconds on iOS**
(`NotificationDev.backgroundActionTimeLimit`). The first tap after the app
process starts pays for engine startup. When time runs out the native SDK stops
waiting and reports `BACKGROUND_ACTION_TIMEOUT`; Dart code still running is not
interrupted, but the OS may suspend or end the process at any moment. Await all
work, put timeouts on network calls, and hand longer or retryable work to a
background job (for example the
[`workmanager`](https://pub.dev/packages/workmanager) package). A thrown error is
reported as `BACKGROUND_ACTION_FAILED`. These reports appear on `diagnostics`
when the app is running. A repeated tap on the same button of the same
notification doesn't run the handler again.

**iOS: register plugins for the background engine.** Without this, the handler
can only use Dart code and `notification_dev`. Add one line to
`application(_:didFinishLaunchingWithOptions:)` in `ios/Runner/AppDelegate.swift`:

```swift
import notification_dev

// in application(_:didFinishLaunchingWithOptions:), before super/return:
NotificationDevPlugin.setPluginRegistrantCallback { registry in
  GeneratedPluginRegistrant.register(with: registry)
}
```

Android registers the app's plugins in the background engine automatically.

**Renaming or moving the handler.** The plugin stores a handle to the function.
After an update that renames or moves it, taps are recorded but the handler
doesn't run (`BACKGROUND_ACTION_FAILED`) until the app has been opened once and
called `onBackgroundAction` again.

**Native handlers.** The plugin sets the native SDK's `onBackgroundAction` when
a Dart handler is registered. A native handler set by your host app after plugin
startup replaces it.

### Example: write to Firestore from a button

Set Firebase up again in the handler, wait for the restored sign-in, and wait
for the write, with a timeout:

```dart
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'firebase_options.dart';

@pragma('vm:entry-point')
Future<void> onNotificationAction(NotificationActionEvent action) async {
  if (action.actionId != 'mark_received') return;
  final orderId = action.notification.data['orderId'] as String?;
  if (orderId == null) return;

  if (Firebase.apps.isEmpty) {
    await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  }
  // The signed-in user is restored asynchronously; currentUser is null until then.
  final user = await FirebaseAuth.instance
      .authStateChanges()
      .first
      .timeout(const Duration(seconds: 3));
  if (user == null) return; // Signed out: nothing to do.

  await FirebaseFirestore.instance
      .collection('users/${user.uid}/orders')
      .doc(orderId)
      .update({'receivedAt': FieldValue.serverTimestamp()})
      .timeout(const Duration(seconds: 5));
}
```

On iOS this needs the plugin registrant line above. Firebase Auth can read the
signed-in user on a locked phone once it has been unlocked since it started;
before that first unlock the keychain can't be read, so treat failures as "try
later". Firestore's `update` waits for the server; if it times out, the write
stays queued in this isolate and is sent only while the process keeps running.

**`requiresUnlock`** asks the user to unlock the device before a background
button runs (iOS, and Android 12 and later). Use it for buttons such as
"Approve" or "Delete". Check sensitive actions on your server too, because
Android 11 and older ignore the flag.

## Manual integration

For custom callback ownership, set `automaticIntegration: false` from the first initialization. Initialize the native SDK at host startup with matching settings and forward [Android](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/android/README.md#notifications-and-permissions) or [iOS](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/ios/README.md#permissions-and-apns) callbacks. Manual mode does not restore startup configuration.

For custom WorkManager setup, remove `NotificationSdkInitializer` metadata from the AndroidX Startup provider and initialize WorkManager before the SDK. Remove the SDK Firebase service if your host owns FCM. Manual mode does not establish compatibility with other push plugins.

## HTTP development endpoints

HTTPS is required by default. Explicitly set `allowHttp: true` (Swift:
`allowHTTP: true`) to permit HTTP to any host, including private LAN IPs. Configure
Android cleartext policy or iOS App Transport Security in the host app as needed;
the SDK option does not override OS restrictions.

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
  Keychain access. Clear development app data when changing projects or hosts.
- HTTP development backend: explicitly allow HTTP in SDK configuration and host OS
  transport policy. Android emulators reach the host at `10.0.2.2`; iOS simulators
  can use `localhost`. Keep production endpoints on HTTPS.

Copyright 2026 The Bold Apps, LLC. Licensed under
[Apache-2.0](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/LICENSE).

## Advanced push and coexistence

See the [advanced integration guide](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/advanced-push.md) for payload options, app/APNs routing, server-acknowledged `pushTokenRegistered`, foreground suppression, images, revocation, and provider forwarding. Native adapters provide these capabilities underneath Flutter and Expo.

## Images on iOS

Set `imageUrl`; the backend automatically enables APNs image processing. A
Notification Service Extension must be embedded in the installed iOS app. The main SDK
alone does not add that extension. Link the `NotificationDevServiceExtension`
Swift package product to a native extension target, use the app's signing team
and an app-prefixed extension bundle ID, and configure its principal class as
shown in the [iOS image setup](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/integration/ios.md#ios-image-notifications).
Use a direct HTTPS JPEG/PNG/GIF URL, no redirects, at most 2 MiB, downloadable
within five seconds. Rebuild the native app after adding the extension, then
send a fresh background notification; a hot reload cannot install an extension.

## Live Activities

This facade is available in wrapper release `0.3.0` and uses matching native
SDK `0.3.0` artifacts from Maven Central and the released Swift package.

The client exposes `liveActivities` for capability checks, persisted provider
configuration, local start/end, listing, and current-association activity snapshots.
Use the default `DefaultLiveActivityAttributes` type and embed a native SwiftUI
widget extension linked to `NotificationDevActivityKit`. Remote start/update/end
and grant creation stay on your authenticated backend; never ship a project API
key in the app. Local start requires a fresh grant for the activity ID, current
installation/association, type and provider. Android reports unsupported and does
not attempt ActivityKit operations.

See the [complete facade guide](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/live-activity-facades.md)
for API examples, startup restoration, the shared widget example, JSON wrapping,
state/diagnostic streams, dismissal dates and device checks. Configure once after
initialization; the native bridge persists public options and restores observers
on background/restart launches before Dart/JavaScript runs. Lists and streams do
not include registration grants or APNs tokens, and exclude other accounts' activities.

```dart
final capabilities = await sdk.liveActivities.getCapabilities();
if (capabilities.supported) {
  await sdk.liveActivities.configure(const LiveActivityConfiguration(
    providerConfigurationId: 'YOUR_APNS_PROVIDER_UUID',
  ));
  final subscription = sdk.liveActivities.states.listen(handleActivities);
  final current = await sdk.liveActivities.getActivities();
  final started = await sdk.liveActivities.start(
    activityId: 'order-123', attributes: {'name': 'Delivery'},
    content: {'status': 'Preparing'}, registrationToken: grantFromYourBackend,
  );
  await sdk.liveActivities.end('order-123', content: {'status': 'Delivered'});
  await subscription.cancel();
}
```

The app needs `NSSupportsLiveActivities = true` and an embedded SwiftUI widget
using `ActivityConfiguration(for: DefaultLiveActivityAttributes.self)`. Link only
`NotificationDevActivityKit` into that widget. To obtain the local-start grant,
your backend calls `POST /v1/projects/{projectId}/live-activities/{activityId}/registration-grants`
with `activityType`, `providerConfigurationId`, `installationId`, and current
`associationId`. Wait for identity synchronization and authorize the installation
against the signed-in user before issuing the grant. Never log grants or put
project API keys in the app. Remote sends use `eventAttributes: {"data":{...}}`
and `eventUpdates: {"data":{...}}`; the facade takes unwrapped dictionaries.
Omitting the local end's dismissal date requests immediate dismissal. On Android,
capabilities are false, activity lists/streams are empty, and mutations throw
`UNSUPPORTED_PLATFORM`. Token registration errors use `sdk.diagnostics`.

Identical Live Activity configuration is idempotent. A valid provider/options
change is saved for the next native launch and reports
`LIVE_ACTIVITY_RESTART_REQUIRED`; restart the app to activate it. Invalid
configuration leaves working startup settings intact.

## Diagnose missing notification taps

Follow the [controlled notification-open trace](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/notification-open-diagnostics.md)
for sanitized capture and API correlation. `pendingOpens` is the navigation
queue; acknowledging it does not acknowledge analytics delivery. HTTP 200 is not
proof that an `opened` operation succeeded: check its individual result.
Diagnostics are live events. SDK 0.2.0 has no retrospective diagnostics export;
an installed build needs existing instrumentation or a compatible app update
to capture new evidence. Backend deployment does not update native SDKs.
