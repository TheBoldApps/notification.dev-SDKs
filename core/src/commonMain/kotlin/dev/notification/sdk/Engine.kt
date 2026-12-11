package dev.notification.sdk

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.concurrent.Volatile
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*

internal const val APP_OPENED_EVENT = "notification_dev.app_opened"

internal const val RETENTION = 7 * 24 * 60 * 60 * 1000L

/** Returns the signed-in user's identity token for an external ID, or null when there is none. */
typealias IdentityTokenProvider = suspend (externalId: String) -> String?

// A provider that returned no usable token, or a token the backend rejected, is asked again after this.
internal const val IDENTITY_VERIFICATION_RETRY = 60 * 60 * 1000L

// A provider that threw (for example offline) is asked again sooner.
internal const val IDENTITY_PROVIDER_RETRY = 5 * 60 * 1000L

internal const val IDENTITY_PROVIDER_TIMEOUT = 30_000L

internal class Engine(
    private val store: StateStore,
    private val transport: Transport,
    private val now: () -> Long = ::currentTimeMillis,
    private val wake: () -> Unit = {},
    private val configurationId: String = "test",
    private val diagnostic: (SdkError) -> Unit = {},
    private val logger: SdkLogger = SdkLogger()
) {
    private var initializationFailure: Exception? = null
    private val mutex = Mutex()
    private val network = Mutex()
    private lateinit var data: StoredState
    private var refreshRequested = true
    private var foreground = false
    private var pendingAppOpen = false
    @Volatile
    private var identityTokenProvider: IdentityTokenProvider? = null
    @Volatile
    private var verificationRetryAt = 0L
    private val mutableState = MutableStateFlow(SdkState())
    private val mutableOpens = MutableStateFlow<List<NotificationOpen>>(emptyList())
    val state = mutableState.asStateFlow()
    val opens = mutableOpens.asStateFlow()

    suspend fun awaitReady() {
        val initialized = state.first { it.availability != Availability.LOADING }

        if (initialized.installationId == null) {
            throw SdkException(checkNotNull(initialized.lastError), initializationFailure)
        }
    }

    suspend fun start() = mutex.withLock {
        if (state.value.availability != Availability.LOADING) {
            awaitReady()

            return@withLock
        }

        logger.debug("Initializing local SDK state")

        try {
            data = store.load() ?: StoredState(
                newId(),
                registrationSecret(),
                configurationId = configurationId
            )

            if (data.configurationId != configurationId) {
                sdkFailure("CONFIGURATION_CHANGED")
            }

            if (data.user.blocked) {
                report("USER_SYNC_BLOCKED")
            }

            persist()
            logger.debug("Local SDK initialization complete")
        } catch (e: Exception) {
            initializationFailure = e
            val reason = if (e is SdkException && e.error.code == "CONFIGURATION_CHANGED") {
                "CONFIGURATION_CHANGED: stored state belongs to a different project or base URL. " +
                    "Restore the previous configuration, or clear app data for a fresh development installation."
            } else {
                "Local state could not be initialized (${e::class.simpleName}); enable loggingEnabled for details."
            }
            val error = SdkError("INITIALIZATION_FAILED", "SDK initialization failed: $reason")
            mutableState.value = SdkState(
                availability = Availability.UNAVAILABLE,
                lastError = error
            )
            if (e !is CancellationException) {
                logger.error(error.message, e)
                diagnostic(error)
            }

            throw e
        }
    }

    // All three steps run under the local-state lock.
    private suspend fun persist(lastError: SdkError? = state.value.lastError) {
        pruneNotificationHistory()
        save()
        publish(lastError = lastError)
    }

    private fun pruneNotificationHistory() {
        val cutoff = now() - RETENTION
        data = data.copy(
            liveActivities = data.liveActivities.prune(now()),
            opens = data.opens.filter { it.openedAt >= cutoff }.takeLast(100),
            seenDeliveries = data.seenDeliveries.filterValues { it >= cutoff }.entries.toList().takeLast(1000)
                .associate { it.toPair() },
            seenActions = data.seenActions.filterValues { it >= cutoff }.entries.toList().takeLast(1000)
                .associate { it.toPair() }
        )
    }

    // Best effort: local edits and synchronization remain available if storage fails.
    private suspend fun save() {
        try {
            store.save(data)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            logger.error("Local persistence failed; synchronization continues in memory", e)
            diagnostic(SdkError("STORAGE_FAILURE", "Local persistence failed; synchronization continues in memory"))
        }
    }

    private fun localUser(): UserProperties {
        if (data.identity.isLoggingOut || data.credentialRevoked) {
            return UserProperties()
        }
        val user = data.snapshot?.user

        return data.user.changes.applyTo(UserProperties(user?.email, user?.tags ?: emptyMap()))
    }

    private fun publish(lastError: SdkError? = state.value.lastError) {
        val visible = data.snapshot.takeIf { !data.identity.isLoggingOut && !data.credentialRevoked }
        mutableState.value = state.value.copy(
            availability = if (visible != null) Availability.AVAILABLE else Availability.UNAVAILABLE,
            user = localUser(),
            installationId = data.installationId,
            associationId = visible?.associationId,
            externalId = visible?.user?.externalId,
            lastSyncedAt = data.lastSyncedAt.takeIf { visible != null },
            hasPendingChanges = !data.user.changes.isEmpty || data.events.isNotEmpty() || data.pendingDevice != null ||
                data.identity.isPending || data.liveActivities.requests.isNotEmpty(),
            pushOptedIn = data.device.optedIn,
            pushTokenRegistered = visible?.push?.tokenRegistered == true,
            pushRegistration = data.device.registration?.let { local ->
                visible?.push?.registration?.takeIf { it.status == local.status && it.errorCode == local.errorCode } ?: local
            } ?: visible?.push?.registration ?: PushRegistration(),
            lastError = lastError,
            identityChangePending = data.identity.isPending,
            identityVerification = visible?.identityVerification
        )
        mutableOpens.value = if (!data.identity.isLoggingOut && !data.credentialRevoked) data.opens else emptyList()
    }

    private fun report(code: String) {
        val error = SdkError(code, "SDK synchronization: $code")
        mutableState.value = state.value.copy(lastError = error)
        diagnostic(error)
    }

    private fun validate(snapshot: ServerState) {
        if (snapshot.installationId != data.installationId || snapshot.associationId.isBlank() || snapshot.user.id.isBlank()) {
            sdkFailure("INVALID_RESPONSE")
        }
    }

    private fun accept(snapshot: ServerState, transition: Boolean = false, updatePush: Boolean = true) {
        validate(snapshot)
        val previous = data.snapshot
        if (!transition && previous != null && previous.associationId != snapshot.associationId) {
            sdkFailure("ASSOCIATION_CHANGED")
        }
        if (!transition && previous != null && snapshot.revision < previous.revision) {
            sdkFailure("STALE_RESPONSE")
        }
        refreshRequested = false

        if (transition && foreground && previous != null && previous.associationId != snapshot.associationId) {
            pendingAppOpen = true
        }

        if (transition && previous != null && previous.associationId != snapshot.associationId) {
            data = data.copy(liveActivities = data.liveActivities.changeAssociation())
        }

        data = data.copy(snapshot = snapshot, lastSyncedAt = now(),
            device = if (data.pendingDevice != null || !updatePush) data.device else data.device.copy(optedIn = snapshot.push.optedIn))
    }

    /** Native lifecycle adapters call this; background synchronization never records an open. */
    suspend fun setForeground(active: Boolean) = mutex.withLock {
        if (foreground == active) {
            return@withLock
        }

        foreground = active

        if (active) {
            pendingAppOpen = true
            flushAppOpen()
            persist()
            wake()
        }
    }

    private fun flushAppOpen() {
        if (!foreground || !pendingAppOpen || data.identity.isPending || data.credentialRevoked) {
            return
        }

        val event = QueuedEvent(
            newId(), data.snapshot?.associationId,
            Event.Track(APP_OPENED_EVENT, JsonObject(emptyMap()), now())
        )

        if (addEvent(event)) {
            pendingAppOpen = false
        } else {
            report("QUEUE_FULL")
        }
    }

    /**
     * With a provider, login() fetches the token itself, and logins made without a
     * token (older app versions, or before the project used verification) are
     * verified on the next synchronization.
     */
    fun setIdentityTokenProvider(provider: IdentityTokenProvider?) {
        identityTokenProvider = provider
        verificationRetryAt = 0

        if (provider != null) {
            wake()
        }
    }

    private suspend fun provideToken(provider: IdentityTokenProvider, externalId: String): String? {
        var answered = false
        val token = try {
            withTimeoutOrNull(IDENTITY_PROVIDER_TIMEOUT) {
                provider(externalId).also { answered = true }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            logger.error("Identity token provider failed", e)
            throw SdkException(SdkError("IDENTITY_TOKEN_PROVIDER_FAILED", "The identity token provider failed"), e)
        }
        if (!answered) {
            throw SdkException(SdkError("IDENTITY_TOKEN_PROVIDER_FAILED", "The identity token provider did not answer"))
        }

        return token?.takeIf { it.isNotBlank() && it.length <= 4096 }
    }

    /** Writes rejected only because this login is unverified wait for verification instead of being dropped. */
    private fun TransportException.awaitingVerification(): TransportException? {
        if (code != "IDENTITY_VERIFICATION_REQUIRED" || identityTokenProvider == null) {
            return null
        }
        verificationRetryAt = 0

        return TransportException(code, true, 30_000, httpStatus)
    }

    private suspend fun verifyIdentity() {
        val (before, provider) = mutex.withLock {
            val snapshot = data.snapshot
            val provider = identityTokenProvider
            if (provider == null || snapshot == null || data.credentialRevoked || data.identity.isPending ||
                snapshot.user.externalId == null || snapshot.identityVerification !in setOf("none", "asserted") ||
                now() < verificationRetryAt) {
                return
            }
            verificationRetryAt = now() + IDENTITY_VERIFICATION_RETRY

            data to provider
        }
        val snapshot = before.snapshot!!
        val token = try {
            provideToken(provider, snapshot.user.externalId!!)
        } catch (e: SdkException) {
            mutex.withLock {
                verificationRetryAt = now() + IDENTITY_PROVIDER_RETRY
                report(e.error.code)
            }

            return
        } ?: return
        val response = try {
            transport.verifyIdentity(before.installationId, before.credential!!, newId(), snapshot.associationId, token)
        } catch (e: TransportException) {
            if (e.retryable || e.isUnauthorized()) {
                mutex.withLock { verificationRetryAt = 0 }
                throw e
            }
            // For example a token for a different user; ask the provider again later.
            mutex.withLock { report(e.code) }

            return
        }
        mutex.withLock {
            if (data.identity.isPending || data.snapshot?.associationId != response.associationId) {
                return
            }
            if (response.revision >= data.snapshot!!.revision) {
                accept(response)
            }
            persist()
        }
    }

    // All HTTP paths hold network, but acquire mutex only to capture/apply state.
    private suspend fun register() {
        val before = mutex.withLock {
            if (data.credentialRevoked && !data.identity.isLoggingOut) sdkFailure("UNAUTHENTICATED")
            if (data.credentialRevoked && data.identity.isLoggingOut && data.credential == null) {
                // Recovery itself can be revoked after a lost bootstrap response.
                data = StoredState(newId(), registrationSecret(), configurationId = data.configurationId,
                    identity = data.identity, device = data.device)
            }
            if (data.credential != null) return
            if (data.registrationBody == null) {
                data = data.copy(registrationBody = transport.registrationBody(data.installationId, data.registrationSecret))
            }
            // Also retry the save after an earlier write failure. Never submit an unsaved bootstrap body.
            if (data.registrationBody != null) store.save(data)
            data
        }
        val response = transport.register(before.installationId, before.registrationSecret, before.registrationBody)
        mutex.withLock {
            validate(response.state)
            if (response.installationCredential.isBlank()) {
                sdkFailure("INVALID_RESPONSE")
            }
            data = data.copy(credential = response.installationCredential,
                identity = if (before.snapshot == null && data.identity.isLoggingOut) IdentityState() else data.identity,
                events = data.events.map { if (it.associationId == null) it.copy(associationId = response.state.associationId) else it })
            accept(response.state, transition = true)
            flushAppOpen()
            persist()
        }
    }

    private suspend fun detach() {
        val before = mutex.withLock { data.takeIf { it.identity.isLoggingOut } } ?: return
        val response = try {
            transport.identity(before.installationId, before.credential!!,
                before.identity.transition!!.id, before.snapshot!!.associationId, null)
        } catch (error: TransportException) {
            if (error.httpStatus != 401 && error.code != "HTTP_401") {
                throw error
            }

            // A deleted subscriber or reset backend leaves an unusable installation credential.
            // Logout may bootstrap a new anonymous installation, but must never restore old user work.
            mutex.withLock {
                data = StoredState(
                    installationId = newId(),
                    registrationSecret = registrationSecret(),
                    configurationId = data.configurationId,
                    identity = data.identity,
                    device = data.device,
                    liveActivities = data.liveActivities.changeAssociation()
                )
                refreshRequested = true
                persist(lastError = null)
            }
            register()

            return
        }
        mutex.withLock {
            accept(response, transition = true)
            data = data.copy(identity = IdentityState(), pendingDevice = PendingDevice())
            flushAppOpen()
            persist()
        }
    }

    private suspend fun read() {
        val before = mutex.withLock { data }
        val response = transport.read(before.installationId, before.credential!!)
        mutex.withLock {
            accept(response)
            logger.debug("Backend push state: tokenRegistered=${response.push.tokenRegistered}, " +
                "status=${response.push.registration.status}, permission=${response.push.permission}, " +
                "optedIn=${response.push.optedIn}")
            persist()
        }
    }

    private suspend fun failure(error: Exception) = mutex.withLock {
        if (error is CancellationException) {
            throw error
        }
        if (error is TransportException && error.isUnauthorized()) {
            discardUserWork()
            pendingAppOpen = false
            data = data.copy(credentialRevoked = true, pendingDevice = null,
                snapshot = data.snapshot?.copy(user = SubscriberState("revoked")),
                identity = IdentityState(), liveActivities = LiveActivityStorage())
        }
        logger.error("SDK synchronization failed", error)
        report(when (error) {
            is TransportException -> if (error.isUnauthorized()) "UNAUTHENTICATED" else error.code
            is SdkException -> error.error.code
            else -> "LOCAL_FAILURE"
        })
        persist()
    }

    // Scheduling metadata shares the encrypted file, but only the coordinator interprets it.
    suspend fun retrySchedule(): RetrySchedule = mutex.withLock { data.retry }

    suspend fun saveRetrySchedule(retry: RetrySchedule) = mutex.withLock {
        data = data.copy(retry = retry)
        save()
    }

    suspend fun requestRefresh() = mutex.withLock {
        refreshRequested = true
        wake()
    }

    // Call while holding the network lock. Explicit refresh/login bypass automatic retry deadlines.
    private suspend fun beginSync(requireSettledIdentity: Boolean = false) = mutex.withLock {
        if (requireSettledIdentity) {
            data.identity.requireSettled()
        }

        mutableState.value = state.value.copy(
            syncing = true,
            lastError = state.value.lastError.takeIf { data.user.blocked || data.pendingDevice?.rejected == true }
        )
    }

    private suspend fun endSync() = withContext(NonCancellable) {
        mutex.withLock {
            mutableState.value = state.value.copy(syncing = false)
        }
    }

    suspend fun refresh(): SdkState = network.withLock {
        beginSync(requireSettledIdentity = true)

        try {
            register()
            read()
        } catch (e: Exception) {
            failure(e)
            throw e
        } finally {
            endSync()
        }

        state.value
    }

    suspend fun login(externalId: String, identityToken: String? = null) {
        require(externalId.isNotBlank() && externalId.length <= 255)
        require(identityToken == null || identityToken.length in 1..4096)
        // A pending login for this user is retried with the token it was started with.
        val provider = mutex.withLock {
            identityTokenProvider.takeIf {
                (data.identity.transition as? IdentityTransition.Login)?.externalId != externalId
            }
        }
        val token = identityToken ?: provider?.let { provideToken(it, externalId) }

        network.withLock { link(externalId, token) }
    }

    private suspend fun link(externalId: String, identityToken: String?) {
        try {
            register()
            detach()
            val before = mutex.withLock {
                data = data.copy(
                    identity = data.identity.beginLogin(
                        externalId, identityToken
                    )
                )
                persist()

                data
            }
            val login = before.identity.transition as IdentityTransition.Login
            val response = transport.identity(before.installationId, before.credential!!,
                login.id, before.snapshot!!.associationId, externalId, login.identityToken)
            mutex.withLock {
                validate(response)
                if (response.user.externalId != externalId) {
                    sdkFailure("INVALID_RESPONSE")
                }
                if (response.associationId != data.snapshot!!.associationId) {
                    discardUserWork()
                    data = data.copy(pendingDevice = PendingDevice())
                }
                accept(response, transition = true)
                data = data.copy(identity = IdentityState())
                flushAppOpen()
                persist(lastError = null)
            }
            wake()
        } catch (e: Exception) {
            if (e is TransportException && !e.retryable) {
                mutex.withLock {
                    data = data.copy(identity = data.identity.rejectLogin())
                }
            }
            failure(e)
            throw e
        }
    }

    private fun discardUserWork() {
        if (!data.user.changes.isEmpty || data.events.isNotEmpty()) {
            diagnostic(SdkError("STALE_ASSOCIATION", "Discarded pending work for the previous user"))
        }
        data = data.copy(
            user = data.user.discard(),
            events = emptyList(),
            opens = emptyList(),
            liveActivities = data.liveActivities.changeAssociation()
        )
    }

    suspend fun logout() = mutex.withLock {
        val identity = data.identity.beginLogout()
        discardUserWork()

        if (foreground) {
            pendingAppOpen = true
        }

        data = data.copy(identity = identity)
        persist(lastError = null)
        wake()
    }

    private suspend fun change(edit: UserChanges.(Long) -> UserChanges) = mutex.withLock {
        if (data.credentialRevoked) sdkFailure("UNAUTHENTICATED")
        data.identity.requireSettled()
        data = data.copy(user = data.user.edit(edit))
        persist(lastError = null)
        wake()
    }

    suspend fun setEmail(address: String, optedIn: Boolean) = change { version ->
        copy(email = EmailChange(version, address = address, optedIn = optedIn))
    }

    suspend fun removeEmail() = change { version ->
        copy(email = EmailChange(version, remove = true))
    }

    suspend fun setEmailOptedIn(enabled: Boolean) = change { version ->
        if (localUser().email == null) {
            sdkFailure("EMAIL_NOT_ADDED")
        }

        copy(email = (email ?: EmailChange(version)).copy(version = version, optedIn = enabled))
    }

    suspend fun setTags(tags: Map<String, JsonPrimitive?>) = change { version ->
        copy(tags = this.tags + tags.mapValues { TagChange(version, it.value) })
    }

    suspend fun track(name: String, properties: JsonObject, id: String): String = mutex.withLock {
        if (data.credentialRevoked) sdkFailure("UNAUTHENTICATED")
        data.identity.requireSettled()
        if (!addEvent(QueuedEvent(id, data.snapshot?.associationId, Event.Track(name, properties, now())))) {
            sdkFailure("QUEUE_FULL")
        }
        persist()
        wake()

        id
    }

    private fun addEvent(event: QueuedEvent, prioritizeOpen: Boolean = false): Boolean {
        if (data.events.any { it.id == event.id }) {
            return true
        }
        val events = (if (prioritizeOpen) listOf(event) + data.events else data.events + event).toMutableList()
        var discarded = false
        while (events.size > 1000 || wireJson.encodeToString(events).encodeToByteArray().size > 5 * 1024 * 1024) {
            // Preserve confirmed taps ahead of custom analytics, including app_opened.
            // Never evict another notification interaction to make room.
            val index = if (prioritizeOpen) events.indexOfFirst { it.event is Event.Track } else -1
            if (index == -1) return false
            events.removeAt(index)
            discarded = true
        }
        data = data.copy(events = events)
        if (discarded) report("EVENT_DISCARDED")

        return true
    }

    suspend fun setPushOptedIn(enabled: Boolean) = mutex.withLock {
        updateDevice(data.device.copy(optedIn = enabled), retryRejected = true)
    }

    suspend fun updateDevice(token: String? = null, status: PushPermissionStatus? = null) = mutex.withLock {
        if (status != null) {
            mutableState.value = state.value.copy(permission = status)
        }
        updateDevice(data.device.copy(
            token = token ?: data.device.token,
            registration = if (token != null) PushRegistration("registered") else data.device.registration,
            permission = if (state.value.permission.areNotificationsEnabled) "authorized" else "denied"
        ), retryRejected = token != null)
    }

    suspend fun updateMetadata(metadata: DeviceMetadata) = mutex.withLock {
        val previous = data.device.metadata
        val next = metadata.copy(
            appIdentifier = metadata.appIdentifier ?: previous?.appIdentifier,
            apnsEnvironment = metadata.apnsEnvironment ?: previous?.apnsEnvironment
        )
        if (data.snapshot != null &&
            (next.appIdentifier != previous?.appIdentifier || next.apnsEnvironment != previous?.apnsEnvironment)) {
            data = data.copy(routingMetadataPending = true, liveActivities = LiveActivityStorage(
                bindings = data.liveActivities.bindings.mapValues { (_, binding) -> binding.copy(stopped = true) }
            ))
        }
        updateDevice(data.device.copy(metadata = next))
    }

    suspend fun reportPushRegistrationFailure(code: String) = mutex.withLock {
        updateDevice(data.device.copy(registration = PushRegistration("failed", code)), retryRejected = true)
    }

    private suspend fun updateDevice(device: DeviceProperties, retryRejected: Boolean = false) {
        if (data.credentialRevoked) {
            data = data.copy(device = device, pendingDevice = null)
            persist()
            return
        }
        if (device == data.device && (!retryRejected || data.pendingDevice?.rejected != true)) {
            publish()

            return
        }
        data = data.copy(device = device, pendingDevice = PendingDevice(data.pendingDevice?.request))
        persist()
        wake()
    }

    private suspend fun syncPush() {
        val before = mutex.withLock {
            val pending = data.pendingDevice ?: return
            if (pending.rejected || data.identity.isLoggingOut) {
                return
            }
            val request = pending.request ?: PushRequest(newId(),
                data.snapshot!!.associationId, data.device)
            data = data.copy(pendingDevice = PendingDevice(request))
            persist()

            data
        }
        val request = before.pendingDevice!!.request!!
        try {
            logger.debug("Syncing push registration: tokenPresent=${request.device.token != null}, " +
                "status=${request.device.registration?.status ?: "unknown"}, permission=${request.device.permission}, " +
                "optedIn=${request.device.optedIn}")
            transport.push(before.installationId, before.credential!!, request)
            logger.debug("Backend acknowledged push registration")
            mutex.withLock {
                refreshRequested = true
                data = data.copy(
                    pendingDevice = if (data.device == request.device) null else PendingDevice(),
                    routingMetadataPending = data.routingMetadataPending && request.device.metadata != data.device.metadata
                )
                persist()
            }
        } catch (e: TransportException) {
            e.awaitingVerification()?.let { throw it }
            if (e.retryable || e.isUnauthorized()) {
                throw e
            }
            mutex.withLock {
                data = data.copy(pendingDevice = PendingDevice(rejected = data.device == request.device))
                report(e.code)
                persist()
            }
        }
    }

    private suspend fun syncUser(): Boolean {
        val before = mutex.withLock {
            if (!data.user.needsSync || data.identity.isLoggingOut) {
                return false
            }
            data = data.copy(user = data.user.capture(data.snapshot!!.associationId))
            persist()

            data
        }
        val request = before.user.request!!
        try {
            val response = transport.updateUser(before.installationId, before.credential!!, request)
            mutex.withLock {
                if (!data.identity.isLoggingOut) {
                    validate(response)
                    if (response.associationId != data.snapshot!!.associationId) {
                        sdkFailure("ASSOCIATION_CHANGED")
                    }
                    // A replay may return an older successful response after a newer refresh.
                    // Acknowledge it without rolling back the newer cache or device preference.
                    if (response.revision >= data.snapshot!!.revision) {
                        accept(response, updatePush = false)
                    }
                    data = data.copy(user = data.user.acknowledge(request))
                    persist(lastError = state.value.lastError.takeIf { data.pendingDevice?.rejected == true })
                }
            }
        } catch (e: TransportException) {
            e.awaitingVerification()?.let { throw it }
            if (e.retryable || e.isUnauthorized()) {
                throw e
            }
            mutex.withLock {
                if (!data.identity.isLoggingOut) {
                    data = data.copy(user = data.user.reject(before.user))
                    report(e.code)
                    persist()
                }
            }
        }

        return true
    }

    private suspend fun syncEvents() {
        repeat(50) {
            val before = mutex.withLock {
                if (data.identity.isLoggingOut) {
                    return
                }
                val valid = data.events.filter {
                    it.event.occurredAt >= now() - RETENTION && it.associationId == data.snapshot!!.associationId
                }
                if (valid.size != data.events.size) {
                    report("EVENT_DISCARDED")
                    data = data.copy(events = valid)
                    persist()
                }
                if (data.events.isEmpty()) {
                    return
                }

                data
            }
            val event = before.events.first()
            try {
                transport.sendEvent(before.installationId, before.credential!!, event)
            } catch (e: TransportException) {
                e.awaitingVerification()?.let { throw it }
            if (e.retryable || e.isUnauthorized()) {
                    throw e
                }
                mutex.withLock { report(e.code) }
            }
            mutex.withLock {
                data = data.copy(events = data.events.filterNot { it.id == event.id })
                persist()
            }
        }
    }

    /** Performs one pass. Scheduling and retry delays belong to SyncCoordinator. */
    suspend fun sync(): SyncResult = network.withLock {
        mutex.withLock {
            if (pendingAppOpen && foreground && !data.identity.isPending) {
                flushAppOpen()
                persist()
            }
        }

        beginSync()

        try {
            register()
            detach()
            if (mutex.withLock { data.identity.isLoggingIn }) {
                return@withLock SyncResult.Done
            }
            verifyIdentity()
            if (mutex.withLock { data.routingMetadataPending }) syncPush()
            syncLiveActivities()
            syncPush()
            val updated = syncUser()
            syncEvents()
            if (!updated && mutex.withLock { refreshRequested && !data.identity.isLoggingOut }) {
                read()
            }
            mutex.withLock {
                val pending = data.identity.isLoggingOut || data.pendingDevice?.rejected == false ||
                    data.user.needsSync || data.events.isNotEmpty() ||
                    (!data.routingMetadataPending && data.liveActivities.requests.isNotEmpty())

                if (pending) SyncResult.Pending else SyncResult.Done
            }
        } catch (e: Exception) {
            failure(e)

            if (e is TransportException && e.retryable) SyncResult.Retry(e.retryAfterMs) else SyncResult.Done
        } finally {
            endSync()
        }
    }

    suspend fun bindLiveActivity(activityId: String) = mutex.withLock {
        validateLiveActivityText(activityId)
        if (data.credentialRevoked) sdkFailure("UNAUTHENTICATED")
        data.identity.requireSettled()
        val association = data.snapshot?.associationId ?: sdkFailure("LIVE_ACTIVITY_NOT_READY")
        val binding = data.liveActivities.bindings[activityId]
        if (binding != null && (binding.associationId != association || binding.stopped)) {
            sdkFailure("STALE_LIVE_ACTIVITY")
        }
        if (binding == null) {
            if (data.liveActivities.bindings.size >= 1000) sdkFailure("QUEUE_FULL")
            data = data.copy(liveActivities = data.liveActivities.copy(
                bindings = data.liveActivities.bindings + (activityId to LiveActivityBinding(association, createdAt = now()))))
            persist()
        }
    }

    suspend fun liveActivity(kind: String, target: String, body: JsonObject) = mutex.withLock {
        if (data.credentialRevoked) sdkFailure("UNAUTHENTICATED")
        data.identity.requireSettled()
        val association = data.snapshot?.associationId
        if (kind != "start") {
            validateLiveActivityText(target)
            val current = association ?: sdkFailure("LIVE_ACTIVITY_NOT_READY")
            val binding = data.liveActivities.bindings[target]
            if (binding != null && (binding.associationId != current || (binding.stopped && kind != "exit"))) {
                sdkFailure("STALE_LIVE_ACTIVITY")
            }
            if (binding == null && data.liveActivities.bindings.size >= 1000) sdkFailure("QUEUE_FULL")
        }
        val request = LiveActivityRequest(newId(), kind, target, body, association)
        var live = data.liveActivities.enqueue(request)
        if (kind != "start") {
            live = live.copy(bindings = live.bindings + (target to LiveActivityBinding(association!!, kind == "exit",
                data.liveActivities.bindings[target]?.createdAt ?: now())))
        }
        data = data.copy(liveActivities = live)
        persist()
        wake()
    }

    private suspend fun syncLiveActivities() {
        // Bound each pass so frequently rotating tokens cannot starve other SDK work.
        repeat(32) {
            val before = mutex.withLock {
                if (data.identity.isPending || data.routingMetadataPending) return
                val live = data.liveActivities
                val first = live.requests.firstOrNull() ?: return
                val association = data.snapshot!!.associationId
                if (first.associationId != null && first.associationId != association) {
                    data = data.copy(liveActivities = live.copy(requests = live.requests.drop(1)))
                    persist()
                    return@withLock null
                }
                val captured = first.copy(associationId = association, attempted = true)
                data = data.copy(liveActivities = live.copy(requests = listOf(captured) + live.requests.drop(1)))
                persist()
                data
            }
            if (before == null) return@repeat
            val request = before.liveActivities.requests.first()
            try {
                transport.liveActivity(before.installationId, before.credential!!, request)
            } catch (error: TransportException) {
                if (error.retryable || error.isUnauthorized()) throw error
                mutex.withLock { report(error.code) }
            }
            mutex.withLock {
                data = data.copy(liveActivities = data.liveActivities.copy(
                    requests = data.liveActivities.requests.filterNot { it.id == request.id }))
                persist()
            }
        }
    }

    suspend fun acknowledgeOpen(id: String) = mutex.withLock {
        data = data.copy(opens = data.opens.filterNot { it.interactionId == id })
        persist()
    }

    suspend fun receive(payload: NotificationPayload): Boolean = mutex.withLock {
        if (!eligible(payload) || data.seenDeliveries.containsKey(payload.deliveryId)) {
            return@withLock false
        }
        data = data.copy(seenDeliveries = data.seenDeliveries + (payload.deliveryId to now()))
        interaction(payload, "received")
        persist()
        wake()

        true
    }

    suspend fun open(payload: NotificationPayload): Boolean = mutex.withLock {
        val rejection = ineligibleReason(payload)
        if (rejection != null) {
            report("NOTIFICATION_OPEN_$rejection")
            return@withLock false
        }
        val id = "open:${payload.deliveryId}"
        if (data.opens.none { it.interactionId == id }) {
            data = data.copy(opens = (data.opens + NotificationOpen(id, payload, now())).takeLast(100))
            interaction(payload, "opened")
            persist()
            wake()
        }

        true
    }

    /**
     * Records a tap on one of [payload]'s buttons. Returns null when [actionId] is not one of its actions,
     * the notification is ineligible (reported as `NOTIFICATION_ACTION_<reason>`), or this button of this
     * delivery was already recorded. Otherwise queues an "action" interaction and, for buttons that open the
     * app, adds a pending open with interactionId `action:<deliveryId>:<actionId>`.
     */
    suspend fun action(payload: NotificationPayload, actionId: String): NotificationActionEvent? = mutex.withLock {
        val action = payload.actions.firstOrNull { it.id == actionId }
        // A button tap is an explicit user choice on a notification still on screen, so it is not
        // rejected for expiry; iOS keeps notifications displayed past their TTL.
        val rejection = if (action == null) "UNKNOWN_ACTION" else ineligibleReason(payload, checkExpiry = false)
        if (action == null || rejection != null) {
            report("NOTIFICATION_ACTION_$rejection")
            return@withLock null
        }
        val id = "action:${payload.deliveryId}:$actionId"
        if (data.seenActions.containsKey(id)) {
            return@withLock null
        }
        val occurredAt = now()
        data = data.copy(seenActions = data.seenActions + (id to occurredAt))
        if (action.opensApp) {
            data = data.copy(opens = (data.opens + NotificationOpen(id, payload, occurredAt, actionId)).takeLast(100))
        }
        interaction(payload, "action", actionId)
        persist()
        wake()

        NotificationActionEvent(actionId, payload.deliveryId, payload, occurredAt)
    }

    suspend fun displayIfEligible(payload: NotificationPayload, display: () -> Unit) = mutex.withLock {
        if (eligible(payload)) {
            display()
        }
    }

    private fun eligible(payload: NotificationPayload): Boolean = ineligibleReason(payload) == null

    private fun ineligibleReason(payload: NotificationPayload, checkExpiry: Boolean = true): String? = when {
        payload.version != 1 -> "UNSUPPORTED_VERSION"
        data.credentialRevoked -> "CREDENTIAL_REVOKED"
        data.identity.isPending -> "IDENTITY_PENDING"
        !data.device.optedIn -> "OPTED_OUT"
        checkExpiry && payload.expiresAt <= now() -> "EXPIRED"
        payload.associationId != data.snapshot?.associationId -> "ASSOCIATION_MISMATCH"
        else -> null
    }

    // Event ids: received:<deliveryId>, opened:<deliveryId>, action:<deliveryId>:<actionId>.
    private fun interaction(payload: NotificationPayload, kind: String, actionId: String? = null) {
        val id = listOfNotNull(kind, payload.deliveryId, actionId).joinToString(":")
        if (!addEvent(QueuedEvent(id, payload.associationId,
                Event.Interaction(payload.deliveryId, kind, now(), actionId)), prioritizeOpen = kind != "received")) {
            report("QUEUE_FULL")
        }
    }
}
