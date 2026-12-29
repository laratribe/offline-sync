package com.laratribe.offlinesync

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.work.ListenableWorker
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.testing.TestWorkerBuilder
import com.nativephp.mobile.lifecycle.NativePHPLifecycle
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.Executors

/** What only a device has: the Keystore, WorkManager and the bridge as NativePHP calls it. */
@RunWith(AndroidJUnit4::class)
class DeviceTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val engine = SyncEngine.get(context)
    private val server = MockWebServer().apply { start() }

    @After fun clean() {
        call(OfflineSyncFunctions.Configure(context), "auto_sync" to false)
        server.shutdown()
        engine.store.clearAccount("default", true)
        WorkManager.getInstance(context).cancelUniqueWork(SyncEngine.WORK)
    }

    private fun call(function: OfflineSyncFunctions.Function, vararg parameters: Pair<String, Any>): JSONObject =
        JSONObject(function.execute(mapOf(*parameters)))

    @Test fun keystoreRoundTrip() {
        val sealed = KeystoreCipher().encrypt("secret".toByteArray(), "row")
        assertEquals("secret", String(KeystoreCipher().decrypt(sealed, "row")))
        try {
            KeystoreCipher().decrypt(sealed, "other row")
            throw AssertionError("moved values must not decrypt")
        } catch (e: OfflineSyncError) {
            assertEquals("PAYLOAD_UNREADABLE", e.code)
        }
    }

    @Test fun bridgeToWorker() {
        call(OfflineSyncFunctions.Configure(context), "allow_insecure" to true, "auto_sync" to false)
        val queued = call(
            OfflineSyncFunctions.Enqueue(context), "url" to server.url("/x").toString(), "method" to "POST", "body" to "{}",
        )
        assertTrue(queued.getBoolean("ok"))
        val id = queued.getJSONObject("data").getString("id")

        // enqueue() leaves a persisted job for when the app is gone.
        val deadline = System.currentTimeMillis() + 5000
        var work: List<WorkInfo> = emptyList()
        while (work.isEmpty() && System.currentTimeMillis() < deadline) {
            Thread.sleep(50)
            work = WorkManager.getInstance(context).getWorkInfosForUniqueWork(SyncEngine.WORK).get()
        }
        assertTrue(work.isNotEmpty())
        assertEquals(androidx.work.NetworkType.CONNECTED, work.first().constraints.requiredNetworkType)

        server.enqueue(MockResponse().setResponseCode(200))
        val result = TestWorkerBuilder<SyncWorker>(context, Executors.newSingleThreadExecutor()).build().doWork()
        assertEquals(ListenableWorker.Result.success(), result)
        val found = call(OfflineSyncFunctions.Find(context), "id" to id).getJSONObject("data")
        // Without validated internet on the emulator the worker rightly leaves it queued.
        assertEquals(if (engine.network().connected) "completed" else "pending", found.getString("status"))
    }

    private fun jobs(): List<WorkInfo> = WorkManager.getInstance(context).getWorkInfosForUniqueWork(SyncEngine.WORK).get()

    private fun waiting() = jobs().any { !it.state.isFinished }

    private fun eventually(condition: () -> Boolean): Boolean {
        val deadline = System.currentTimeMillis() + 5000
        while (!condition() && System.currentTimeMillis() < deadline) Thread.sleep(50)
        return condition()
    }

    @Test fun workDoneInVainDoesNotStartJobAfterJob() {
        assumeTrue("needs validated internet", engine.network().connected)
        call(OfflineSyncFunctions.Configure(context), "allow_insecure" to true, "auto_sync" to false, "health_url" to "http://127.0.0.1:1/up")
        call(OfflineSyncFunctions.Enqueue(context), "url" to server.url("/x").toString(), "method" to "POST", "body" to "{}")
        Thread.sleep(8000)
        assertTrue("${jobs().size} jobs in 8 seconds", jobs().size <= 2)
        assertTrue("one must wait for the next attempt", waiting())
        assertEquals(0, server.requestCount)
    }

    /** Needs mobile data only: `adb shell svc wifi disable`. */
    @Test fun anOperationWaitingForWifiDoesNotStartJobAfterJob() {
        assumeTrue("needs a metered network", engine.network().run { connected && metered })
        server.enqueue(MockResponse().setResponseCode(503))
        call(OfflineSyncFunctions.Configure(context), "allow_insecure" to true, "auto_sync" to false, "base_delay_ms" to 600_000)
        val url = "url" to server.url("/x").toString()
        call(OfflineSyncFunctions.Enqueue(context), url, "method" to "POST", "unmetered_only" to true)
        call(OfflineSyncFunctions.Enqueue(context), url, "method" to "POST")
        Thread.sleep(8000)
        assertTrue("${jobs().size} jobs in 8 seconds", jobs().size <= 2)
        assertEquals(1, server.requestCount)
    }

    @Test fun withoutAutoSyncAnOpenAppSendsNothingByItself() {
        assumeTrue("needs validated internet", engine.network().connected)
        val screen = InstrumentationRegistry.getInstrumentation()
            .startActivitySync(Intent(context, Activity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        // NativePHP starts plugins after onResume, so that event is never seen.
        engine.start()
        try {
            call(OfflineSyncFunctions.Configure(context), "allow_insecure" to true, "auto_sync" to false)
            call(OfflineSyncFunctions.Enqueue(context), "url" to server.url("/x").toString(), "method" to "POST", "body" to "{}")
            Thread.sleep(3000)
            assertEquals(0, server.requestCount)
            assertFalse(waiting())
        } finally {
            server.enqueue(MockResponse().setResponseCode(200))
            screen.finish()
            NativePHPLifecycle.post("onPause")
        }
        assertTrue("sent once the app is left", eventually { server.requestCount == 1 })
    }

    @Test fun aBackgroundRunNotifiesOnlyWhenAskedTo() {
        assumeTrue("needs validated internet", engine.network().connected)
        if (Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest) = MockResponse().setResponseCode(200)
        }
        for (notify in listOf(false, true)) {
            call(OfflineSyncFunctions.Configure(context), "allow_insecure" to true, "auto_sync" to false, "notify" to notify, "notify_title" to "Done")
            call(OfflineSyncFunctions.Enqueue(context), "url" to server.url("/x").toString(), "method" to "POST", "body" to "{}")
            // The job enqueue() left behind does the work, as when the app is closed.
            assertTrue(eventually { engine.store.counts("default").optInt("pending") + engine.store.counts("default").optInt("syncing") == 0 })
            if (notify) assertTrue(eventually { manager.activeNotifications.any { it.notification.extras.getString("android.title") == "Done" } })
            else { Thread.sleep(500); assertEquals(0, manager.activeNotifications.size) }
        }
        manager.cancelAll()
    }

    @Test fun bridgeErrorsHaveCodes() {
        val missing = call(OfflineSyncFunctions.Find(context), "id" to "nope")
        assertEquals("error", missing.getString("status"))
        assertEquals("NOT_FOUND", missing.getString("code"))
        assertEquals("INVALID_PARAMETERS", call(OfflineSyncFunctions.Cancel(context)).getString("code"))
    }

    @Test fun statusHasTheAgreedShape() {
        val data = call(OfflineSyncFunctions.Status(context)).getJSONObject("data")
        for (key in listOf("account", "counts", "running", "paused", "authentication_required", "connected", "connection_type", "metered", "background_available", "platform")) {
            assertTrue(key, data.has(key))
        }
    }
}
