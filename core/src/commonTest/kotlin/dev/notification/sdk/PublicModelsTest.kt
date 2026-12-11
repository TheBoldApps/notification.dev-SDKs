package dev.notification.sdk

import kotlin.test.*
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*

class PublicModelsTest {
    @Test
    fun configurationDefaultsToHostedApiAndPreservesOverrides() {
        assertEquals("https://app.notification.dev/", CoreConfig("project").baseUrl)
        assertEquals("http://localhost:3000/", CoreConfig("project", "http://localhost:3000/", allowHttp = true).baseUrl)
    }

    @Test
    fun snapshotPreservesMixedTagsNullEmailAndLongRevision() {
        val json = """{
            "installationId":"installation","associationId":"association",
            "user":{"id":"user","externalId":null,"email":null,
                "tags":{"text":"value","count":42,"enabled":true,"decimal":1.25}},
            "push":{"optedIn":true,"tokenRegistered":false,"permission":"future_permission","registration":{"status":"unknown","errorCode":null,"updatedAt":null}},
            "revision":9007199254740991,"updatedAt":"2026-09-18T00:00:00Z"
        }"""
        val state = wireJson.decodeFromString<ServerState>(json)

        assertNull(state.user.email)
        assertNull(state.user.externalId)
        assertEquals(9007199254740991L, state.revision)
        assertEquals("future_permission", state.push.permission)
        assertEquals(JsonPrimitive(true), state.user.tags["enabled"])
        assertEquals(JsonPrimitive(42), state.user.tags["count"])
        assertEquals(JsonPrimitive(1.25), state.user.tags["decimal"])
        assertEquals(wireJson.parseToJsonElement(json), wireJson.encodeToJsonElement(state))
    }

    @Test
    fun notificationPreservesNestedJsonAndEpochMilliseconds() {
        val json = """{
            "version":1,"deliveryId":"delivery","associationId":"association",
            "expiresAt":1900000000000,"title":"Title","body":"Body",
            "data":{"nested":{"items":[1,true,null,"text"]}},"deepLink":null
        }"""
        val payload = wireJson.decodeFromString<NotificationPayload>(json)

        assertEquals(1900000000000L, payload.expiresAt)
        assertEquals(wireJson.parseToJsonElement(json), wireJson.encodeToJsonElement(payload))
    }

    @Test
    fun persistedSnapshotsStillDecodeWithCompatibilityDefaults() {
        val state = wireJson.decodeFromString<ServerState>(
            """{"installationId":"i","associationId":"a","user":{"id":"u"},"revision":1,"updatedAt":"now"}"""
        )

        assertEquals(SubscriberState("u"), state.user)
        assertEquals(PushSubscription(), state.push)

        val registration = Registration("credential", state)

        assertEquals(registration, wireJson.decodeFromString<Registration>(wireJson.encodeToString(registration)))
    }

    @Test
    fun notificationActionsRoundTripWithDocumentedDefaults() {
        val json = """{
            "version":1,"deliveryId":"delivery","associationId":"association",
            "expiresAt":1900000000000,"title":"Title","body":"Body","data":{},"deepLink":null,
            "actions":[{"id":"view","title":"View"},
                {"id":"archive","title":"Archive","deepLink":"example://a","opensApp":false,"destructive":true,"requiresUnlock":true}]
        }"""
        val payload = wireJson.decodeFromString<NotificationPayload>(json)

        assertEquals(NotificationAction("view", "View"), payload.actions[0])
        assertEquals(NotificationAction("view", "View", null, opensApp = true, destructive = false, requiresUnlock = false), payload.actions[0])
        assertEquals(NotificationAction("archive", "Archive", "example://a", opensApp = false, destructive = true, requiresUnlock = true), payload.actions[1])
        assertEquals(payload, wireJson.decodeFromString<NotificationPayload>(wireJson.encodeToString(payload)))
        assertEquals(emptyList(), wireJson.decodeFromString<NotificationPayload>(
            """{"deliveryId":"d","associationId":"a","expiresAt":1,"title":"t","body":"b"}""").actions)
        assertFalse(wireJson.encodeToJsonElement(payload.copy(actions = emptyList())).jsonObject.containsKey("actions"))

        val open = NotificationOpen("action:delivery:view", payload, 5, actionId = "view")
        assertEquals(open, wireJson.decodeFromString<NotificationOpen>(wireJson.encodeToString(open)))
        assertNull(wireJson.decodeFromString<NotificationOpen>(
            wireJson.encodeToString(NotificationOpen("open:delivery", payload, 5))).actionId)

        val event = NotificationActionEvent("archive", "delivery", payload, 7)
        val encoded = wireJson.encodeToJsonElement(event).jsonObject
        assertEquals(setOf("actionId", "deliveryId", "notification", "occurredAt"), encoded.keys)
        assertEquals(event, wireJson.decodeFromJsonElement<NotificationActionEvent>(encoded))
    }
}
