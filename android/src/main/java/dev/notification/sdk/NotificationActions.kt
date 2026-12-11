package dev.notification.sdk

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeout

/**
 * Runs app code for a tap on a button with `opensApp = false`. The app is not brought to the
 * foreground. The tap is already recorded when this runs. Keep the work short: the whole tap,
 * including this handler, has about 9 seconds; queue longer work with WorkManager.
 */
typealias BackgroundActionHandler = suspend (NotificationActionEvent) -> Unit

/** Total time for verifying, recording and handling a background button tap (goAsync allows about 10 s). */
internal const val BACKGROUND_ACTION_BUDGET_MILLIS = 9_000L

/**
 * Receives taps on buttons that do not open the app. Not exported: only the SDK's own immutable
 * PendingIntents reach it, and each intent is also signature-checked.
 */
class NotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val raw = intent.getStringExtra(NotificationPresenter.EXTRA_PAYLOAD) ?: return
        val signature = intent.getStringExtra(NotificationPresenter.EXTRA_SIGNATURE) ?: return
        val actionId = intent.getStringExtra(NotificationPresenter.EXTRA_ACTION_ID) ?: return
        val pending = goAsync()
        val launched = NotificationDev.launchBackgroundAction(raw, signature, actionId) { pending.finish() }
        if (!launched) {
            android.util.Log.w("NotificationDev", "Notification button ignored: call NotificationDev.initialize in Application.onCreate")
            pending.finish()
        }
    }
}

/**
 * Routes a verified activity intent: a body tap ([actionId] null) is an open; a button tap is recorded
 * only as an action (which itself queues the pending open), never also as an open.
 */
internal suspend fun recordActivityTap(
    payload: NotificationPayload,
    actionId: String?,
    open: suspend (NotificationPayload) -> Boolean,
    record: suspend (NotificationPayload, String) -> NotificationActionEvent?,
    cancel: (NotificationPayload) -> Unit
): Boolean = if (actionId == null) {
    open(payload)
} else {
    processActionTap(payload, actionId, record, background = {}, cancel = cancel) != null
}

/**
 * Removes the notification first (buttons do not auto-cancel it), then records the tap on [actionId]
 * and runs [background] only for a newly recorded tap on a button with `opensApp = false`.
 *
 * Cancelling before the handler runs matters: the cancel removes by tag, so a late cancel could
 * remove a newer notification that replaced this one under the same collapse ID.
 */
internal suspend fun processActionTap(
    payload: NotificationPayload,
    actionId: String,
    record: suspend (NotificationPayload, String) -> NotificationActionEvent?,
    background: suspend (NotificationActionEvent) -> Unit,
    cancel: (NotificationPayload) -> Unit
): NotificationActionEvent? {
    cancel(payload)

    val event = record(payload, actionId) ?: return null

    if (payload.actions.firstOrNull { it.id == actionId }?.opensApp == false) {
        background(event)
    }

    return event
}

/**
 * Runs the registered background handler within [timeoutMillis], waiting for a late registration
 * inside the same budget. Failures and timeouts are reported, never thrown.
 */
internal suspend fun runBackgroundHandler(
    event: NotificationActionEvent,
    handler: StateFlow<BackgroundActionHandler?>,
    timeoutMillis: Long,
    report: (SdkError, Throwable?) -> Unit
) {
    try {
        withTimeout(timeoutMillis.coerceAtLeast(1)) {
            val registered = handler.value ?: handler.filterNotNull().first()
            registered(event)
        }
    } catch (error: TimeoutCancellationException) {
        report(SdkError(
            if (handler.value == null) "BACKGROUND_ACTION_UNHANDLED" else "BACKGROUND_ACTION_TIMEOUT",
            if (handler.value == null) "No background action handler was registered"
            else "Background action handler exceeded its time limit"
        ), null)
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        report(SdkError("BACKGROUND_ACTION_FAILED", "Background action handler failed"), error)
    }
}
