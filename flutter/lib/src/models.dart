import 'dart:async';
import 'dart:collection';

typedef JsonMap = Map<String, Object?>;

/// Returns the signed-in user's identity token for an external ID, or `null`
/// when there is none.
typedef IdentityTokenProvider = FutureOr<String?> Function(String externalId);

/// Only public configuration is persisted for native background startup.
class SdkConfig {
  const SdkConfig({
    required this.projectId,
    this.baseUrl = 'https://app.notification.dev/',
    this.androidSmallIcon = 'ic_notification',
    this.androidChannelId = 'notification_dev',
    this.androidChannelName = 'Notifications',
    this.displayInForeground = true,
    this.allowHttp = false,
    this.loggingEnabled = false,
    this.automaticIntegration = true,
    this.iosApnsEnvironment,
  });

  final String projectId;
  final String baseUrl;
  final String androidSmallIcon;
  final String androidChannelId;
  final String androidChannelName;
  final bool displayInForeground;
  final bool allowHttp;
  final bool loggingEnabled;
  final bool automaticIntegration;
  final String? iosApnsEnvironment;

  JsonMap toJson() => {
    'projectId': projectId,
    'baseUrl': baseUrl,
    'androidSmallIcon': androidSmallIcon,
    'androidChannelId': androidChannelId,
    'androidChannelName': androidChannelName,
    'displayInForeground': displayInForeground,
    'allowHttp': allowHttp,
    'loggingEnabled': loggingEnabled,
    'automaticIntegration': automaticIntegration,
    if (iosApnsEnvironment != null) 'iosApnsEnvironment': iosApnsEnvironment,
  };
}

class SdkException implements Exception {
  const SdkException(this.code, this.message);

  factory SdkException.fromJson(JsonMap json) =>
      SdkException(json['code'] as String, json['message'] as String);

  final String code;
  final String message;

  @override
  String toString() => 'SdkException($code): $message';
}

class EmailSubscription {
  EmailSubscription.fromJson(JsonMap json)
    : address = json['address'] as String,
      optedIn = json['optedIn'] as bool,
      suppressed = json['suppressed'] as bool? ?? false;

  final String address;
  final bool optedIn;
  final bool suppressed;
}

class UserProperties {
  UserProperties.fromJson(JsonMap json)
    : email = json['email'] == null
          ? null
          : EmailSubscription.fromJson(json['email'] as JsonMap),
      tags = immutableJson(json['tags'] as JsonMap? ?? {});

  final EmailSubscription? email;
  final JsonMap tags;
}

enum Availability { loading, available, unavailable }

class PushRegistration {
  PushRegistration.fromJson(JsonMap json)
    : status = json['status'] as String? ?? 'unknown',
      errorCode = json['errorCode'] as String?,
      updatedAt = json['updatedAt'] as String?;

  final String status;
  final String? errorCode;
  final String? updatedAt;
}

/// Native details use the platform's named status values.
class PushPermissionStatus {
  PushPermissionStatus.fromJson(JsonMap json)
    : areNotificationsEnabled =
          json['areNotificationsEnabled'] as bool? ?? false,
      runtimePermission = json['runtimePermission'] as String?,
      channelStatus = json['channelStatus'] as String?,
      authorizationStatus = json['authorizationStatus'] as String?,
      alertSetting = json['alertSetting'] as String?,
      soundSetting = json['soundSetting'] as String?,
      badgeSetting = json['badgeSetting'] as String?;

  final bool areNotificationsEnabled;
  final String? runtimePermission;
  final String? channelStatus;
  final String? authorizationStatus;
  final String? alertSetting;
  final String? soundSetting;
  final String? badgeSetting;
}

enum PushPermissionOutcome {
  granted,
  denied,
  settingsRequired,
  settingsOpened,
  failed,
}

class PushPermissionResult {
  PushPermissionResult.fromJson(JsonMap json)
    : outcome = PushPermissionOutcome.values.byName(json['outcome'] as String),
      errorCode = json['errorCode'] as String?;

  final PushPermissionOutcome outcome;
  final String? errorCode;
}

class SdkState {
  SdkState.fromJson(JsonMap json)
    : availability = Availability.values.byName(
        (json['availability'] as String? ?? 'LOADING').toLowerCase(),
      ),
      user = UserProperties.fromJson(json['user'] as JsonMap? ?? {}),
      installationId = json['installationId'] as String?,
      associationId = json['associationId'] as String?,
      externalId = json['externalId'] as String?,
      lastSyncedAt = json['lastSyncedAt'] as int?,
      syncing = json['syncing'] as bool? ?? false,
      hasPendingChanges = json['hasPendingChanges'] as bool? ?? false,
      pushOptedIn = json['pushOptedIn'] as bool? ?? true,
      pushRegistration = PushRegistration.fromJson(
        json['pushRegistration'] as JsonMap? ?? {},
      ),
      permission = PushPermissionStatus.fromJson(
        json['permission'] as JsonMap? ?? {},
      ),
      lastError = json['lastError'] == null
          ? null
          : SdkException.fromJson(json['lastError'] as JsonMap),
      identityChangePending = json['identityChangePending'] as bool? ?? false,
      pushTokenRegistered = json['pushTokenRegistered'] as bool? ?? false,
      identityVerification = json['identityVerification'] as String?;

