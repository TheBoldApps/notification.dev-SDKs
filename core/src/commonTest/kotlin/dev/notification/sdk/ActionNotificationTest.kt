package dev.notification.sdk

import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class ActionNotificationTest {
    private fun <T> withClient(block: (CoreClient) -> T): T {
        val config = CoreConfig("project")
        val storage = object : SecureStorage {
            override suspend fun load(): String? = null
            override suspend fun save(state: String) {}
        }
        val client = CoreClient(config, storage, HttpTransport(config, client = MockEngine { respond("{}") }))

        return try { block(client) } finally { client.close() }
    }

    private fun decode(client: CoreClient, actions: String) = client.decodeNotification(
        """{"deliveryId":"d","associationId":"a","expiresAt":1,"title":"Original title","body":"Original body","actions":$actions}""")!!

    @Test fun malformedActionsFallBackWithoutLosingTheDelivery() = withClient { client ->
        for (actions in listOf("{}", "42", "null", "\"view\"", "[]", "[null]", "[42]", """[{"id":"view"}]""",
            """[{"id":"view","title":" "}]""", """[{"id":"View","title":"View"}]""", """[{"id":"","title":"View"}]""",
            """[{"id":"${"a".repeat(65)}","title":"View"}]""", """[{"id":"a b","title":"View"}]""",
            """[{"id":"view","title":"View","opensApp":"yes"}]""", """[{"id":"view","title":"View","deepLink":42}]""")) {
            val notification = decode(client, actions)
            assertEquals("d", notification.deliveryId, actions)
            assertEquals("Original title", notification.title)
            assertTrue(notification.actions.isEmpty(), actions)
        }
    }

    @Test fun invalidAndRepeatedButtonsAreDroppedAndAtMostFourKept() = withClient { client ->
        val notification = decode(client, """[
            {"id":"bad id","title":"Dropped"},
            {"id":"one","title":"One","futureField":true},
            {"id":"one","title":"Repeated"},
            {"id":"two","title":""},
            {"id":"two","title":"Two","opensApp":false},
            {"id":"three_3","title":"Three","destructive":true},
            {"id":"four-4","title":"Four","requiresUnlock":true,"deepLink":"example://four"},
            {"id":"five","title":"Five"}
        ]""")

        assertEquals(listOf(
            NotificationAction("one", "One"),
            NotificationAction("two", "Two", opensApp = false),
            NotificationAction("three_3", "Three", destructive = true),
            NotificationAction("four-4", "Four", deepLink = "example://four", requiresUnlock = true)
        ), notification.actions)
        assertEquals(notification, client.decodeNotification(client.encodeNotification(notification)))
    }
}
