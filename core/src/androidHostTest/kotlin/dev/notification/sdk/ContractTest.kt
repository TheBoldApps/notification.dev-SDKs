package dev.notification.sdk

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.*
import org.junit.Test

class ContractTest {
    @Test fun liveActivityTransportUsesInstallationAuthAssociationAndStableKeys() = runTest {
        MockWebServer().use { server ->
            val transport = HttpTransport(CoreConfig("project", server.url("/prefix/").toString(), allowHttp = true))
            try {
                val start = buildJsonObject {
                    put("activityType", "DeliveryAttributes")
                    put("providerConfigurationId", "provider")
                    put("enabled", false)
                    put("token", JsonNull)
                }
                val requests = listOf(
                    LiveActivityRequest("start-key", "start", "provider:type", start, "association"),
                    LiveActivityRequest("enter-key", "enter", "order:1", buildJsonObject {
                        put("token", "00ff"); put("registrationToken", "grant")
                    }, "association"),
                    LiveActivityRequest("rotate-key", "enter", "order:1", buildJsonObject { put("token", "0011") }, "association"),
                    LiveActivityRequest("exit-key", "exit", "order:1", JsonObject(emptyMap()), "association")
                )
                for (request in requests) {
                    server.enqueue(MockResponse().setBody("""{"success":true}"""))
                    transport.liveActivity("installation", "credential", request)
                    val sent = server.takeRequest()
                    assertEquals("Bearer credential", sent.getHeader("Authorization"))
                    assertEquals(request.id, sent.getHeader("Idempotency-Key"))
                    assertEquals(if (request.kind == "exit") "DELETE" else "PUT", sent.method)
                    val suffix = if (request.kind == "start") "live-activity-start-token" else "live-activities/order:1"
                    assertEquals("/prefix/v1/sdk/installations/installation/$suffix", sent.path)
                    assertEquals(JsonObject(request.body + ("associationId" to JsonPrimitive("association"))),
                        wireJson.parseToJsonElement(sent.body.readUtf8()))
                }
            } finally { transport.close() }
        }
    }

    @Test fun subscriptionRejectionPreservesBackendErrorCode() = runTest {
        MockWebServer().use { server ->
            val transport = HttpTransport(CoreConfig("project", server.url("/").toString(), allowHttp = true))
            server.enqueue(MockResponse().setResponseCode(409).setBody("""{"code":"PROVIDER_CONFIGURATION_REQUIRED","message":"Exactly one active matching provider configuration is required.","requestId":"test"}"""))

            try {
                transport.push("i", "c", PushRequest("op", "a", DeviceProperties(token = "token")))
                fail("Expected subscription rejection")
            } catch (error: TransportException) {
                assertEquals("PROVIDER_CONFIGURATION_REQUIRED", error.code)
                assertEquals(409, error.httpStatus)
                assertFalse(error.retryable)
            }
        }
    }

    @Test fun unusableErrorBodiesFallBackToHttpStatus() {
        for (body in listOf("", "not json", "{}", "[]", """{"code":null}""", """{"code":409}""", """{"code":" "}""")) {
            assertEquals("HTTP_409", httpErrorCode(body, 409))
        }
    }

    @Test fun documentedFixturesDecodeUsingPublicModels() {
        val state = wireJson.decodeFromString<ServerState>(javaClass.getResource("/state.example.json")!!.readText())
        val push = wireJson.decodeFromString<NotificationPayload>(javaClass.getResource("/notification.example.json")!!.readText())
        assertEquals("premium", state.user.tags.getValue("plan").content)
        assertEquals(state.associationId, push.associationId)
        assertNotNull(state.user.email)
    }

