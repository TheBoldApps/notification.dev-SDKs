package dev.notification.sdk

import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class NotificationActionsTest {
    private val payload = NotificationPayload(deliveryId = "delivery-1", associationId = "account",
        expiresAt = 100, title = "Title", body = "Body", actions = listOf(
            NotificationAction("reply", "Reply"),
            NotificationAction("archive", "Archive", opensApp = false),
            NotificationAction("approve", "Approve", opensApp = false, requiresUnlock = true),
            NotificationAction("later", "Later"),
        ))

    @Test fun androidShowsOnlyTheFirstThreeButtonsWithDistinctIntents() {
        val specs = notificationActionSpecs(payload)

        assertEquals(listOf("reply", "archive", "approve"), specs.map { it.action.id })
        assertEquals(specs.size, specs.map { it.uri }.toSet().size)
        assertEquals(specs.size, specs.map { it.requestCode }.toSet().size)
        assertEquals("notification-dev://open/delivery-1/reply", specs[0].uri)
        assertEquals("notification-dev://action/delivery-1/archive", specs[1].uri)
        // Different deliveries never share a button PendingIntent.
        val other = notificationActionSpecs(payload.copy(deliveryId = "delivery-2"))
        assertTrue(specs.map { it.uri }.intersect(other.map { it.uri }.toSet()).isEmpty())
        assertTrue(notificationActionSpecs(payload.copy(actions = emptyList())).isEmpty())
    }

    @Test fun requiresUnlockSetsAuthenticationRequired() {
        assertEquals(listOf(false, false, true), notificationActionSpecs(payload).map { it.authenticationRequired })
    }

    @Test fun signaturesBindTheActionId() {
        val signer = IntentSigner { SecretKeySpec(ByteArray(32) { it.toByte() }, "HmacSHA256") }
        val raw = """{"deliveryId":"delivery-1"}"""
        val body = signer.sign(raw)
        val button = signer.sign(raw, "archive")

        assertTrue(signer.verify(raw, null, body))
        assertTrue(signer.verify(raw, "archive", button))
        assertFalse(signer.verify(raw, "approve", button))
        assertFalse(signer.verify(raw, "archive", body))
        assertFalse(signer.verify(raw, null, button))
        assertFalse(signer.verify("""{"deliveryId":"delivery-2"}""", "archive", button))
        assertFalse(signer.verify(raw + "archive", null, button))
    }

    @Test fun activityIntentsRouteBodyTapsToOpenAndButtonsToActions() = runTest {
        val opened = mutableListOf<String>()
        val recorded = mutableListOf<String>()
        val cancelled = mutableListOf<String>()
        val open: suspend (NotificationPayload) -> Boolean = { opened += it.deliveryId; true }
        val record: suspend (NotificationPayload, String) -> NotificationActionEvent? = { p, id ->
            recorded += id
            NotificationActionEvent(id, p.deliveryId, p, 1)
        }

        assertTrue(recordActivityTap(payload, null, open, record) { cancelled += it.deliveryId })
        assertEquals(listOf("delivery-1"), opened)
        assertTrue(recorded.isEmpty() && cancelled.isEmpty())

        assertTrue(recordActivityTap(payload, "reply", open, record) { cancelled += it.deliveryId })
        assertEquals(listOf("delivery-1"), opened)
        assertEquals(listOf("reply"), recorded)
        assertEquals(listOf("delivery-1"), cancelled)

        assertFalse(recordActivityTap(payload, "reply", open, { _, _ -> null }) { cancelled += it.deliveryId })
        assertEquals(2, cancelled.size)
    }

    @Test fun backgroundCodeRunsOnlyForNewBackgroundTapsAndTheNotificationIsAlwaysRemoved() = runTest {
        val handled = mutableListOf<String>()
        val cancelled = mutableListOf<String>()
        val record: suspend (NotificationPayload, String) -> NotificationActionEvent? = { p, id ->
            NotificationActionEvent(id, p.deliveryId, p, 1)
        }

        processActionTap(payload, "archive", record, { handled += it.actionId }) { cancelled += it.deliveryId }
        processActionTap(payload, "reply", record, { handled += it.actionId }) { cancelled += it.deliveryId }
        processActionTap(payload, "archive", { _, _ -> null }, { handled += it.actionId }) { cancelled += it.deliveryId }
        assertEquals(listOf("archive"), handled)
        assertEquals(3, cancelled.size)

        assertThrows(IllegalStateException::class.java) {
            kotlinx.coroutines.runBlocking {
                processActionTap(payload, "archive", record, { error("boom") }) { cancelled += it.deliveryId }
            }
        }
        assertEquals(4, cancelled.size)
    }

    @Test fun backgroundHandlerRunsAndReportsFailuresAndTimeouts() = runTest {
        val event = NotificationActionEvent("archive", "delivery-1", payload, 1)
        val reports = mutableListOf<String>()
        val report: (SdkError, Throwable?) -> Unit = { error, _ -> reports += error.code }
        val received = CompletableDeferred<NotificationActionEvent>()

        runBackgroundHandler(event, MutableStateFlow<BackgroundActionHandler?>({ received.complete(it) }), 1_000, report)
        assertEquals(event, received.await())

        runBackgroundHandler(event, MutableStateFlow<BackgroundActionHandler?>({ error("boom") }), 1_000, report)
        runBackgroundHandler(event, MutableStateFlow<BackgroundActionHandler?>({ awaitCancellation() }),
            BACKGROUND_ACTION_BUDGET_MILLIS, report)
        runBackgroundHandler(event, MutableStateFlow(null), 1_000, report)
        assertEquals(listOf("BACKGROUND_ACTION_FAILED", "BACKGROUND_ACTION_TIMEOUT", "BACKGROUND_ACTION_UNHANDLED"), reports)
    }

    @Test fun backgroundHandlerRegisteredDuringTheTapStillRuns() = runTest {
        val event = NotificationActionEvent("archive", "delivery-1", payload, 1)
        val handler = MutableStateFlow<BackgroundActionHandler?>(null)
        val received = CompletableDeferred<String>()
        val run = async { runBackgroundHandler(event, handler, 5_000) { error, _ -> fail(error.code) } }

        delay(1_000)
        handler.value = { received.complete(it.actionId) }
        run.await()
        assertEquals("archive", received.await())
    }

    @Test fun backgroundHandlerCanBeSetBeforeInitialization() {
        assertFalse(NotificationDev.isInitialized)
        NotificationDev.onBackgroundAction { action -> delay(1); action.actionId }
        NotificationDev.onBackgroundAction(null)
    }
}
