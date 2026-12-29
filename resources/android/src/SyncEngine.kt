package com.laratribe.offlinesync

import android.Manifest
import android.app.ActivityManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import com.nativephp.mobile.lifecycle.NativePHPLifecycle
import com.nativephp.mobile.ui.nativerender.NativeElementBridge
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Connects the runner to Android: connectivity callbacks, app lifecycle,
 * WorkManager and event delivery. One per process, created from the app or
 * from a worker, whichever comes first.
 */
class SyncEngine private constructor(private val context: Context) {
    companion object {
        const val TAG = "OfflineSync"
        const val WORK = "laratribe.offline-sync"
        private const val CHANNEL = "laratribe.offline-sync"

        @Volatile private var instance: SyncEngine? = null

        fun get(context: Context): SyncEngine = instance ?: synchronized(this) {
            instance ?: SyncEngine(context.applicationContext).also { instance = it }
        }
    }

    // Not backed up: the encryption key cannot leave this device, so a restored
    // copy would be unreadable, and could replay another device's requests.
    val store = QueueStore(File(context.noBackupFilesDir, "offline-sync"), KeystoreCipher())
    val runner = SyncRunner(store, HttpTransport(), ::network, ::emit, networkGraceMs = 1000)

    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val executor = Executors.newSingleThreadScheduledExecutor { Thread(it, "offline-sync") }
    private val main = Handler(Looper.getMainLooper())
    private var timer: ScheduledFuture<*>? = null
    private var watching = false
    @Volatile private var foreground = false
    /** Completed since the app was last open. */
    private val unannounced = AtomicInteger()
    private var lastNetwork: Triple<Boolean, String, Boolean>? = null

