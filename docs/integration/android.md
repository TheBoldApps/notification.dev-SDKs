# Android SDK integration

This guide targets SDK release `0.7.0`. Inspect the app's existing notification
integration before changing startup or callback ownership. Use the public project
UUID from the dashboard, never a server API key. Configure matching FCM/APNs
providers in the dashboard or use the `push-provider-setup` skill with MCP
provider tools. MCP provider setup requires `credentials:manage` and owner/admin
access. Provider secrets stay on the server.

Canonical source: [this guide](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/integration/android.md).
The [platform README](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/android/README.md) covers released installation and usage.

Requires Android API 23+, JDK 17, and Android SDK 36.

## Install from Maven Central

Include `google()` and `mavenCentral()` in your app's dependency repositories,
then add to the app module:

```kotlin
dependencies {
    implementation("dev.notification:android-sdk:0.7.0")
}
```

Configure the Google Services Gradle plugin and place the Firebase Android client
configuration in `app/google-services.json`. Its package name must match your
application ID. Configure an FCM provider in notification.dev for the same Firebase
project; service-account credentials stay on the server. Firebase Messaging and
the required notification permissions are included by the SDK.

Add a monochrome notification drawable and retain it during resource shrinking.
See the [integration guide](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/integration/android.md) for host configuration.

## Application startup

Declare the class below as `android:name=".ExampleApplication"` in the application
manifest. Use your package's generated `R` class for the icon.

```kotlin
import android.app.Application
import dev.notification.sdk.NotificationDev
import dev.notification.sdk.SdkConfig

class ExampleApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        NotificationDev.initialize(this, SdkConfig(
            projectId = "YOUR_PUBLIC_PROJECT_UUID",
            smallIcon = R.drawable.ic_notification,
        ))
    }
}
```

## Initialize and use

Call suspending methods from a coroutine:

```kotlin
NotificationDev.login("opaque-customer-id")
NotificationDev.setTags(mapOf("plan" to "premium"))
NotificationDev.setEmail("customer@example.com", optedIn = true)
NotificationDev.setPushOptedIn(true)
NotificationDev.track("checkout")
NotificationDev.state.collect { state -> /* Update your UI. */ }
```

