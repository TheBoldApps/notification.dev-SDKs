export type JsonValue = null | boolean | number | string | JsonValue[] | { [key: string]: JsonValue };
export type JsonObject = { [key: string]: JsonValue };
export type TagValue = string | boolean | number;
export interface SdkError { code: string; message: string }
export interface EmailSubscription { address: string; optedIn: boolean; suppressed: boolean }
export interface PushPermissionStatus {
  areNotificationsEnabled: boolean;
  runtimePermission?: string;
  channelStatus?: string;
  authorizationStatus?: string;
  alertSetting?: string;
  soundSetting?: string;
  badgeSetting?: string;
}
export interface PushPermissionResult {
  outcome: 'granted' | 'denied' | 'settingsRequired' | 'settingsOpened' | 'failed';
  errorCode?: string;
}
export interface SdkState {
  availability: 'LOADING' | 'AVAILABLE' | 'UNAVAILABLE';
  user: { email?: EmailSubscription | null; tags: Record<string, TagValue> };
  installationId?: string | null;
  associationId?: string | null;
  externalId?: string | null;
  /** Milliseconds since Unix epoch. */
  lastSyncedAt?: number | null;
  syncing: boolean;
  hasPendingChanges: boolean;
  pushOptedIn: boolean;
  pushRegistration: { status: string; errorCode?: string | null; updatedAt?: string | null };
  permission: PushPermissionStatus;
  lastError?: SdkError | null;
  identityChangePending: boolean;
  pushTokenRegistered: boolean;
  /** Whether the backend verified the current login: none, verified or asserted. */
  identityVerification?: 'none' | 'verified' | 'asserted' | null;
}

/** Returns the signed-in user's identity token for an external ID, or null when there is none. */
export type IdentityTokenProvider = (externalId: string) => Promise<string | null | undefined> | string | null | undefined;
export interface NotificationPayload {
  version: number;
  deliveryId: string;
  associationId: string;
  expiresAt: number;
  title: string;
  body: string;
  data: JsonObject;
  deepLink?: string | null;
  collapseId?: string | null;
  threadId?: string | null;
  ttlSeconds?: number | null;
  priority?: 'high' | 'normal' | null;
  ios?: IosNotificationOptions | null;
  android?: AndroidNotificationOptions | null;
  imageUrl?: string | null;
  communication?: { sender: { id: string; name: string; avatarUrl?: string | null }; conversationId: string } | null;
  contentAvailable?: boolean | null;
  /** Buttons in display order (at most 4; Android shows the first 3). Absent or empty without buttons. */
  actions?: NotificationAction[] | null;
}
/** A notification button. Titles are already localized by the backend. */
export interface NotificationAction {
  /** Unique within the notification. */
  id: string;
  title: string;
  /** Used only when `opensApp` is true. */
  deepLink?: string | null;
  /** True opens the app and adds a pending open; false runs `NotificationDev.onBackgroundAction` without opening it. */
  opensApp: boolean;
  /** iOS shows the button in red; no visual change on Android. */
  destructive: boolean;
  /** The device must be unlocked before the action runs (Android 12+ and iOS). */
  requiresUnlock: boolean;
}
/**
 * A tap awaiting app routing. Body taps have `interactionId` `open:<deliveryId>` and no `actionId`;
 * taps on buttons that open the app have `action:<deliveryId>:<actionId>`.
 */
export interface NotificationOpen {
  interactionId: string;
  notification: NotificationPayload;
  openedAt: number;
  /** The tapped button's id, or absent/null for a tap on the notification itself. */
  actionId?: string | null;
}
/** A recorded tap on a button with `opensApp: false`, passed to `NotificationDev.onBackgroundAction`. */
export interface NotificationActionEvent {
  /** Always one of `notification.actions`. */
  actionId: string;
  deliveryId: string;
  notification: NotificationPayload;
  /** When the SDK recorded the tap, in milliseconds since Unix epoch. */
  occurredAt: number;
}
/** Runs app code for a background button tap. Resolve when the work is done; rejecting reports `BACKGROUND_ACTION_FAILED`. */
export type BackgroundActionHandler = (event: NotificationActionEvent) => Promise<void> | void;
export interface NotificationEvent { notification: NotificationPayload }
export interface EventMap {
  states: SdkState;
  pendingOpens: NotificationOpen[];
  notifications: NotificationEvent;
  diagnostics: SdkError;
  liveActivities: LiveActivityState[];
}
export interface Subscription { remove(): void }

export interface IosNotificationOptions {
  sound?: string | null;
  badge?: number | null;
  interruptionLevel?: 'passive' | 'active' | 'time-sensitive' | 'critical' | null;
  mutableContent?: boolean | null;
  subtitle?: string | null;
}
export interface AndroidNotificationOptions {
  channelId?: string | null;
  groupKey?: string | null;
  groupSummary?: string | null;
}

/** SwiftUI widget schema used by the dictionary-based facade. */
export const DEFAULT_LIVE_ACTIVITY_TYPE = 'DefaultLiveActivityAttributes';
export interface LiveActivityConfiguration {
  providerConfigurationId: string;
  enablePushToStart?: boolean;
  enablePushToUpdate?: boolean;
}
export interface LiveActivityCapabilities {
  supported: boolean;
  activitiesEnabled: boolean;
  pushToStartSupported: boolean;
}
export interface LiveActivityStart {
  activityId: string;
  attributes: JsonObject;
  content: JsonObject;
  /** Short-lived grant issued by your authenticated backend, never a project API key. */
  registrationToken: string;
}
export interface LiveActivityState {
  activityId: string;
  nativeActivityId: string;
  state: 'pending' | 'active' | 'stale' | 'ended' | 'dismissed' | 'unknown';
  attributes: JsonObject;
  content: JsonObject;
}