    /** Called with the app's process in the foreground. Safe to call again. */
    @Synchronized
    fun start() {
        if (watching) return
        watching = true

        connectivity.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = networkChanged(state(capabilities))
            override fun onLost(network: Network) = networkChanged(NetworkState(false, "none", false))
        })
        NativePHPLifecycle.on(NativePHPLifecycle.Events.ON_RESUME) {
            foreground = true
            unannounced.set(0)
            background { if (runner.config().autoSync) sync("foreground") else schedule() }
        }
        NativePHPLifecycle.on(NativePHPLifecycle.Events.ON_PAUSE) {
            foreground = false
            // With auto_sync the job exists already. Replacing it now could lose
            // it, because Android takes a few seconds to write jobs to disk.
            background { if (!runner.config().autoSync) schedule() }
        }
        // NativePHP starts plugins after the first onResume, which we missed.
        val process = ActivityManager.RunningAppProcessInfo().also(ActivityManager::getMyMemoryState)
        if (process.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND) foreground = true
        autoSync("launch")
    }

    fun network(): NetworkState = state(connectivity.activeNetwork?.let(connectivity::getNetworkCapabilities))

    private fun state(capabilities: NetworkCapabilities?): NetworkState {
        if (capabilities == null) return NetworkState(false, "none", false)
        val type = when {
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            else -> "unknown"
        }
        // VALIDATED: Android itself reached the internet, so a Wi-Fi network
        // without access or behind a sign-in page does not count.
        val connected = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        return NetworkState(connected, type, !capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED))
    }

    private fun networkChanged(state: NetworkState) {
        val now = Triple(state.connected, state.type, state.metered)
        synchronized(this) {
            if (now == lastNetwork) return
            lastNetwork = now
        }
        emit("ConnectivityChanged", JSONObject().put("connected", state.connected).put("type", state.type).put("metered", state.metered))
        if (state.connected) background {
            store.forgetNetworkBackoff()
            if (runner.config().autoSync) sync("connectivity")
        }
    }

    private fun autoSync(reason: String) = background { if (runner.config().autoSync) sync(reason) }

    fun requestSync(reason: String) = background { sync(reason) }

    /** After enqueue(). Persists a background job first, in case we die next. */
    fun operationAdded() = background {
        schedule()
        if (runner.config().autoSync) sync("enqueue")
    }

    private fun sync(reason: String) {
        try {
            // Also when the app is only cached: the worker then finds nothing left.
            notifyCompleted(runner.run(reason))
        } finally {
            schedule()
        }
    }

    private fun background(block: () -> Unit) {
        executor.execute {
            try {
                block()
            } catch (e: OfflineSyncError) {
                Log.w(TAG, "${e.code}: ${e.message}")
            } catch (e: Exception) {
                // The class only. Messages can contain URLs or user data.
                Log.e(TAG, "Unexpected ${e.javaClass.name}")
            }
        }
    }

    /** Arrange for the next due operation: a timer while we live, WorkManager for after. */
    fun schedule(fromWorker: Boolean = false) {
        val next = runner.nextRun()
        val due = next?.at
        val config = runner.config()

        synchronized(this) {
            timer?.cancel(false)
            timer = null
            if (due != null && config.autoSync && watching && due > System.currentTimeMillis()) {
                timer = executor.schedule({ requestSync("timer") }, due - System.currentTimeMillis(), TimeUnit.MILLISECONDS)
            }
        }

        // Replacing the job would stop a worker in the middle of a request. The
        // active run picks up new operations and schedules again when it ends.
        if (!fromWorker && runner.running) return

        val work = WorkManager.getInstance(context)
        // Without auto_sync, an open app sends only when told to.
        if (due == null || !config.background || (!config.autoSync && foreground)) {
            if (!fromWorker) work.cancelUniqueWork(WORK)
            return
        }

        // Whatever a worker leaves behind, starting another at once would not send.
        val delay = maxOf(if (fromWorker) 30_000L else 0L, due - System.currentTimeMillis())
        val network = if (next.unmetered) NetworkType.UNMETERED else NetworkType.CONNECTED
        val request = OneTimeWorkRequestBuilder<SyncWorker>()
            .setConstraints(Constraints.Builder().setRequiredNetworkType(network).build())
            .setInitialDelay(delay, TimeUnit.MILLISECONDS)
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
            .build()
        // Replacing from inside the worker would cancel that worker.
        work.enqueueUniqueWork(WORK, if (fromWorker) ExistingWorkPolicy.APPEND_OR_REPLACE else ExistingWorkPolicy.REPLACE, request)
    }

    fun status(): JSONObject {
        val account = store.activeAccount()
        val state = network()
        return JSONObject()
            .put("account", account)
            .put("counts", store.counts(account))
            .put("running", runner.running)
            .put("paused", store.meta("paused") == "1")
            .put("authentication_required", store.authenticationRequired(account))
            .put("connected", state.connected)
            .put("connection_type", state.type)
            .put("metered", state.metered)
            .put("background_available", Build.VERSION.SDK_INT < 28 || !context.getSystemService(ActivityManager::class.java).isBackgroundRestricted)
            .put("last_sync_at", store.meta("last_sync_at")?.toLong())
            .put("next_attempt_at", store.nextAttemptAt(account)?.takeIf { it > 0 })
            .put("recovered_at", store.meta("recovered_at")?.toLong())
            .put("recovered_operations", store.meta("recovered_operations")?.toInt())
            .put("platform", "android")
    }

    /**
     * Tell PHP. With no live screen nobody hears it, which is fine: the queue
     * holds the truth and events only announce that it changed.
     */
    private fun emit(event: String, payload: JSONObject) {
        main.post {
            try {
                NativeElementBridge.sendNativeEvent("LaraTribe\\OfflineSync\\Events\\$event", payload.toString())
            } catch (e: Throwable) {
                // In a worker's process the PHP library may not be loaded at all.
                Log.w(TAG, "Event $event was not delivered (${e.javaClass.simpleName})")
            }
        }
    }

    /** Tell the user, unless they are looking at the app. */
    fun notifyCompleted(completed: Int) {
        if (completed == 0 || foreground) return
        // The next notification replaces this one, so it must include it.
        val count = unannounced.addAndGet(completed)
        val config = runner.config()
        if (!config.notify) return
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) return

        val open = context.packageManager.getLaunchIntentForPackage(context.packageName)
            ?.let { PendingIntent.getActivity(context, 0, it, PendingIntent.FLAG_IMMUTABLE) }
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel(CHANNEL, "Sync", NotificationManager.IMPORTANCE_LOW))
        manager.notify(
            WORK.hashCode(),
            NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(android.R.drawable.stat_notify_sync)
                .setContentTitle(config.notifyTitle)
                .setContentText(config.notifyBody.replace(":count", count.toString()))
                .setContentIntent(open)
                .setAutoCancel(true)
                .build(),
        )
    }
}
