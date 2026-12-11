@file:OptIn(kotlinx.serialization.ExperimentalSerializationApi::class)

package dev.notification.sdk

import kotlinx.serialization.Serializable
import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.EncodeDefault.Mode.NEVER
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

@Serializable
data class EmailSubscription(val address: String, val optedIn: Boolean, val suppressed: Boolean = false)

@Serializable
data class SubscriberState(
    val id: String, val externalId: String? = null,
    val tags: Map<String, JsonPrimitive> = emptyMap(), val email: EmailSubscription? = null
)

@Serializable
data class PushSubscription(
    val optedIn: Boolean = true, val tokenRegistered: Boolean = false,
    val permission: String = "not_determined",
    val registration: PushRegistration = PushRegistration()
)

/** Token acquisition health is independent of OS permission and delivery receipts. */
@Serializable
data class PushRegistration(
    val status: String = "unknown",
    val errorCode: String? = null,
    val updatedAt: String? = null
)

@Serializable
data class ServerState(
    val installationId: String, val associationId: String, val user: SubscriberState,
    val push: PushSubscription = PushSubscription(),
    val revision: Long, val updatedAt: String,
    /** none, verified or asserted; null from backends that predate identity verification. */
    @EncodeDefault(NEVER) val identityVerification: String? = null
)

/** Local properties include pending edits. Suppression is always server-owned. */
@Serializable
data class UserProperties(
    val email: EmailSubscription? = null,
    val tags: Map<String, JsonPrimitive> = emptyMap()
)

enum class Availability { LOADING, AVAILABLE, UNAVAILABLE }

@Serializable
data class SdkError(val code: String, val message: String)

class SdkException(val error: SdkError, cause: Throwable? = null) : Exception(error.message, cause)

@Serializable
data class SdkState(
    val availability: Availability = Availability.LOADING,
    val user: UserProperties = UserProperties(),
    val installationId: String? = null,
    val associationId: String? = null,
    val externalId: String? = null,
    val lastSyncedAt: Long? = null,
    val syncing: Boolean = false,
    val hasPendingChanges: Boolean = false,
    val pushOptedIn: Boolean = true,
    val pushRegistration: PushRegistration = PushRegistration(),
    val permission: PushPermissionStatus = PushPermissionStatus(),
    val lastError: SdkError? = null,
    val identityChangePending: Boolean = false,
    val pushTokenRegistered: Boolean = false,
    /** Whether the backend verified the current login: none, verified or asserted. */
    val identityVerification: String? = null
)

@Serializable
data class PushPermissionStatus(val areNotificationsEnabled: Boolean = false)

@Serializable
data class NotificationPayload(
    val version: Int = 1, val deliveryId: String, val associationId: String,
    val expiresAt: Long, val title: String, val body: String, val data: JsonObject = JsonObject(emptyMap()),
    val deepLink: String? = null,
    @EncodeDefault(NEVER) val collapseId: String? = null,
    @EncodeDefault(NEVER) val threadId: String? = null,
    @EncodeDefault(NEVER) val ttlSeconds: Int? = null,
    @EncodeDefault(NEVER) val priority: String? = null,
    @EncodeDefault(NEVER) val ios: IosNotificationOptions? = null,
    @EncodeDefault(NEVER) val android: AndroidNotificationOptions? = null,
    @EncodeDefault(NEVER) val imageUrl: String? = null,
    @EncodeDefault(NEVER) val contentAvailable: Boolean? = null,
    @EncodeDefault(NEVER) val communication: CommunicationNotification? = null,
    /**
     * Notification buttons in display order: at most 4, unique valid ids and non-blank titles.
     * Empty when the push has no buttons; CoreClient.decodeNotification drops malformed entries.
     */
    @EncodeDefault(NEVER) val actions: List<NotificationAction> = emptyList()
)

/**
 * A notification button. Titles are already localized by the backend.
 * [deepLink] applies only when [opensApp] is true. [opensApp] false runs the app's
 * background action handler without bringing the app to the foreground.
 */
@Serializable
data class NotificationAction(
    val id: String,
    val title: String,
    val deepLink: String? = null,
    val opensApp: Boolean = true,
    val destructive: Boolean = false,
    val requiresUnlock: Boolean = false
)

@Serializable
data class CommunicationSender(val id: String, val name: String, val avatarUrl: String? = null)

@Serializable
data class CommunicationNotification(val sender: CommunicationSender, val conversationId: String) {
    fun isValid(): Boolean = listOf(sender.id, sender.name, conversationId).all {
        it.isNotBlank() && it.codePointLength() <= 255
    } && (sender.avatarUrl?.let { raw -> runCatching {
        val url = io.ktor.http.Url(raw)
        raw.codePointLength() <= 2048 && (raw.startsWith("https://", ignoreCase = true) || raw.startsWith("http://", ignoreCase = true)) && url.protocol.name in listOf("https", "http") &&
            url.host.isNotBlank() && url.user == null && url.password == null
    }.getOrDefault(false) } ?: true)

    // Member, not top-level: a top-level declaration here would emit dev.notification.sdk.ModelsKt,
    // which collides with the Android SDK's own ModelsKt in consumer apps.
    private fun String.codePointLength(): Int = indices.count { index ->
        index == 0 || !this[index].isLowSurrogate() || !this[index - 1].isHighSurrogate()
    }
}

@Serializable(with = IosNotificationOptionsSerializer::class)
data class IosNotificationOptions(
    val sound: String? = null, val badge: Int? = null,
    val interruptionLevel: String? = null, val mutableContent: Boolean? = null,
    val subtitle: String? = null,
    val hasSound: Boolean = sound != null
)

@Serializable
data class AndroidNotificationOptions(
    val channelId: String? = null, val groupKey: String? = null, val groupSummary: String? = null
)

/**
 * A tap awaiting app routing. Body taps have `interactionId` `open:<deliveryId>` and a null [actionId];
 * taps on buttons that open the app have `action:<deliveryId>:<actionId>`. Remove with acknowledgeOpen.
 */
@Serializable
data class NotificationOpen(
    val interactionId: String,
    val notification: NotificationPayload,
    val openedAt: Long,
    /** The tapped button's id, or null for a tap on the notification itself. */
    @EncodeDefault(NEVER) val actionId: String? = null
)

/**
 * A recorded button tap. [actionId] is always one of `notification.actions`. Platform adapters pass it to
 * background (opensApp = false) action handlers.
 */
@Serializable
data class NotificationActionEvent(
    val actionId: String,
    val deliveryId: String,
    val notification: NotificationPayload,
    /** Epoch milliseconds at which the SDK recorded the tap. */
    val occurredAt: Long
)

@Serializable
data class NotificationEvent(val notification: NotificationPayload)