    @Test fun actionsFixtureDecodesUsingPublicAndGeneratedModels() {
        val json = javaClass.getResource("/notification.actions.example.json")!!.readText()
        val push = wireJson.decodeFromString<NotificationPayload>(json)
        val generated = wireJson.decodeFromString<dev.notification.sdk.generated.model.NotificationPayload>(json)
        val config = CoreConfig("project")
        val client = CoreClient(config, object : SecureStorage {
            override suspend fun load(): String? = null
            override suspend fun save(state: String) {}
        }, HttpTransport(config))

        try {
            assertEquals(push, client.decodeNotification(json))
        } finally { client.close() }
        assertEquals(listOf("track", "mark_received", "cancel"), push.actions.map { it.id })
        assertEquals(generated.actions!!.map { it.id }, push.actions.map { it.id })
        assertEquals(NotificationAction("track", "Track order", "example://orders/order-123/tracking"), push.actions[0])
        assertFalse(push.actions[1].opensApp)
        assertTrue(push.actions[2].destructive && push.actions[2].requiresUnlock && !push.actions[2].opensApp)
    }

    @Test fun transportUsesSingleUserPatchWithoutIdentityProof() = runTest {
        MockWebServer().use { server ->
            server.start()
            val transport = HttpTransport(CoreConfig("project", server.url("/").toString(), allowHttp = true))
            val snapshot = ServerState("installation", "association", SubscriberState("user", tags = mapOf("plan" to JsonPrimitive("premium"))), revision = 3, updatedAt = "2026-09-18T00:00:00Z")
            server.enqueue(MockResponse().setBody(wireJson.encodeToString(snapshot)))
            assertEquals(snapshot, transport.read("installation", "credential"))
            val get = server.takeRequest(); assertEquals("GET", get.method)
            assertEquals("/v1/sdk/installations/installation", get.path)
            assertEquals("Bearer credential", get.getHeader("Authorization"))
            server.enqueue(MockResponse().setBody(wireJson.encodeToString(snapshot)))
            val changes = UserChanges(EmailChange(1, address = "a@example.com", optedIn = false),
                mapOf("plan" to TagChange(1, JsonPrimitive("premium")), "removed" to TagChange(1, null)))
            assertEquals(snapshot, transport.updateUser("installation", "credential",
                UserRequest("op", "association", changes)))
            val patch = server.takeRequest()
            assertEquals("PATCH", patch.method)
            assertEquals("/v1/sdk/installations/installation/user", patch.path)
            assertNull(patch.getHeader("X-Identity-Token"))
            assertEquals("op", patch.getHeader("Idempotency-Key"))
            assertEquals(wireJson.parseToJsonElement("""{"associationId":"association","email":{"address":"a@example.com","optedIn":false},"tags":{"plan":"premium"},"removeTags":["removed"]}"""),
                wireJson.parseToJsonElement(patch.body.readUtf8()))

        }
    }
    @Test fun operationRejectionInsideSuccessfulHttpIsNotTreatedAsSuccess() = runTest {
        MockWebServer().use { server ->
            val transport = HttpTransport(CoreConfig("project", server.url("/").toString(), allowHttp = true))
            server.enqueue(MockResponse().setBody("""{"results":[{"operationId":"op","succeeded":false,"code":"STALE_ASSOCIATION","retryable":false}]}"""))
            try { transport.sendEvent("i", "c", QueuedEvent("op", "a", Event.Track("test", JsonObject(emptyMap()), 0))); fail() }
            catch (e: TransportException) { assertFalse(e.retryable); assertEquals("STALE_ASSOCIATION", e.code) }
        }
    }
    @Test fun throttlingRetryAfterIsParsed() = runTest {
        MockWebServer().use { server ->
            val transport = HttpTransport(CoreConfig("project", server.url("/").toString(), allowHttp = true))
            server.enqueue(MockResponse().setResponseCode(429).setHeader("Retry-After", "120"))
            try { transport.read("i", "c"); fail() } catch (e: TransportException) { assertTrue(e.retryable); assertEquals(120000, e.retryAfterMs) }
        }
    }
    @Test fun cleartextIsRejectedByDefault() {
        try { HttpTransport(CoreConfig("project", "http://example.com/")); fail() }
        catch (_: IllegalArgumentException) { }
    }
    @Test fun emailNormalizationPreservesLocalPartAndRejectsInvalidDomain() {
        assertEquals("User@example.com", normalizeEmail(" User@EXAMPLE.COM "))
        for (email in listOf("invalid", "a@@example.com", "a@-example.com", "a b@example.com", ".a@example.com")) {
            try { normalizeEmail(email); fail(email) } catch (_: IllegalArgumentException) { }
        }
    }
}
