package com.laratribe.offlinesync

import org.json.JSONObject
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import kotlin.random.Random

class NetworkState(val connected: Boolean, val type: String, val metered: Boolean)

/** Ends one run, whether it is waiting, busy or yet to begin. */
class StopSignal {
    @Volatile var requested = false
        internal set
}

/**
 * Sends what is due, one operation at a time, and records every outcome.
 * Knows nothing about Android scheduling; see SyncEngine for that.
 */
class SyncRunner(
    private val store: QueueStore,
    private val transport: Transport,
    private val network: () -> NetworkState,
    private val emit: (event: String, payload: JSONObject) -> Unit,
    private val clock: () -> Long = System::currentTimeMillis,
    private val random: () -> Double = Random::nextDouble,
    /** How long the system may take to notice that the network is gone. */
    private val networkGraceMs: Long = 0,
) {
    private companion object {
        /** Failures that losing the network causes too. */
        val INTERRUPTIBLE = setOf("CONNECTION_LOST", "TIMEOUT")
    }

    /** When to run next. [unmetered] when nothing can be sent before there is such a network. */
    class NextRun(val at: Long, val unmetered: Boolean)

    private val lock = ReentrantLock()
    private val again = AtomicBoolean(false)

    /** The run that holds [lock], and what it is sending. Both guarded by [guard]. */
    private val guard = Any()
    private var active: StopSignal? = null
    private var sending: ClaimedOperation? = null

    val running: Boolean get() = lock.isLocked

    fun config() = SyncConfig(store.meta("config")?.let(::JSONObject) ?: JSONObject())

    /**
     * Finish up quickly: the operating system is taking our time away. With a
     * [signal], end only the run it was given to, even if that has yet to start.
     */
    fun stop(signal: StopSignal? = null): Unit = synchronized(guard) {
        signal?.requested = true
        val current = active ?: return
        if (signal != null && signal !== current) return
        current.requested = true
        transport.stop()
    }

    /** Sign out. A request already on its way for the account is cancelled. */
    fun clearAccount(account: String, deleteOperations: Boolean) {
        store.clearAccount(account, deleteOperations)
        if (synchronized(guard) { sending?.account == account }) stop()
    }

    /** Null when nothing waits, or when the queue is held. */
    fun nextRun(): NextRun? {
        val account = store.activeAccount()
        if (store.meta("paused") == "1" || store.authenticationRequired(account)) return null

        // On a metered network, operations that refuse one must not hide when
        // the others are due.
        val unmetered = store.onlyUnmeteredWaiting(account)
        val due = store.nextAttemptAt(account, metered = !unmetered && network().run { connected && metered }) ?: return null
        return NextRun(due, unmetered)
    }

    /**
     * Run until nothing is due. If a run is already active it is asked to look
     * again, so two callers never send in parallel. With [wait], stay until that
     * run ends, which keeps a worker (and so the process) alive for it.
     * Returns completed operations.
     */
    fun run(reason: String, wait: Boolean = false, signal: StopSignal = StopSignal()): Int {
        again.set(true)
        var completed = 0
        while (!signal.requested && again.get()) {
            if (wait) lock.lock() else if (!lock.tryLock()) return completed
            try {
                synchronized(guard) {
                    active = signal
                    if (!signal.requested) transport.start()
                }
                while (!signal.requested && again.getAndSet(false)) completed += pass(reason, signal)
            } finally {
                synchronized(guard) { active = null }
                lock.unlock()
            }
        }
        return completed
    }

    private fun pass(reason: String, signal: StopSignal): Int {
        store.recoverInterrupted()
        val config = config()
        store.purge(clock() - config.retentionMs, account = null)

        val account = store.activeAccount()
        var completed = 0
        var failed = 0
        var started = false

        while (!signal.requested && mayRun(account)) {
            val state = network()
            if (!state.connected) break
            val due = store.nextAttemptAt(account, state.metered)
            if (due == null || due > clock()) break

            if (!started) {
                if (config.healthUrl.isNotEmpty() && !transport.probe(config.healthUrl, config)) {
                    if (signal.requested) break
                    val delay = SyncPolicy.backoff(1, config.baseDelayMs, config.maxDelayMs, config.jitterPercent, random())
                    store.deferOrigin(account, null, clock() + maxOf(delay, 30_000), QueueStore.UNREACHABLE)
                    break
                }
                started = true
                emit("SyncStarted", JSONObject().put("reason", reason))
            }

            val operation = store.claim(account, state.metered) ?: continue
            synchronized(guard) { sending = operation }
            val verdict = try {
                process(operation, config)
            } finally {
                synchronized(guard) { sending = null }
            }
            when (verdict) {
                Verdict.SUCCESS -> completed++
                Verdict.PERMANENT -> failed++
                else -> Unit
            }
        }

        val counts = store.counts(account)
        val conflicts = counts.optInt("conflict")
        if (started) store.setMeta("last_sync_at", clock().toString())
        // Conflicts found while PHP was not running are reported again here.
        if (started || conflicts > 0) {
            emit(
                "SyncFinished",
                JSONObject().put("reason", reason).put("completed", completed).put("failed", failed)
                    .put("conflicts", conflicts).put("remaining", counts.optInt("pending")),
            )
        }
        return completed
    }

    private fun mayRun(account: String) =
        store.meta("paused") != "1" && store.activeAccount() == account && !store.authenticationRequired(account)

    private fun process(operation: ClaimedOperation, config: SyncConfig): Verdict {
        val id = operation.id
        // Signing out between taking and sending it must not go unnoticed.
        if (store.activeAccount() != operation.account || id !in store.sending(operation.account)) {
            store.release(id, 0, "INTERRUPTED", "The account was signed out or switched.")
            return Verdict.RETRY
        }

        val token: String?
        val before = network()
        val outcome = try {
            token = store.authorization(operation.account, operation.origin)
            transport.send(operation, token, config, UploadProgress(operation))
        } catch (e: OfflineSyncError) {
            if (e.code == UNREADABLE) return signInNeeded(operation, e.code)
            // Storage trouble on our side. Keep the operation and stop hammering it.
            store.release(id, clock() + config.baseDelayMs, e.code, e.message)
            throw e
        }

        return when (outcome) {
            is Outcome.Stopped -> {
                store.release(id, 0, "INTERRUPTED", "Sending was interrupted by the system.")
                Verdict.RETRY
            }
            is Outcome.Failed -> {
                if (outcome.permanent) {
                    fail(operation, outcome.code, outcome.message, null, null)
                } else if (outcome.code in INTERRUPTIBLE && networkLeft(before)) {
                    store.release(id, 0, "INTERRUPTED", "The network changed while this was being sent.")
                    Verdict.RETRY
                } else if (!outcome.counts) {
                    val delay = SyncPolicy.backoff(operation.networkFailures + 1, config.baseDelayMs, config.maxDelayMs, config.jitterPercent, random())
                    store.release(id, clock() + delay, outcome.code, outcome.message)
                    store.deferOrigin(operation.account, operation.origin, clock() + delay, outcome.code)
                    failed(operation, outcome.code, outcome.message, null, true)
                    Verdict.RETRY
                } else {
                    retry(operation, config, outcome.code, outcome.message, null, null, null)
                }
            }
            is Outcome.Answered -> answered(operation, config, outcome, token)
        }
    }

    /** Whether the phone itself went offline or moved to another network. */
    private fun networkLeft(before: NetworkState): Boolean {
        val deadline = System.nanoTime() + networkGraceMs * 1_000_000
        while (true) {
            val now = network()
            if (!now.connected || now.type != before.type) return true
            if (System.nanoTime() >= deadline) return false
            Thread.sleep(50)
        }
    }

    /** [token] is the account's token the request was sent with, if any. */
    private fun answered(operation: ClaimedOperation, config: SyncConfig, answer: Outcome.Answered, token: String?): Verdict {
        val id = operation.id
        val code = "HTTP_${answer.status}"
        return when (SyncPolicy.classify(answer.status)) {
            Verdict.SUCCESS -> {
                store.complete(id, answer.status, answer.body)
                report(operation, "OperationCompleted", JSONObject().put("operationId", id).put("statusCode", answer.status))
                Verdict.SUCCESS
            }
            Verdict.CONFLICT -> {
                store.conflict(id, answer.status, answer.body)
                report(operation, "ConflictDetected", JSONObject().put("operationId", id).put("statusCode", answer.status))
                Verdict.CONFLICT
            }
            Verdict.AUTH -> {
                val current = store.authorization(operation.account, operation.origin)
                val foreign = current == null && token == null && store.hasToken(operation.account)
                when {
                    // Signing in again would not change what these requests send.
                    operation.authorizesItself || foreign -> refused(operation, code, answer)
                    current == token -> signInNeeded(operation, code)
                    else -> {
                        store.release(id, 0, code, "The token was replaced while this was being sent.")
                        Verdict.RETRY
                    }
                }
            }
            Verdict.RETRY -> {
                val wait = SyncPolicy.retryAfter(answer.retryAfter, clock())
                if (wait != null) store.deferOrigin(operation.account, operation.origin, clock() + wait, code)
                retry(operation, config, code, "The server answered ${answer.status}.", answer.status, answer.body, wait)
            }
            Verdict.PERMANENT -> refused(operation, code, answer)
        }
    }

    private fun refused(operation: ClaimedOperation, code: String, answer: Outcome.Answered) =
        fail(operation, code, "The server rejected the request (${answer.status}).", answer.status, answer.body)

    private fun signInNeeded(operation: ClaimedOperation, code: String): Verdict {
        store.requireAuthentication(operation.account)
        store.release(operation.id, 0, code, "The server requires a new sign-in.")
        report(operation, "AuthenticationRequired", JSONObject().put("account", operation.account))
        return Verdict.AUTH
    }

    private fun retry(
        operation: ClaimedOperation, config: SyncConfig, code: String, message: String, status: Int?, body: String?, wait: Long?,
    ): Verdict {
        if (operation.attempts >= operation.maxAttempts) return fail(operation, code, message, status, body)
        // "Retry-After: 0" would use up every attempt within moments.
        val delay = wait?.takeIf { it > 0 } ?: SyncPolicy.backoff(operation.attempts, config.baseDelayMs, config.maxDelayMs, config.jitterPercent, random())
        store.retryLater(operation.id, clock() + delay, code, message, status)
        failed(operation, code, message, status, true)
        return Verdict.RETRY
    }

    private fun fail(operation: ClaimedOperation, code: String, message: String, status: Int?, body: String?): Verdict {
        store.fail(operation.id, code, message, status, body)
        failed(operation, code, message, status, false)
        return Verdict.PERMANENT
    }

    private fun failed(operation: ClaimedOperation, code: String, message: String, status: Int?, willRetry: Boolean) = report(
        operation, "OperationFailed",
        JSONObject().put("operationId", operation.id).put("code", code).put("message", message)
            .put("statusCode", status).put("willRetry", willRetry),
    )

    /** Say nothing about an account that was switched away from meanwhile. */
    private fun report(operation: ClaimedOperation, event: String, payload: JSONObject) {
        if (store.activeAccount() == operation.account) emit(event, payload)
    }

    private inner class UploadProgress(private val operation: ClaimedOperation) : UploadListener {
        private var reported = 0L

        override fun mayContinue() = !(operation.unmeteredOnly && network().run { connected && metered })

        override fun location(url: String?) {
            store.saveUpload(operation.id, url)
        }

        override fun progress(sent: Long, total: Long) {
            val now = clock()
            if (now - reported < 500 && sent < total) return
            reported = now
            store.saveProgress(operation.id, sent, total)
            report(operation, "UploadProgress", JSONObject().put("operationId", operation.id).put("sent", sent).put("total", total))
        }
    }
}
