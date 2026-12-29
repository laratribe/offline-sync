package com.laratribe.offlinesync

import androidx.test.ext.junit.runners.AndroidJUnit4
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.Collections
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

@RunWith(AndroidJUnit4::class)
class SyncTest : Harness() {
    private fun answer(code: Int, body: String = "", vararg headers: Pair<String, String>) =
        server.enqueue(MockResponse().setResponseCode(code).setBody(body).apply { headers.forEach { setHeader(it.first, it.second) } })

    private fun origin() = SyncPolicy.origin(server.url("/").toString())!!

    @Test fun sendsAndCompletes() {
        store.setAccount("u", "Bearer t", origin())
        answer(201, "{\"id\":9}")
        val id = enqueue()
        assertEquals(1, runner.run("manual"))

        val request = server.takeRequest()
        assertEquals("POST", request.method)
        assertEquals("{\"a\":1}", request.body.readUtf8())
        assertEquals("application/json", request.getHeader("Content-Type"))
        assertEquals("Bearer t", request.getHeader("Authorization"))
        assertEquals(store.find(id).getString("idempotency_key"), request.getHeader("Idempotency-Key"))
        assertEquals("{\"id\":9}", store.find(id).getString("response_body"))
        assertEquals(listOf("SyncStarted", "OperationCompleted", "SyncFinished"), eventNames())
    }

    @Test fun everyMethodWorks() {
        for (method in listOf("GET", "PUT", "PATCH", "DELETE")) {
            answer(200)
            store.enqueue(JSONObject().put("url", server.url("/x").toString()).put("method", method), runner.config())
            runner.run("manual")
            assertEquals(method, server.takeRequest().method)
        }
    }

    @Test fun staysQuietOffline() {
        state = NetworkState(false, "none", false)
        val id = enqueue()
        runner.run("manual")
        assertEquals("pending", status(id))
        assertEquals(0, store.find(id).getInt("attempts"))
        assertTrue(events.isEmpty())
    }

    @Test fun resendsWithTheSameKeyWhenTheAnswerIsLost() {
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
        answer(200)
        val id = enqueue()
        runner.run("manual")
        assertEquals("pending", status(id))
        assertEquals("CONNECTION_LOST", store.find(id).getString("error_code"))
        now += 5000
        runner.run("timer")
        assertEquals(store.find(id).toString(), "completed", status(id))
        assertEquals(server.takeRequest().getHeader("Idempotency-Key"), server.takeRequest().getHeader("Idempotency-Key"))
    }

    @Test fun timesOut() {
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
        val id = enqueue()
        runner.run("manual")
        assertEquals("TIMEOUT", store.find(id).getString("error_code"))
        assertEquals(1, store.find(id).getInt("attempts"))
    }

    @Test fun anUnreachableServerNeverUsesUpAttempts() {
        val id = enqueue("/x", "url" to "http://127.0.0.1:1/x", "max_attempts" to 1)
        val dns = enqueue("/x", "url" to "http://does-not-exist.invalid/x", "max_attempts" to 1)
        repeat(3) {
            runner.run("manual")
            now += 4_000_000
        }
        for (each in listOf(id, dns)) {
            assertEquals("pending", status(each))
            assertEquals(0, store.find(each).getInt("attempts"))
            assertEquals("SERVER_UNREACHABLE", store.find(each).getString("error_code"))
        }
        runner.run("manual")
        assertTrue(store.nextAttemptAt("default")!! > now)
        store.forgetNetworkBackoff()
        assertEquals(0L, store.nextAttemptAt("default"))
    }

    @Test fun givesUpAfterMaxAttemptsAndCanBeRetried() {
        val id = enqueue("/x", "max_attempts" to 2)
        answer(500)
        answer(500)
        runner.run("manual")
        assertEquals("pending", status(id))
        runner.run("manual")
        assertEquals("not due yet", 1, server.requestCount)
        now += 5000
        runner.run("timer")
        assertEquals("failed", status(id))

        answer(200)
        assertEquals(1, store.retry(null))
        runner.run("manual")
        assertEquals("completed", status(id))
    }

