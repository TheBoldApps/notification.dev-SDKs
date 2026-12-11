package dev.notification.sdk

import kotlin.test.*
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject

class StoredStateDecodingTest {
    @Test
    fun pendingWorkAndIdentityRoundTripWithoutChangingRequestIds() {
        for (transition in listOf(IdentityTransition.Login("login", "account"), IdentityTransition.Logout("logout"))) {
            val state = StoredState(
                "installation", "secret", credential = "credential",
                identity = IdentityState(transition),
                user = PendingUser(changes = UserChanges(email = EmailChange(1, address = "a@example.com", optedIn = true))),
                events = listOf(QueuedEvent("event", "association", Event.Track("purchase", JsonObject(emptyMap()), 10))),
                pendingDevice = PendingDevice(PushRequest("push", "association", DeviceProperties(token = "token"))),
                retry = RetrySchedule(2, 12345)
            )

            assertEquals(state, decodeStoredState(wireJson.encodeToString(state)))
        }
    }

    @Test
    fun serializedAmbiguousLoginKeepsIdentityGuardAfterRestart() = runTest {
        val original = StoredState("installation", "secret", identity = IdentityState(IdentityTransition.Login("request", "account")))
        val store = MemoryStore().apply { value = decodeStoredState(wireJson.encodeToString(original)) }
        val transport = FakeTransport()
        val engine = Engine(store, transport)
        engine.start()

        val error = assertFailsWith<SdkException> { engine.logout() }
        assertEquals("IDENTITY_CHANGE_PENDING", error.error.code)
        engine.login("account")
        assertEquals(setOf("request"), transport.identityResponses.keys)
    }

    @Test
    fun stateStoredBeforeNotificationActionsStillDecodes() {
        val notification = """{"version":1,"deliveryId":"d","associationId":"a","expiresAt":1,"title":"t","body":"b","data":{},"deepLink":null}"""
        val state = decodeStoredState("""{"installationId":"installation","registrationSecret":"secret",
            "events":[{"id":"opened:d","associationId":"a","event":{"type":"dev.notification.sdk.Event.Interaction","deliveryId":"d","kind":"opened","occurredAt":5}}],
            "opens":[{"interactionId":"open:d","notification":$notification,"openedAt":5}],
            "seenDeliveries":{"d":5}}""")

        assertNull(state.opens.single().actionId)
        assertEquals(emptyList(), state.opens.single().notification.actions)
        assertEquals(Event.Interaction("d", "opened", 5), state.events.single().event)
        assertNull((state.events.single().event as Event.Interaction).actionId)
        assertEquals(emptyMap(), state.seenActions)

        val withAction = state.copy(
            events = listOf(QueuedEvent("action:d:view", "a", Event.Interaction("d", "action", 6, "view"))),
            opens = state.opens + NotificationOpen("action:d:view", state.opens.single().notification, 6, "view"),
            seenActions = mapOf("action:d:view" to 6L)
        )
        assertEquals(withAction, decodeStoredState(wireJson.encodeToString(withAction)))
    }

    @Test
    fun malformedStateFailsInsteadOfCreatingAnotherIdentity() {
        assertFails { decodeStoredState("{}") }
        assertFails { decodeStoredState("invalid") }
    }
}
