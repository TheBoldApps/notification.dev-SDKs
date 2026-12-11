package dev.notification.sdk

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*

/** Integration boundary for native facades. Scheduling is optional and always best effort. */
class CoreClient internal constructor(
    config: CoreConfig,
    storage: SecureStorage,
    private val transport: HttpTransport,
    wake: () -> Unit = {},
    schedule: suspend (Long) -> Unit = {},
    diagnostic: (SdkError) -> Unit = {},
    logger: SdkLogger = SdkLogger(),
    private val clearNotifications: () -> Unit = {},
    private val initialMetadata: DeviceMetadata? = null
) {
    constructor(
        config: CoreConfig,
        storage: SecureStorage,
        platform: DevicePlatform,
        provider: PushProvider,
        metadata: DeviceMetadata = DeviceMetadata(),
        wake: () -> Unit = {},
        schedule: suspend (Long) -> Unit = {},
        diagnostic: (SdkError) -> Unit = {},
        log: (Int, String) -> Unit = { _, _ -> },
        clearNotifications: () -> Unit = {}
    ) : this(
        config, storage,
        HttpTransport(config, metadata, platform, provider, logger = SdkLogger(config.loggingEnabled, log)),
        wake, schedule, diagnostic, SdkLogger(config.loggingEnabled, log), clearNotifications, metadata
    )

    // Always acquire this before the engine mutex. Platform presentation/cleanup
    // callbacks are synchronous; state reads and nonblocking diagnostic emission
    // do not acquire this gate. Never launch deferred publication from a callback.
    private val presentation = Mutex()
    private var identityArtifactCleanup: () -> Unit = {}

    /** Native integration hook. Configure once before start; callbacks must be nonblocking. */
    fun setIdentityArtifactCleanup(cleanup: () -> Unit) {
        identityArtifactCleanup = cleanup
    }

    private fun clearIdentityPresentation() {
        try {
            clearNotifications()
        } finally {
            identityArtifactCleanup()
        }
    }

    private val engine = Engine(object : StateStore {
        override suspend fun load(): StoredState? = storage.load()?.let(::decodeStoredState)

        override suspend fun save(state: StoredState) = storage.save(wireJson.encodeToString(state))
    }, transport, wake = wake, configurationId = "${config.projectId}|${config.baseUrl.trimEnd('/')}",
        diagnostic = {
            if (it.code == "UNAUTHENTICATED" || it.code == "HTTP_401") clearIdentityPresentation()
            diagnostic(it)
        }, logger = logger)
    private val coordinator = SyncCoordinator(engine, schedule, diagnostic = diagnostic)

    private val notificationEvents = MutableSharedFlow<NotificationEvent>(extraBufferCapacity = 32)

    /** Live accepted notifications, with no replay. Native adapters retain display ownership. */
    val notifications: SharedFlow<NotificationEvent> = notificationEvents.asSharedFlow()

    val state get() = engine.state
    val opens get() = engine.opens

    suspend fun start() {
        engine.start()
        initialMetadata?.let { engine.updateMetadata(it) }
    }

    suspend fun awaitReady() = engine.awaitReady()

    suspend fun requestSync() = coordinator.requestSync()

    suspend fun runScheduled() = coordinator.runScheduled()

    suspend fun setForeground(active: Boolean) = engine.setForeground(active)

    suspend fun requestRefresh() = engine.requestRefresh()

    suspend fun refresh(): SdkState = engine.refresh()

    /** Configure once; the SDK then supplies identity tokens for logins and verifies earlier logins itself. */
    fun setIdentityTokenProvider(provider: IdentityTokenProvider?) = engine.setIdentityTokenProvider(provider)

    suspend fun login(externalId: String, identityToken: String? = null) = presentation.withLock {
        val before = state.value.associationId
        engine.login(externalId, identityToken)

        if (before != state.value.associationId) {
            clearIdentityPresentation()
        }
    }

    suspend fun logout() = presentation.withLock {
        engine.logout()
        clearIdentityPresentation()
    }

    suspend fun setPushOptedIn(enabled: Boolean) = presentation.withLock {
        engine.setPushOptedIn(enabled)

        if (!enabled) {
            clearNotifications()
        }
    }

    suspend fun setEmail(address: String, optedIn: Boolean) = engine.setEmail(normalizeEmail(address), optedIn)

    suspend fun removeEmail() = engine.removeEmail()

    suspend fun setEmailOptedIn(enabled: Boolean) = engine.setEmailOptedIn(enabled)

    suspend fun setTags(values: Map<String, JsonPrimitive?>) {
        require(values.isNotEmpty() && values.size <= 100)
        values.forEach { (key, value) ->
            require(key.isNotBlank() && key.length <= 128)
            if (value != null) {
                require(value.content.length <= 4096)
                require(value.isString || value.content == "true" || value.content == "false" || value.content.toDoubleOrNull()?.isFinite() == true)
            }
        }

        engine.setTags(values)
    }

    suspend fun track(name: String, properties: JsonObject = JsonObject(emptyMap()), eventId: String? = null): String {
        require(name.isNotBlank() && name.length <= 256 && name != APP_OPENED_EVENT && name != "notification_dev.subscriber_created")
        val id = eventId ?: newId()
        require(id.isNotBlank() && id.length <= 256)
        require(properties.toString().encodeToByteArray().size <= 64 * 1024)

        return engine.track(name, properties, id)
    }

    suspend fun updateDevice(token: String? = null, status: PushPermissionStatus? = null) {
        require(token == null || token.isNotBlank())

        engine.updateDevice(token, status)
    }

    suspend fun updateMetadata(metadata: DeviceMetadata) = engine.updateMetadata(metadata)

    suspend fun reportPushRegistrationFailure(code: String) {
        require(code in setOf("FCM_AUTHENTICATION_FAILED", "FCM_TOKEN_UNAVAILABLE", "FIREBASE_NOT_CONFIGURED", "APNS_REGISTRATION_FAILED"))

        engine.reportPushRegistrationFailure(code)
    }

    suspend fun bindLiveActivity(activityId: String) = engine.bindLiveActivity(activityId)

    suspend fun liveActivity(kind: String, target: String, body: JsonObject) {
        when (kind) {
            "start" -> {
                validateLiveActivityText(body.getValue("activityType").jsonPrimitive.content)
                require(body.getValue("providerConfigurationId").jsonPrimitive.content.matches(
                    Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")))
                body.getValue("enabled").jsonPrimitive.boolean
                body["token"]?.jsonPrimitive?.contentOrNull?.let(::validateLiveActivityToken)
            }
            "enter" -> {
                validateLiveActivityToken(body.getValue("token").jsonPrimitive.content)
                body["registrationToken"]?.jsonPrimitive?.contentOrNull?.let { require(it.length == 43) }
            }
            "exit" -> require(body.isEmpty())
            else -> sdkFailure("INVALID_LIVE_ACTIVITY")
        }
        val key = if (kind == "start") {
            "${body.getValue("providerConfigurationId").jsonPrimitive.content}:${body.getValue("activityType").jsonPrimitive.content}"
        } else target
        engine.liveActivity(kind, key, body)
    }

    fun decodeNotification(json: String): NotificationPayload? = runCatching {
        val fields = wireJson.parseToJsonElement(json).jsonObject
        val communication = fields["communication"]?.let { value ->
            runCatching { wireJson.decodeFromJsonElement<CommunicationNotification>(value) }.getOrNull()
                ?.takeIf { it.isValid() }
        }
        val actions = decodeActions(fields["actions"])
        // Optional presentation metadata must not discard an otherwise valid delivery.
        val normalized = JsonObject(fields.filterKeys { it != "communication" && it != "actions" } +
            (if (communication == null) emptyMap() else mapOf("communication" to wireJson.encodeToJsonElement(communication))) +
            (if (actions.isEmpty()) emptyMap() else mapOf("actions" to wireJson.encodeToJsonElement(actions))))
        wireJson.decodeFromJsonElement<NotificationPayload>(normalized)
            .takeIf { it.title.length <= 1024 && it.body.length <= 4096 }
    }.getOrNull()

    private val actionIdPattern = Regex("^[a-z0-9_-]{1,64}$")

    // Drops malformed buttons, invalid ids, blank titles and repeated ids (first wins); keeps the first 4.
    private fun decodeActions(value: JsonElement?): List<NotificationAction> {
        val items = value as? JsonArray ?: return emptyList()
        val ids = mutableSetOf<String>()

        return items.mapNotNull { item ->
            runCatching { wireJson.decodeFromJsonElement<NotificationAction>(item) }.getOrNull()
                ?.takeIf { it.id.matches(actionIdPattern) && it.title.isNotBlank() && ids.add(it.id) }
        }.take(4)
    }

    suspend fun receive(payload: NotificationPayload): Boolean {
        if (!engine.receive(payload)) {
            return false
        }

        notificationEvents.emit(NotificationEvent(payload))

        return true
    }

    suspend fun open(payload: NotificationPayload): Boolean = engine.open(payload)

    /**
     * Records a tap on the button [actionId] of [payload]. Returns the event when newly recorded; null when the
     * id is not one of the payload's actions, the notification is ineligible, or the tap was already recorded.
     * Buttons with opensApp also emit a pending open (see [opens]) with interactionId `action:<deliveryId>:<actionId>`.
     */
    suspend fun action(payload: NotificationPayload, actionId: String): NotificationActionEvent? =
        engine.action(payload, actionId)

    suspend fun acknowledgeOpen(id: String) = engine.acknowledgeOpen(id)

    suspend fun displayIfEligible(payload: NotificationPayload, display: () -> Unit) = presentation.withLock {
        engine.displayIfEligible(payload, display)
    }

    fun encodeNotification(payload: NotificationPayload): String = wireJson.encodeToString(payload)

    /** Cancel the owning platform scope before closing its HTTP engine. */
    fun close() = transport.close()
}