    @Test fun honoursRetryAfterForTheWholeServer() {
        answer(429, "", "Retry-After" to "60")
        val first = enqueue()
        val second = enqueue()
        runner.run("manual")
        assertEquals("the second request must wait too", 1, server.requestCount)
        assertEquals(now + 60_000, store.find(first).getLong("next_attempt_at"))
        assertEquals(now + 60_000, store.find(second).getLong("next_attempt_at"))
        now += 60_000
        answer(200)
        answer(200)
        assertEquals(2, runner.run("timer"))
    }

    @Test fun validationErrorsFailAtOnceAndTheQueueMovesOn() {
        answer(422, "{\"errors\":{}}")
        answer(200)
        val bad = enqueue()
        val good = enqueue()
        runner.run("manual")
        assertEquals("failed", status(bad))
        assertEquals("{\"errors\":{}}", store.find(bad).getString("response_body"))
        assertEquals("completed", status(good))
    }

    @Test fun redirectsAreNotFollowed() {
        answer(302, "", "Location" to "/elsewhere")
        val id = enqueue()
        runner.run("manual")
        assertEquals("HTTP_302", store.find(id).getString("error_code"))
        assertEquals(1, server.requestCount)
    }

    @Test fun anExpiredTokenHoldsTheQueueUntilSignIn() {
        store.setAccount("u", "Bearer old", origin())
        answer(401)
        val first = enqueue()
        enqueue()
        runner.run("manual")
        runner.run("manual")
        assertEquals(1, server.requestCount)
        assertEquals("pending", status(first))
        assertEquals(0, store.find(first).getInt("attempts"))
        assertTrue("AuthenticationRequired" in eventNames())

        store.setAccount("u", "Bearer new", origin())
        answer(200)
        answer(200)
        assertEquals(2, runner.run("manual"))
        server.takeRequest()
        assertEquals("Bearer new", server.takeRequest().getHeader("Authorization"))
    }

    @Test fun doesNotSendTheTokenElsewhere() {
        store.setAccount("u", "Bearer t", "https://api.test:443")
        answer(200)
        enqueue()
        runner.run("manual")
        assertNull(server.takeRequest().getHeader("Authorization"))
    }

    @Test fun resolvesConflicts() {
        answer(409, "{\"version\":2}")
        val headers = JSONObject().put("If-Match", "v1").put("X-Kept", "1")
        val id = enqueue("/x", "headers" to headers)
        runner.run("manual")
        assertEquals("conflict", status(id))
        assertEquals("{\"version\":2}", store.find(id).getString("response_body"))
        assertTrue("ConflictDetected" in eventNames())

        store.resolve(id, "resend", "{\"merged\":true}", JSONObject().put("X-Overwrite", "1"))
        answer(200)
        runner.run("manual")
        val first = server.takeRequest()
        val second = server.takeRequest()
        assertEquals("v1", first.getHeader("If-Match"))
        assertNull(second.getHeader("If-Match"))
        assertEquals("1", second.getHeader("X-Kept"))
        assertEquals("1", second.getHeader("X-Overwrite"))
        assertEquals("{\"merged\":true}", second.body.readUtf8())
        assertNotEquals(first.getHeader("Idempotency-Key"), second.getHeader("Idempotency-Key"))

        answer(412)
        val other = enqueue()
        runner.run("manual")
        store.resolve(other, "discard", null, null)
        assertEquals("completed", status(other))
        assertError("INVALID_STATE") { store.resolve(other, "discard", null, null) }
    }

    @Test fun pauseStopsBetweenOperations() {
        store.setMeta("paused", "1")
        val id = enqueue()
        runner.run("manual")
        assertEquals("pending", status(id))
        store.setMeta("paused", "0")
        answer(200)
        runner.run("manual")
        assertEquals("completed", status(id))
    }

