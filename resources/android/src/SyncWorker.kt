package com.laratribe.offlinesync

import android.content.Context
import android.util.Log
import androidx.work.Worker
import androidx.work.WorkerParameters

/**
 * Syncs while the app is closed. WorkManager keeps the job across process
 * death and reboots, and holds it back in Doze and battery saver. PHP is not
 * started: everything needed is in the queue database.
 */
class SyncWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    private val signal = StopSignal()

    override fun doWork(): Result = try {
        val engine = SyncEngine.get(applicationContext)
        engine.notifyCompleted(engine.runner.run("background", wait = true, signal = signal))
        // Android runs a stopped job again itself. Adding another each time
        // would leave a growing chain of them.
        if (!isStopped) engine.schedule(fromWorker = true)
        Result.success()
    } catch (e: OfflineSyncError) {
        Log.w(SyncEngine.TAG, "Background sync: ${e.code}")
        Result.retry()
    } catch (e: Exception) {
        // Failing would end background sync until the app is opened. The class
        // only: messages can contain URLs or user data.
        Log.e(SyncEngine.TAG, "Background sync: unexpected ${e.javaClass.name}")
        Result.retry()
    }

    override fun onStopped() {
        SyncEngine.get(applicationContext).runner.stop(signal)
    }
}