  final Availability availability;
  final UserProperties user;
  final String? installationId;
  final String? associationId;
  final String? externalId;

  /// Milliseconds since Unix epoch, matching the native SDK.
  final int? lastSyncedAt;
  final bool syncing;
  final bool hasPendingChanges;
  final bool pushOptedIn;
  final PushRegistration pushRegistration;
  final PushPermissionStatus permission;
  final SdkException? lastError;
  final bool identityChangePending;
  final bool pushTokenRegistered;

  /// Whether the backend verified the current login: `none`, `verified` or
  /// `asserted`; `null` before the first synchronization.
  final String? identityVerification;
}

class NotificationPayload {
  NotificationPayload.fromJson(JsonMap json)
    : version = json['version'] as int? ?? 1,
      deliveryId = json['deliveryId'] as String,
      associationId = json['associationId'] as String,
      expiresAt = json['expiresAt'] as int,
      title = json['title'] as String,
      body = json['body'] as String,
      data = immutableJson(json['data'] as JsonMap? ?? {}),
      deepLink = json['deepLink'] as String?,
      collapseId = json['collapseId'] as String?,
      threadId = json['threadId'] as String?,
      ttlSeconds = json['ttlSeconds'] as int?,
      priority = json['priority'] as String?,
      ios = json['ios'] == null
          ? null
          : IosNotificationOptions.fromJson(json['ios'] as JsonMap),
      android = json['android'] == null
          ? null
          : AndroidNotificationOptions.fromJson(json['android'] as JsonMap),
      imageUrl = json['imageUrl'] as String?,
      contentAvailable = json['contentAvailable'] as bool?,
      communication = json['communication'] == null
          ? null
          : CommunicationNotification.fromJson(
              json['communication'] as JsonMap,
            ),
      actions = List<NotificationAction>.unmodifiable(
        (json['actions'] as List? ?? const []).whereType<Map>().map(
          (action) =>
              NotificationAction.fromJson(action.cast<String, Object?>()),
        ),
      ),
      _json = immutableJson(json);

  final int version;
  final String deliveryId;
  final String associationId;
  final int expiresAt;
  final String title;
  final String body;
  final JsonMap data;
  final String? deepLink;
  final String? collapseId;
  final String? threadId;
  final int? ttlSeconds;
  final String? priority;
  final IosNotificationOptions? ios;
  final AndroidNotificationOptions? android;
  final String? imageUrl;
  final bool? contentAvailable;
  final CommunicationNotification? communication;

  /// Buttons in display order (at most 4); empty when the push has none.
  /// Android displays only the first 3.
  final List<NotificationAction> actions;

  final JsonMap _json;

  /// The button with [id], if the notification has one.
  NotificationAction? action(String id) {
    for (final action in actions) {
      if (action.id == id) return action;
    }
    return null;
  }

  /// The payload as the native SDK encoded it.
  JsonMap toJson() => _json;
}

/// A notification button. Titles arrive already localized by the backend.
class NotificationAction {
  const NotificationAction({
    required this.id,
    required this.title,
    this.deepLink,
    this.opensApp = true,
    this.destructive = false,
    this.requiresUnlock = false,
  });

  NotificationAction.fromJson(JsonMap json)
    : id = json['id'] as String,
      title = json['title'] as String,
      deepLink = json['deepLink'] as String?,
      opensApp = json['opensApp'] as bool? ?? true,
      destructive = json['destructive'] as bool? ?? false,
      requiresUnlock = json['requiresUnlock'] as bool? ?? false;

  final String id;
  final String title;

  /// Used only when [opensApp] is true.
  final String? deepLink;

  /// True brings the app to the foreground and adds a pending open with
  /// [NotificationOpen.actionId]. False runs the background action handler
  /// without opening the app.
  final bool opensApp;

  /// iOS shows the button in red; Android has no equivalent style.
  final bool destructive;

  /// Asks the user to unlock the device before a background button runs
  /// (iOS, and Android 12+).
  final bool requiresUnlock;

  JsonMap toJson() => {
    'id': id,
    'title': title,
    if (deepLink != null) 'deepLink': deepLink,
    'opensApp': opensApp,
    'destructive': destructive,
    'requiresUnlock': requiresUnlock,
  };
}

/// A recorded tap on a button whose `opensApp` is false, passed to the
/// handler registered with `NotificationDev.onBackgroundAction`.
class NotificationActionEvent {
  NotificationActionEvent.fromJson(JsonMap json)
    : actionId = json['actionId'] as String,
      deliveryId = json['deliveryId'] as String,
      notification = NotificationPayload.fromJson(
        json['notification'] as JsonMap,
      ),
      occurredAt = (json['occurredAt'] as num).toInt();