See [shared behavior](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/README.md#shared-behavior). Collect `diagnostics` for errors; `loggingEnabled = true` enables sanitized Logcat output under `NotificationDev`. Custom WorkManager hosts must initialize WorkManager before the SDK. Use only the main application process.

### Verified login

Requires SDK 0.6.0 or later. Give the SDK an identity token provider that returns the signed-in user's ID token from your sign-in provider (Firebase Authentication, Auth0, Amazon Cognito, Clerk, Supabase, Sign in with Google or Apple, or any OpenID Connect provider):

```kotlin
NotificationDev.setIdentityTokenProvider { _ ->
    Firebase.auth.currentUser?.getIdToken(false)?.await()?.token // Firebase; or your provider's ID token
}
NotificationDev.login(Firebase.auth.currentUser!!.uid)
```

Set the provider once, after initialization. The SDK calls it on every `login`, and also verifies devices that logged in earlier without a token (app versions before this one, or before the project used verification) on their next sync, so no other code is needed when the project later requires verified logins. Return `null` when no user is signed in. The external ID you log in with must be the user ID the token is for (for Firebase, the UID). Connect the provider in the dashboard under **Settings → Login security**, or ask a coding agent connected to notification.dev; that page also shows this snippet and can test a token.

Without a sign-in provider, return a token your server signs with the project's identity secret instead (HS256 JWT: `sub` = the external ID, `aud` = your project ID, `exp` ≤ 15 minutes). Server code for common languages is in the notification.dev MCP skill reference `identity-verification.md`.

Without a provider, login still works while the project's identity verification mode is optional, but the SDK cannot read or change the tags, email or events of a user that already existed.

## Notifications and permissions

The SDK supplies its own Firebase service. Send data-only FCM messages with the [notification envelope](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/contract/notification.example.json) serialized into the `notification_dev` data field. An FCM `notification` block bypasses SDK eligibility checks.

Forward launcher activity intents from both `onCreate` and `onNewIntent` using `lifecycleScope.launch { NotificationDev.handleIntent(intent) }`. Collect `pendingOpens`, navigate, then call `acknowledgeOpen(interactionId)`.

Request permission explicitly with `requestPushPermission(activity, settingFallback = true)`. Read live OS status with `getPushPermissionStatus()` or open settings with `openPushSettings(activity)`. Opening settings does not mean permission was granted.

If your app owns the Firebase service, remove the SDK service in your manifest:

```xml
<service android:name="dev.notification.sdk.NotificationMessagingService"
         tools:node="remove" />
```

Declare `xmlns:tools="http://schemas.android.com/tools"` on the manifest. Forward `onNewToken` to `NotificationDev.onNewToken(token)` and `onMessageReceived` to `NotificationDev.handleRemoteMessage(message)`; finish local persistence before returning, using `runBlocking` in those service callbacks. Only one service may own `MESSAGING_EVENT`.

See the [runnable example](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/example/android-example/README.md) for host setup and device checks.

## Handle notification opens

`pendingOpens` emits unacknowledged notification taps, including the tap that
launched the app. Subscribe once after your navigation UI is ready, route the
notification, then acknowledge it. `notifications` reports received notifications;
use `pendingOpens` for taps. The SDK does not launch deep links automatically.

```kotlin
val opensJob = lifecycleScope.launch {
    NotificationDev.pendingOpens.collect { pending ->
        for (open in pending) {
            navigateFromNotification(open.notification.deepLink, open.notification.data)
            NotificationDev.acknowledgeOpen(open.interactionId)
        }
    }
}
```

Import `androidx.lifecycle.lifecycleScope`, `kotlinx.coroutines.launch`, and
`kotlinx.coroutines.flow.collect`. Collection is serial, and the job is canceled
when the Activity is destroyed. Call `opensJob.cancel()` to stop observing sooner.
Handle failures through your app's coroutine error handler; an uncaught failure
ends collection.

The app supplies `navigateFromNotification`. Navigation must complete before
acknowledgment. Route only links/data your app supports.
Snapshots can include the same open more than once, even while acknowledgment is
in progress, so routing should safely select an already-open destination. For
non-repeatable actions, deduplicate by `interactionId` in your routing layer.
If handling fails, the open stays pending; retry through your app's retry flow or
restart the observer. A new snapshot is not guaranteed immediately.

## Notification buttons

Requires SDK 0.7.0 or later. A push can carry up to 4 buttons (`actions`). Android displays at most 3, so the
SDK adds only the first 3; put the most important buttons first. Button labels
arrive already translated. Buttons need no extra setup beyond the launcher
Activity forwarding above.

- **Buttons that open the app** (`opensApp: true`, the default) launch your
  launcher Activity. `handleIntent` records the tap, and it arrives in
  `pendingOpens` with `actionId` set and `interactionId`
  `action:<deliveryId>:<actionId>`. Route it like a body tap, using the
  button's own deep link, then call `acknowledgeOpen`. The tap also counts as an
  open.

  ```kotlin
  for (open in pending) {
      val button = open.notification.actions.firstOrNull { it.id == open.actionId }
      navigateFromNotification(button?.deepLink ?: open.notification.deepLink, open.notification.data)
      NotificationDev.acknowledgeOpen(open.interactionId)
  }
  ```

- **Background buttons** (`opensApp: false`) do not open the app. The SDK's own
  receiver records the tap and runs your handler. Register it in
  `Application.onCreate`, before or after `initialize`, so it is present when
  Android starts your process only for the tap:

  ```kotlin
  class ExampleApplication : Application() {
      override fun onCreate() {
          super.onCreate()
          NotificationDev.initialize(this, SdkConfig(
              projectId = "YOUR_PUBLIC_PROJECT_UUID",
              smallIcon = R.drawable.ic_notification,
          ))
          NotificationDev.onBackgroundAction { action ->
              when (action.actionId) {
                  "archive" -> WorkManager.getInstance(this)
                      .enqueue(OneTimeWorkRequestBuilder<ArchiveWorker>()
                          .setInputData(workDataOf("deliveryId" to action.deliveryId))
                          .build())
              }
          }
      }
  }
  ```

  The handler is a `suspend` function receiving a `NotificationActionEvent`
  (`actionId`, `deliveryId`, `notification` with its `data`, `occurredAt`). The
  tap is recorded before it runs, and the whole tap has about 9 seconds; the
  handler is then cancelled and `BACKGROUND_ACTION_TIMEOUT` is emitted on
  `diagnostics` (`BACKGROUND_ACTION_FAILED` when it throws,
  `BACKGROUND_ACTION_UNHANDLED` when no handler is registered). Keep it short:
  while it runs, Android may hold back other broadcasts to the app, including
  incoming pushes. For network
  calls or anything longer, enqueue WorkManager work from the handler. Pass
  `null` to `onBackgroundAction` to remove the handler.

Every button tap is reported once per delivery and button as an `action`
interaction, and a second tap on the same button does not run the handler again.
The SDK removes the notification after a button tap.

`requiresUnlock` asks the user to unlock the device before the button runs. It
works on Android 12 (API 31) and later and does nothing on older versions, so
also check sensitive actions (approve, delete, unlock) on your server, for
example from the `push.action_clicked` webhook. `destructive` has no visual
style on Android.

## HTTP development endpoints

HTTPS is required by default. Explicitly set `allowHttp: true` (Swift:
`allowHTTP: true`) to permit HTTP to any host, including private LAN IPs. Configure
Android cleartext policy or iOS App Transport Security in the host app as needed;
the SDK option does not override OS restrictions.

## Launcher Activity callbacks

In your existing `ComponentActivity` or `AppCompatActivity`, forward both intents:

```kotlin
override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    lifecycleScope.launch { NotificationDev.handleIntent(intent) }
    // Create the UI and collect pendingOpens in your navigation layer.
}

override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
    lifecycleScope.launch { NotificationDev.handleIntent(intent) }
}
```

Import `android.content.Intent`, `android.os.Bundle`,
`androidx.lifecycle.lifecycleScope`, and `kotlinx.coroutines.launch`.

## Android host checklist

Register your `Application` subclass with `android:name` in the manifest so SDK
initialization also runs when Firebase starts the process in the background.
Use `compileSdk = 36`, Java 17, and `minSdk` of at least 23.
Keep `google-services.json` in the app module and apply
`id("com.google.gms.google-services")` there, using the plugin version selected
by your host project. Keep `google()` and `mavenCentral()` available.

Supply `R.drawable.ic_notification` as `smallIcon`. Create
`res/raw/keep.xml` for release resource shrinking:

```xml
<resources xmlns:tools="http://schemas.android.com/tools"
    tools:keep="@drawable/ic_notification" />
```

Use a Google Play services device or emulator for FCM. Request Android 13+
notification permission from an Activity after an explicit user action. Keep a
single Firebase service owner. Forward launcher intents on both cold startup and
`onNewIntent`; collect pending opens independently of the Activity intent path.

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

## Diagnose missing notification taps

Follow the [controlled notification-open trace](https://github.com/TheBoldApps/notification.dev-SDKs/blob/main/docs/notification-open-diagnostics.md)
for sanitized capture and API correlation. `pendingOpens` is the navigation
queue; acknowledging it does not acknowledge analytics delivery. HTTP 200 is not
proof that an `opened` operation succeeded: check its individual result.
Diagnostics are live events. SDK 0.2.0 has no retrospective diagnostics export;
an installed build needs existing instrumentation or a compatible app update
to capture new evidence. Backend deployment does not update native SDKs.

## Direct-message sender avatars

A genuine person-to-person message can include this optional metadata alongside
its existing title/body and delivery identifiers:

```json
{
  "communication": {
    "sender": {
      "id": "person-123",
      "name": "Anna",
      "avatarUrl": "https://example.com/anna.jpg"
    },
    "conversationId": "conversation-456"
  }
}
```

The updated native SDK uses `MessagingStyle` and `Person`, so the sender's avatar
and name identify the incoming message. IDs/names must be nonblank and at most
255 characters; use a stable opaque sender ID and conversation ID. The current
recipient is inferred by the app; no recipient identity or contact permission
needs to be supplied. Conversation grouping is scoped to the active installation
association. Actual presentation depends on Android version and settings.

Use this mode only for real direct communication, not promotional offers.
Ordinary offers retain the `imageUrl` attachment path. In communication mode,
Android displays the sender avatar and text rather than a separate BigPicture
attachment. Do not combine `communication` with `imageUrl`; the sending API
rejects that combination. The original `title` remains in the payload for fallback
and event routing; MessagingStyle uses the sender name as its heading. The configured app/status icon and
signed tap payload are preserved. Download failure leaves a text message with
the sender name. Avatars use direct HTTP(S) URLs without credentials or redirects,
JPEG/PNG/GIF, up to 2 MiB and 2048 px per side, with a five-second download budget.
Use HTTPS for production.

This feature requires native SDK 0.4.1 or later (Flutter/Expo wrappers 0.4.1)
and a new app build. Standard
notification permissions/channels still apply. For Android's full conversation
layout, configure a chat destination/deep link handled by the app's own intent
filter. The SDK registers an association-scoped long-lived conversation shortcut
and attaches its ID to the notification. If launcher slots are full, the SDK
reuses only its least-recently changed dynamic slot, retaining that conversation's
cached/long-lived and pinned state. Host-app shortcuts are never evicted; rate
limits or host-owned capacity fall back to ordinary MessagingStyle.
Shortcut launches open that conversation
without a delivery payload or an `opened` analytics operation; actual notification
taps retain the original signed delivery intent. Missing/unsafe/unhandled links,
shortcut quota or rate limiting safely retain MessagingStyle without a shortcut.
The SDK does not evict unrelated host-app shortcuts. Identity changes clear only
SDK-owned shortcuts; user-pinned entries are sanitized and disabled because apps
cannot unpin them. This does not provision chat bubbles or a reply-composition backend.
Before enabling it, verify foreground/background/terminated cases on physical
devices and trace the same delivery ID from the tap to API acceptance and the
correct campaign/Journey counters. Do not infer tap acceptance from navigation.

SDK-owned shortcuts use a dedicated prefix and association-scoped opaque IDs.
Logout, identity changes and credential revocation remove their dynamic and
cached entries through an identity-only cleanup hook. Push opt-out clears visible
notifications while preserving same-account conversation destinations and user
preferences. User-pinned entries cannot
be unpinned by an app: their personal label/avatar and chat destination are
replaced with generic app content and the entries are disabled. Unrelated
host-app shortcuts are not changed. Shortcut launches route to the conversation
without a delivery payload; they must not be counted as a tap on a particular
notification. Actual notification taps retain their signed delivery-specific
PendingIntent.
