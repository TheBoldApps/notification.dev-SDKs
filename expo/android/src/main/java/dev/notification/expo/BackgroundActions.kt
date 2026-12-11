package dev.notification.expo

import android.content.Context
import android.content.Intent
import com.facebook.react.HeadlessJsTaskService
import com.facebook.react.bridge.Arguments
import com.facebook.react.jstasks.HeadlessJsTaskConfig
import dev.notification.sdk.NotificationActionEvent
import dev.notification.sdk.NotificationDev
import kotlinx.coroutines.CompletableDeferred
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Runs JavaScript `NotificationDev.onBackgroundAction` handlers through Headless JS. The native SDK
 * calls [run] for each tap on a button with `opensApp = false`, and cancels it when its ~9 s budget
 * for the whole tap passes; this bridge adds no second timeout.
 */
internal object BackgroundActionBridge {
    /** Must match BACKGROUND_ACTION_TASK in src/backgroundActions.ts. */
    const val TASK = "NotificationDevBackgroundAction"
    const val EXTRA_ID = "dev.notification.expo.background_action.id"
    const val EXTRA_EVENT = "dev.notification.expo.background_action.event"
    const val EXTRA_DEADLINE = "dev.notification.expo.background_action.deadline"

    /** The native SDK's budget for a whole background tap; bounds how long JavaScript waits for a late handler. */
    private const val SDK_BUDGET_MILLIS = 9_000L

    private val json = Json { encodeDefaults = true }
    private val pending = ConcurrentHashMap<String, CompletableDeferred<String?>>()

    private const val PREFERENCES = "dev.notification.expo.background_actions"
    private const val ENABLED = "enabled"

    /**
     * Installs the SDK handler only if JavaScript registered one on an earlier launch. Without this,
     * every background tap would start Headless JS and wait out the budget in apps that never use it.
     */
    fun installIfEnabled(context: Context) {
        val enabled = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).getBoolean(ENABLED, false)
        install(context.applicationContext, enabled)
    }

    /** Called by JavaScript `onBackgroundAction`; remembered for the next cold start. */
    fun setEnabled(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).edit().putBoolean(ENABLED, enabled).apply()
        install(context.applicationContext, enabled)
    }

    private fun install(application: Context, enabled: Boolean) {
        NotificationDev.onBackgroundAction(if (enabled) { event -> run(application, event) } else null)
    }

    fun isPending(id: String) = pending.containsKey(id)

    val hasPending get() = pending.isNotEmpty()

    /** Starts the Headless JS task and suspends until JavaScript reports completion through [complete]. */
    suspend fun run(context: Context, event: NotificationActionEvent) {
        val id = UUID.randomUUID().toString()
        val done = CompletableDeferred<String?>()
        pending[id] = done
        try {
            val deadline = minOf(event.occurredAt, System.currentTimeMillis()) + SDK_BUDGET_MILLIS
            val intent = Intent(context, NotificationDevBackgroundActionService::class.java)
                .putExtra(EXTRA_ID, id)
                .putExtra(EXTRA_EVENT, json.encodeToString(event))
                .putExtra(EXTRA_DEADLINE, deadline)
            // Notification action broadcasts are temporarily allowed to start services from the background.
            checkNotNull(context.startService(intent)) { "NotificationDevBackgroundActionService is missing from the manifest" }
            done.await()?.let { throw BackgroundActionFailed(it) }
        } finally {
            pending.remove(id)
        }
    }

    /** Called by JavaScript (`completeBackgroundAction`); [error] is null on success. Late answers are ignored. */
    fun complete(id: String, error: String?) {
        pending.remove(id)?.complete(error)
    }
}

internal class BackgroundActionFailed(message: String) : Exception(message)

/**
 * Starts the SDK-owned Headless JS task for a background button tap, in the running React instance
 * or in one started only for the tap. Not exported; started only by [BackgroundActionBridge].
 */
class NotificationDevBackgroundActionService : HeadlessJsTaskService() {
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val result = super.onStartCommand(intent, flags, startId)
        // A redelivered or stale request has no waiting tap; don't keep the service (and wake lock) alive.
        if (result == START_NOT_STICKY && !BackgroundActionBridge.hasPending) stopSelf(startId)
        return START_NOT_STICKY
    }

    override fun getTaskConfig(intent: Intent?): HeadlessJsTaskConfig? {
        val extras = intent?.extras ?: return null
        val id = extras.getString(BackgroundActionBridge.EXTRA_ID) ?: return null
        val event = extras.getString(BackgroundActionBridge.EXTRA_EVENT) ?: return null
        if (!BackgroundActionBridge.isPending(id)) return null
        val deadline = extras.getLong(BackgroundActionBridge.EXTRA_DEADLINE)
        val data = Arguments.createMap().apply {
            putString("id", id)
            putString("json", event)
            putDouble("deadline", deadline.toDouble())
        }
        // The timeout only releases the task and wake lock after a handler that never settles;
        // the SDK has already cancelled the tap by then. Taps can arrive while the app is open.
        val timeout = (deadline - System.currentTimeMillis()).coerceAtLeast(1_000L)
        return HeadlessJsTaskConfig(BackgroundActionBridge.TASK, data, timeout, true)
    }
}