  /// Always one of `notification.actions`.
  final String actionId;
  final String deliveryId;
  final NotificationPayload notification;

  /// Milliseconds since Unix epoch at which the SDK recorded the tap.
  final int occurredAt;

  /// The tapped button.
  NotificationAction? get action => notification.action(actionId);

  JsonMap toJson() => {
    'actionId': actionId,
    'deliveryId': deliveryId,
    'notification': notification.toJson(),
    'occurredAt': occurredAt,
  };
}

class CommunicationSender {
  CommunicationSender.fromJson(JsonMap json)
    : id = json['id'] as String,
      name = json['name'] as String,
      avatarUrl = json['avatarUrl'] as String?;
  final String id;
  final String name;
  final String? avatarUrl;
}

class CommunicationNotification {
  CommunicationNotification.fromJson(JsonMap json)
    : sender = CommunicationSender.fromJson(json['sender'] as JsonMap),
      conversationId = json['conversationId'] as String;
  final CommunicationSender sender;
  final String conversationId;
}

class NotificationEvent {
  NotificationEvent.fromJson(JsonMap json)
    : notification = NotificationPayload.fromJson(
        json['notification'] as JsonMap,
      );

  final NotificationPayload notification;
}

class NotificationOpen {
  NotificationOpen.fromJson(JsonMap json)
    : interactionId = json['interactionId'] as String,
      notification = NotificationPayload.fromJson(
        json['notification'] as JsonMap,
      ),
      openedAt = json['openedAt'] as int,
      actionId = json['actionId'] as String?;

  /// `open:<deliveryId>` for a tap on the notification, or
  /// `action:<deliveryId>:<actionId>` for a button that opens the app.
  final String interactionId;
  final NotificationPayload notification;
  final int openedAt;

  /// The tapped button's id, or `null` for a tap on the notification itself.
  final String? actionId;

  /// The tapped button, or `null` for a tap on the notification itself.
  NotificationAction? get action =>
      actionId == null ? null : notification.action(actionId!);

  /// Where to route: the tapped button's deep link if it has one, otherwise
  /// the notification's.
  String? get deepLink => action?.deepLink ?? notification.deepLink;
}

JsonMap immutableJson(JsonMap value) => UnmodifiableMapView(
  value.map((key, value) => MapEntry(key, _freeze(value))),
);

Object? _freeze(Object? value) {
  if (value is Map<String, Object?>) {
    return immutableJson(value);
  }
  if (value is List) {
    return List<Object?>.unmodifiable(value.map(_freeze));
  }

  return value;
}

class IosNotificationOptions {
  IosNotificationOptions.fromJson(JsonMap json)
    : sound = json['sound'] as String?,
      hasSound = json.containsKey('sound'),
      badge = json['badge'] as int?,
      interruptionLevel = json['interruptionLevel'] as String?,
      mutableContent = json['mutableContent'] as bool?,
      subtitle = json['subtitle'] as String?;

  final String? sound;
  final bool hasSound;
  final int? badge;
  final String? interruptionLevel;
  final bool? mutableContent;
  final String? subtitle;
}

class AndroidNotificationOptions {
  AndroidNotificationOptions.fromJson(JsonMap json)
    : channelId = json['channelId'] as String?,
      groupKey = json['groupKey'] as String?,
      groupSummary = json['groupSummary'] as String?;

  final String? channelId;
  final String? groupKey;
  final String? groupSummary;
}

/// Public startup configuration for the default iOS activity type.
class LiveActivityConfiguration {
  const LiveActivityConfiguration({
    required this.providerConfigurationId,
    this.enablePushToStart = true,
    this.enablePushToUpdate = true,
  });

  final String providerConfigurationId;
  final bool enablePushToStart;
  final bool enablePushToUpdate;

  JsonMap toJson() => {
    'providerConfigurationId': providerConfigurationId,
    'enablePushToStart': enablePushToStart,
    'enablePushToUpdate': enablePushToUpdate,
  };
}

/// OS support and permission for ActivityKit, independent of ordinary push opt-in.
class LiveActivityCapabilities {
  LiveActivityCapabilities.fromJson(JsonMap json)
    : supported = json['supported'] as bool,
      activitiesEnabled = json['activitiesEnabled'] as bool,
      pushToStartSupported = json['pushToStartSupported'] as bool;

  final bool supported;
  final bool activitiesEnabled;
  final bool pushToStartSupported;
}

/// A credential-free snapshot of an activity belonging to the current association.
class LiveActivityState {
  LiveActivityState.fromJson(JsonMap json)
    : activityId = json['activityId'] as String,
      nativeActivityId = json['nativeActivityId'] as String,
      state = json['state'] as String,
      attributes = immutableJson(json['attributes'] as JsonMap),
      content = immutableJson(json['content'] as JsonMap);

  final String activityId;
  final String nativeActivityId;
  final String state;
  final JsonMap attributes;
  final JsonMap content;
}