    @Test fun parallelRunsNeverSendTwice() {
        val keys = Collections.synchronizedList(ArrayList<String>())
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                keys += request.getHeader("Idempotency-Key")!!
                return MockResponse().setBodyDelay(5, TimeUnit.MILLISECONDS)
            }
        }
        repeat(40) { enqueue() }
        List(6) { thread { runner.run("manual", wait = it % 2 == 0) } }.forEach { it.join() }
        assertEquals(40, keys.size)
        assertEquals(40, keys.toSet().size)
    }

    @Test fun losingOrSwitchingTheNetworkCostsNoAttempt() {
        for (after in listOf(NetworkState(false, "none", false), NetworkState(true, "cellular", true))) {
            state = NetworkState(true, "wifi", false)
            var requests = 0
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    if (++requests > 1) return MockResponse().setResponseCode(200)
                    state = after
                    return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
                }
            }
            val id = enqueue("/items", "max_attempts" to 1)
            runner.run("manual")
            if (!after.connected) {
                assertEquals("pending", status(id))
                assertEquals(0, store.find(id).getInt("attempts"))
                state = NetworkState(true, "wifi", false)
                runner.run("connectivity")
            }
            assertEquals("completed", status(id))
            assertEquals(2, requests)
        }
    }

    @Test fun beingStoppedBySystemCostsNoAttempt() {
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
        configure("timeout_ms" to 30_000)
        val id = enqueue()
        val run = thread { runner.run("background") }
        server.takeRequest()
        runner.stop()
        run.join(5000)
        assertFalse(run.isAlive)
        assertEquals("pending", status(id))
        assertEquals(0, store.find(id).getInt("attempts"))
    }

    @Test fun waitsWhileTheHealthCheckFails() {
        configure("health_url" to server.url("/up").toString())
        answer(503)
        val id = enqueue()
        runner.run("manual")
        assertEquals("/up", server.takeRequest().path)
        assertEquals("pending", status(id))
        now += 30_000
        answer(200)
        answer(200)
        runner.run("timer")
        assertEquals("completed", status(id))
    }

    @Test fun meteredNetworksHoldBackUnmeteredOperations() {
        state = NetworkState(true, "cellular", true)
        val id = enqueue("/x", "unmetered_only" to true)
        runner.run("manual")
        assertEquals("pending", status(id))
        assertTrue(store.onlyUnmeteredWaiting("default"))
        state = NetworkState(true, "wifi", false)
        answer(200)
        runner.run("connectivity")
        assertEquals("completed", status(id))
    }

    @Test fun uploadsACopySoTheOriginalMayDisappear() {
        val file = tempFile(200_000)
        val content = String(file.readBytes(), Charsets.ISO_8859_1)
        val id = enqueue("/x", *upload(file))
        file.delete()
        answer(201)
        runner.run("manual")
        val body = String(server.takeRequest().body.readByteArray(), Charsets.ISO_8859_1)
        assertTrue(body.contains(content))
        assertTrue(body.contains("name=\"photo\"; filename=\"p.bin\""))
        assertTrue(body.contains("name=\"caption\""))
        assertEquals("completed", status(id))
        assertTrue("UploadProgress" in eventNames())
        assertEquals(0, store.filesDirectory.list()!!.size)
    }

    @Test fun reportsAMissingFileThatWasNotCopied() {
        val file = tempFile(10)
        val id = enqueue("/x", *upload(file, "copy" to false))
        file.delete()
        runner.run("manual")
        assertEquals("failed", status(id))
        assertEquals("FILE_NOT_FOUND", store.find(id).getString("error_code"))
        assertEquals("p.bin", store.find(id).getJSONArray("files").getJSONObject(0).getString("filename"))
    }

    @Test fun resumesAnUploadAfterTheProcessDied() {
        val size = 6 * 1024 * 1024
        val received = java.io.ByteArrayOutputStream()
        var patches = 0
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.method) {
                "POST" -> MockResponse().setResponseCode(201).setHeader("Location", "/files/1")
                "HEAD" -> MockResponse().setHeader("Upload-Offset", received.size())
                else -> {
                    assertEquals(received.size().toString(), request.getHeader("Upload-Offset"))
                    if (++patches == 2) {
                        MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
                    } else {
                        received.write(request.body.readByteArray())
                        MockResponse().setResponseCode(204).setHeader("Upload-Offset", received.size())
                    }
                }
            }
        }
        val file = tempFile(size)
        val id = enqueue("/files", *upload(file, "protocol" to "tus"))
        runner.run("manual")
        assertEquals("pending", status(id))
        assertEquals(5L * 1024 * 1024, store.find(id).getLong("bytes_sent"))

        relaunch()
        now += 5000
        runner.run("launch")
        assertEquals("completed", status(id))
        assertTrue(received.toByteArray().contentEquals(file.readBytes()))
        assertEquals("the first chunk was not sent again", 3, patches)
    }
}
