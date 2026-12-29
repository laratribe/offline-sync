package com.laratribe.offlinesync

import android.database.sqlite.SQLiteDatabase
import androidx.test.ext.junit.runners.AndroidJUnit4
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.TimeUnit
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

/** Bugs that were found by reading the code. Mirrored in RegressionTests.swift. */
@RunWith(AndroidJUnit4::class)
class RegressionTest : Harness() {
    private val chunk = 5 * 1024 * 1024
    private val received = ByteArrayOutputStream()

    private fun origin() = SyncPolicy.origin(server.url("/").toString())!!

    private fun answer(code: Int, body: String = "", vararg headers: Pair<String, String>) =
        server.enqueue(reply(code, *headers).setBody(body))

    private fun reply(code: Int, vararg headers: Pair<String, String>) =
        MockResponse().setResponseCode(code).apply { headers.forEach { setHeader(it.first, it.second) } }

    private fun serve(handler: (RecordedRequest) -> MockResponse) {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest) = handler(request)
        }
    }

    /** A tus server that keeps what it gets. [special] may answer instead. */
    private fun serveTus(location: String = "/files/1", special: (RecordedRequest) -> MockResponse?) = serve { request ->
        special(request) ?: when (request.method) {
            "POST" -> reply(201, "Location" to location)
            "HEAD" -> reply(200, "Upload-Offset" to received.size().toString())
            else -> {
                received.write(request.body.readByteArray())
                reply(204, "Upload-Offset" to received.size().toString())
            }
        }
    }

    private fun error(id: String) = store.find(id).optString("error_code")

    // Queue

    @Test fun completingAnOperationAndReleasingItsDependentsIsOneStep() {
        val parent = enqueue()
        enqueue("/x", "depends_on" to JSONArray().put(parent))
        store.claim("default", false)
        SQLiteDatabase.openDatabase(File(directory, "queue.sqlite").path, null, SQLiteDatabase.OPEN_READWRITE).use {
            it.execSQL("CREATE TRIGGER broken BEFORE DELETE ON dependencies BEGIN SELECT RAISE(ABORT, 'broken'); END")
        }
        assertError("DATABASE_ERROR") { store.complete(parent, 200, null) }
        assertEquals("otherwise the dependent waits forever", "syncing", status(parent))
    }

    @Test fun anUnavailableKeyFailsNothing() {
        val ids = listOf(enqueue(), enqueue())
        relaunch(AesGcmCipher { throw java.security.ProviderException("Keystore is busy") })
        assertError("SECURE_STORAGE_UNAVAILABLE") { runner.run("background") }
        relaunch()
        for (id in ids) assertEquals("pending", status(id))
        assertEquals(0, store.find(ids[0]).getInt("attempts"))

        answer(200)
        answer(200)
        now += 60_000
        assertEquals(2, runner.run("timer"))
    }

    @Test fun anUnreadableTokenAsksForSignIn() {
        store.setAccount("u", "Bearer t", origin())
        relaunch(AesGcmCipher { SecretKeySpec(ByteArray(32) { 9 }, "AES") })
        val id = enqueue()
        runner.run("manual")
        assertTrue(store.authenticationRequired("u"))
        assertEquals("pending", status(id))
        assertTrue("AuthenticationRequired" in eventNames())
        assertEquals(0, server.requestCount)
    }

    @Test fun aCancelledOperationDoesNotBlockItsIdempotencyKey() {
        val first = enqueue("/x", "idempotency_key" to "k1")
        store.cancel(first)
        val second = operation("/x", "idempotency_key" to "k1")
        assertEquals("pending", second.getString("status"))
        assertNotEquals(first, second.getString("id"))
    }

    @Test fun incompleteFilesGetDefaultsAndBrokenOnesAreRefused() {
        val file = tempFile(10)
        val files = { extra: Map<String, Any> -> "files" to JSONArray().put(JSONObject(mapOf("name" to "photo", "path" to file.path) + extra)) }
        val id = enqueue("/x", files(emptyMap()))
        val listed = store.list(listOf("pending"), 10, 0).getJSONObject(0).getJSONArray("files").getJSONObject(0)
        assertEquals(file.name, listed.getString("filename"))
        assertEquals("application/octet-stream", listed.getString("mime"))
        answer(200)
        runner.run("manual")
        assertEquals("completed", status(id))

        for (bad in listOf(mapOf("name" to ""), mapOf("name" to "a\"b"), mapOf("filename" to "a\r\nX: 1"), mapOf("mime" to "a/b\r\nX: 1"))) {
            assertError("INVALID_OPERATION") { enqueue("/x", files(bad)) }
        }
        assertError("INVALID_OPERATION") { enqueue("/x", files(emptyMap()), "fields" to JSONObject().put("a\"\r\nX", "1")) }
        assertEquals(0, store.filesDirectory.list()!!.size)
    }

    @Test fun rowsNeverGrowPastWhatAndroidCanRead() {
        // Under the 1 MB body limit, but every quote is escaped when it is stored.
        val quotes = "\"".repeat(1_040_000)
        assertError("INVALID_OPERATION") { enqueue("/x", "body" to quotes) }

        val id = enqueue("/x", "body" to "x".repeat(1_040_000))
        answer(409, "")
        runner.run("manual")
        assertError("INVALID_OPERATION") { store.resolve(id, "resend", quotes, null) }
        assertEquals("conflict", status(id))

        // Bytes that are not text take three times the space once decoded.
        configure("max_response_bytes" to 524_288, "timeout_ms" to 10_000)
        store.resolve(id, "resend", null, null)
        server.enqueue(MockResponse().setBody(okio.Buffer().write(ByteArray(524_288) { -1 })))
        runner.run("manual")
        assertEquals("completed", status(id))
        assertNotNull(store.find(id).getString("response_body"))
    }

    // Scheduling

    @Test fun theNextRunIsPlannedForTheCurrentNetwork() {
        assertNull(runner.nextRun())
        state = NetworkState(true, "cellular", true)
        enqueue("/x", "unmetered_only" to true)
        val normal = enqueue()
        answer(503)
        runner.run("manual")
        assertEquals("not at once, for the operation that needs Wi-Fi", now + 5000, runner.nextRun()!!.at)
        assertFalse(runner.nextRun()!!.unmetered)

        store.cancel(normal)
        assertTrue(runner.nextRun()!!.unmetered)
        state = NetworkState(true, "wifi", false)
        assertEquals(0L, runner.nextRun()!!.at)
        store.setMeta("paused", "1")
        assertNull(runner.nextRun())
    }

    @Test fun aFailedHealthCheckHoldsBackEveryServer() {
        configure("health_url" to "http://127.0.0.1:1/up")
        enqueue()
        runner.run("background")
        assertEquals(0, server.requestCount)
        assertEquals(now + 30_000, store.nextAttemptAt("default"))
    }

    @Test fun retryAfterZeroStillWaits() {
        answer(503, "", "Retry-After" to "0")
        val id = enqueue()
        runner.run("manual")
        assertEquals(1, server.requestCount)
        assertEquals(now + 5000, store.find(id).getLong("next_attempt_at"))
    }

    // Stopping

    @Test fun aStopBetweenTakingAndSendingIsNotLost() {
        answer(200)
        val id = enqueue()
        onNetwork = { runner.stop() }
        runner.run("background")
        assertEquals(0, server.requestCount)
        assertEquals("pending", status(id))
        assertEquals(0, store.find(id).getInt("attempts"))

        onNetwork = {}
        runner.run("manual")
        assertEquals("completed", status(id))
    }

    @Test fun aRunThatWasStoppedBeforeItStartedSendsNothing() {
        answer(200)
        val id = enqueue()
        val signal = StopSignal()
        runner.stop(signal)
        runner.run("background", wait = true, signal = signal)
        assertEquals(0, server.requestCount)
        runner.run("manual")
        assertEquals("completed", status(id))
    }

    @Test fun stoppingOneRunLeavesAnotherAlone() {
        server.enqueue(reply(200).setHeadersDelay(500, TimeUnit.MILLISECONDS))
        configure("timeout_ms" to 10_000)
        val id = enqueue()
        val run = thread { runner.run("manual") }
        server.takeRequest()
        runner.stop(StopSignal())
        run.join(5000)
        assertEquals("completed", status(id))
    }

    // Accounts

    @Test fun aLate401ForAnOldTokenDoesNotUndoANewSignIn() {
        store.setAccount("u", "Bearer old", origin())
        serve {
            if (it.getHeader("Authorization") == "Bearer new") {
                reply(200)
            } else {
                store.setAccount("u", "Bearer new", origin())
                reply(401)
            }
        }
        val id = enqueue()
        runner.run("manual")
        assertFalse(store.authenticationRequired("u"))
        assertEquals("completed", status(id))
        assertEquals(2, server.requestCount)
    }

    @Test fun a401OnlyHoldsTheAccountWhenItsTokenWasRefused() {
        store.setAccount("u", "Bearer t", origin())
        answer(401)
        answer(200)
        val own = enqueue("/x", "headers" to JSONObject().put("authorization", "Basic own"), "priority" to 1)
        val normal = enqueue()
        runner.run("manual")
        assertEquals("HTTP_401", error(own))
        assertEquals("failed", status(own))
        assertEquals("completed", status(normal))

        // The token belongs to another server, so signing in again cannot help.
        store.setAccount("v", "Bearer t", "https://api.test:443")
        answer(401)
        val elsewhere = enqueue()
        runner.run("manual")
        assertEquals("failed", status(elsewhere))
        assertFalse(store.authenticationRequired("v"))
    }

    @Test fun signingOutStopsTheRequestInFlight() {
        for (delete in listOf(false, true)) {
            store.setAccount("u", "Bearer t", origin())
            configure("timeout_ms" to 30_000)
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
            val id = enqueue()
            val run = thread { runner.run("manual") }
            assertNotNull(server.takeRequest(5, TimeUnit.SECONDS))
            runner.clearAccount("u", delete)
            run.join(3000)
            val stopped = !run.isAlive
            runner.stop()
            run.join(3000)
            assertTrue("the request must not go on", stopped)
            store.setAccount("u", null, null)
            assertFalse(store.authenticationRequired("u"))
            if (delete) assertError("NOT_FOUND") { store.find(id) } else assertEquals("pending", status(id))
        }
    }

    @Test fun signingOutAnotherAccountLeavesTheRequestAlone() {
        configure("timeout_ms" to 10_000)
        server.enqueue(reply(200).setHeadersDelay(500, TimeUnit.MILLISECONDS))
        val id = enqueue()
        val run = thread { runner.run("manual") }
        server.takeRequest()
        runner.clearAccount("someone-else", true)
        run.join(5000)
        assertEquals("completed", status(id))
    }

    // Resumable uploads

    private fun resumable(size: Int) = enqueue("/files", *upload(tempFile(size), "protocol" to "tus"))

    @Test fun aLockedUploadIsTriedAgain() {
        var heads = 0
        var patches = 0
        serveTus {
            when {
                it.method == "PATCH" && ++patches == 1 -> MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
                it.method == "HEAD" && ++heads == 1 -> reply(423, "Retry-After" to "60")
                else -> null
            }
        }
        val id = resumable(100)
        runner.run("manual")
        now += 5000
        runner.run("timer")
        assertEquals("pending", status(id))
        assertEquals(now + 60_000, store.find(id).getLong("next_attempt_at"))
        now += 60_000
        runner.run("timer")
        assertEquals("completed", status(id))
    }

    @Test fun anUploadTheServerDidNotStoreIsNotReportedAsCompleted() {
        var patches = 0
        serveTus { if (it.method == "PATCH" && ++patches == 1) reply(204, "Upload-Offset" to "0") else null }
        val id = resumable(100)
        runner.run("manual")
        assertEquals("pending", status(id))
        assertEquals("UPLOAD_OFFSET_MISMATCH", error(id))
        now += 5000
        runner.run("timer")
        assertEquals("completed", status(id))
        assertEquals(100, received.size())
    }

    @Test fun anExpiredUploadStartsAgain() {
        var patches = 0
        var gone = false
        serveTus {
            if (it.method == "PATCH" && ++patches == 2) gone = true
            if (it.method == "POST") {
                gone = false
                received.reset()
            }
            if (gone) reply(404) else null
        }
        val id = resumable(chunk + 100)
        runner.run("manual")
        assertEquals("pending", status(id))
        now += 5000
        runner.run("timer")
        assertEquals("completed", status(id))
        assertEquals(chunk + 100, received.size())
    }

    @Test fun a401FromAnUploadHostWithoutTheTokenDoesNotHoldTheAccount() {
        store.setAccount("u", "Bearer t", origin())
        val here = server.url("/").host
        val there = if (here == "127.0.0.1") "localhost" else "127.0.0.1"
        var patches = 0
        serveTus("http://$there:${server.port}/files/1") {
            if (it.method == "PATCH") assertNull(it.getHeader("Authorization"))
            if (it.method == "PATCH" && ++patches == 1) reply(401) else null
        }
        val id = resumable(100)
        runner.run("manual")
        assertFalse(store.authenticationRequired("u"))
        assertEquals("pending", status(id))
        now += 5000
        runner.run("timer")
        assertEquals("completed", status(id))
    }

    @Test fun anUploadForWifiPausesWhenTheNetworkBecomesMetered() {
        serveTus {
            if (it.method == "PATCH") state = NetworkState(true, "cellular", true)
            null
        }
        val id = enqueue("/files", "unmetered_only" to true, *upload(tempFile(chunk + 100), "protocol" to "tus"))
        runner.run("manual")
        assertEquals("pending", status(id))
        assertEquals(chunk, received.size())
        assertEquals(0, store.find(id).getInt("attempts"))
        state = NetworkState(true, "wifi", false)
        runner.run("connectivity")
        assertEquals("completed", status(id))
        assertEquals(chunk + 100, received.size())
    }
}
