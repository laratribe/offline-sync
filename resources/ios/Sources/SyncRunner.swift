import Foundation

struct OfflineSyncNetworkState: Equatable {
    var connected: Bool
    var type: String
    var metered: Bool
}

/// Ends one run, whether it is waiting, busy or yet to begin.
final class OfflineSyncStopSignal {
    private let lock = NSLock()
    private var value = false
    fileprivate(set) var requested: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Sends what is due, one operation at a time, and records every outcome.
/// Knows nothing about iOS scheduling; see OfflineSyncEngine for that.
///
/// Mirrored in SyncRunner.kt.
final class OfflineSyncRunner {
    private let store: OfflineSyncStore
    private let transport: OfflineSyncTransport
    private let network: () -> OfflineSyncNetworkState
    private let emit: (_ event: String, _ payload: [String: Any]) -> Void
    private let clock: () -> Int64
    private let random: () -> Double
    /// How long the system may take to notice that the network is gone.
    private let networkGrace: TimeInterval
    weak var background: OfflineSyncBackgroundUploader?

    private let running = NSLock()
    private let flags = NSLock()
    private var again = false
    /// The run that holds `running`, and what it is sending.
    private var active: OfflineSyncStopSignal?
    private var sending: OfflineSyncClaim?
    private var progressReported: [String: Int64] = [:]

    init(
        store: OfflineSyncStore, transport: OfflineSyncTransport, network: @escaping () -> OfflineSyncNetworkState,
        emit: @escaping (String, [String: Any]) -> Void,
        clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        random: @escaping () -> Double = { Double.random(in: 0..<1) },
        networkGrace: TimeInterval = 0
    ) {
        self.store = store
        self.transport = transport
        self.network = network
        self.emit = emit
        self.clock = clock
        self.random = random
        self.networkGrace = networkGrace
    }

    var isRunning: Bool { flags.withLock { active != nil } }

    func config() throws -> OfflineSyncConfig {
        let json = try store.meta("config").flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        return OfflineSyncConfig(json ?? [:])
    }

    /// Finish up quickly: the operating system is taking our time away. With a
    /// `signal`, end only the run it was given to, even if that has yet to start.
    func stop(_ signal: OfflineSyncStopSignal? = nil) {
        flags.withLock {
            signal?.requested = true
            guard let active, signal == nil || signal === active else { return }
            active.requested = true
            transport.stop()
        }
    }

    /// Sign out. Requests already on their way for the account are cancelled,
    /// also those the system is sending.
    func clearAccount(_ account: String, deleteOperations: Bool) throws {
        let ids = try store.sending(account)
        try store.clearAccount(account, deleteOperations: deleteOperations)
        if flags.withLock({ sending?.account == account }) { stop() }
        if !ids.isEmpty { background?.cancel(Set(ids)) }
    }

    /// When to run next, and whether nothing can be sent before there is an
    /// unmetered network. Nil when nothing waits, or when the queue is held.
    func nextRun() throws -> (at: Int64, unmetered: Bool)? {
        let account = try store.activeAccount()
        if try store.meta("paused") == "1" || store.authenticationRequired(account) { return nil }

        // On a metered network, operations that refuse one must not hide when
        // the others are due.
        let normal = try store.nextAttemptAt(account, metered: true)
        let state = network()
        if let normal, state.connected && state.metered { return (normal, false) }
        return try store.nextAttemptAt(account).map { ($0, normal == nil) }
    }

    /// Run until nothing is due. If a run is already active it is asked to look
    /// again, so two callers never send in parallel. With `wait`, stay until
    /// that run ends. Returns completed operations.
    @discardableResult
    func run(_ reason: String, wait: Bool = false, signal: OfflineSyncStopSignal = OfflineSyncStopSignal()) throws -> Int {
        flags.withLock { again = true }
        var completed = 0
        while !signal.requested && flags.withLock({ again }) {
            if wait { running.lock() } else if !running.try() { return completed }
            flags.withLock {
                active = signal
                if !signal.requested { transport.start() }
            }
            defer {
                flags.withLock { active = nil }
                running.unlock()
            }
            while flags.withLock({ () -> Bool in
                let more = again && !signal.requested
                if more { again = false }
                return more
            }) { completed += try pass(reason, signal) }
        }
        return completed
    }

    private func pass(_ reason: String, _ signal: OfflineSyncStopSignal) throws -> Int {
        // Without a background session nothing can be alive outside this process.
        let alive: Set<String>?
        if let background { alive = background.activeOperations() } else { alive = [] }
        try store.recoverInterrupted(alive: alive)

        let config = try config()
        try store.expire(olderThan: clock() - config.retentionMs)

        let account = try store.activeAccount()
        var completed = 0
        var failed = 0
        var started = false

        while try !signal.requested && mayRun(account) {
            let state = network()
            guard state.connected, let due = try store.nextAttemptAt(account, metered: state.metered), due <= clock() else { break }

            if !started {
                if !config.healthUrl.isEmpty && !transport.probe(config.healthUrl, config: config) {
                    if signal.requested { break }
                    let delay = max(backoff(1, config), 30_000)
                    try store.deferOrigin(account, nil, until: clock() + delay, code: OfflineSyncStore.unreachable)
                    break
                }
                started = true
                emit("SyncStarted", ["reason": reason])
            }

            guard let operation = try store.claim(account, metered: state.metered) else { continue }
            flags.withLock { sending = operation }
            defer { flags.withLock { sending = nil } }
            switch try process(operation, config) {
            case .success?: completed += 1
            case .permanent?: failed += 1
            default: break
            }
        }

        let counts = try store.counts(account)
        let conflicts = counts["conflict"] ?? 0
        if started { try store.setMeta("last_sync_at", "\(clock())") }
        // Conflicts found while PHP was not running are reported again here.
        if started || conflicts > 0 {
            emit("SyncFinished", [
                "reason": reason, "completed": completed, "failed": failed, "conflicts": conflicts, "remaining": counts["pending"] ?? 0,
            ])
        }
        return completed
    }

    private func mayRun(_ account: String) throws -> Bool {
        try store.meta("paused") != "1" && store.activeAccount() == account && !store.authenticationRequired(account)
    }

    private func backoff(_ attempt: Int, _ config: OfflineSyncConfig) -> Int64 {
        OfflineSyncPolicy.backoff(attempt: attempt, base: config.baseDelayMs, max: config.maxDelayMs, jitterPercent: config.jitterPercent, random: random())
    }

    private func process(_ operation: OfflineSyncClaim, _ config: OfflineSyncConfig) throws -> OfflineSyncVerdict? {
        // Signing out between taking and sending it must not go unnoticed.
        guard try mayStillSend(operation) else {
            try store.release(operation.id, at: 0, code: "INTERRUPTED", message: "The account was signed out or switched.")
            return .retry
        }

        do {
            let token = try store.authorization(operation.account, origin: operation.origin)
            let before = network()
            let outcome = try transport.send(
                operation, authorization: token, config: config,
                uploads: OfflineSyncUploadListener(
                    progress: { [weak self] in try self?.progress(operation, sent: $0, total: $1) },
                    location: { [weak self] in try self?.store.saveUpload(operation.id, url: $0) },
                    mayContinue: { [weak self] in
                        guard let state = self?.network() else { return false }
                        return !(operation.unmeteredOnly && state.connected && state.metered)
                    }
                )
            )
            if case .detached = outcome, try !mayStillSend(operation) { background?.cancel([operation.id]) }
            if case let .failed(code, _, _, permanent) = outcome, !permanent, Self.interruptible.contains(code), networkLeft(before) {
                try store.release(operation.id, at: 0, code: "INTERRUPTED", message: "The network changed while this was being sent.")
                return .retry
            }
            return try settle(operation, outcome, config, token: token)
        } catch let error as OfflineSyncError {
            if error.code == OfflineSyncCipher.unreadable { return try signInNeeded(operation, error.code) }
            // Storage trouble on our side. Keep the operation and stop hammering it.
            try store.release(operation.id, at: clock() + config.baseDelayMs, code: error.code, message: error.message)
            throw error
        }
    }

    /// Failures that losing the network causes too.
    private static let interruptible: Set<String> = ["CONNECTION_LOST", "TIMEOUT"]

    /// Whether the phone itself went offline or moved to another network.
    private func networkLeft(_ before: OfflineSyncNetworkState) -> Bool {
        let deadline = Date().addingTimeInterval(networkGrace)
        while true {
            let now = network()
            if !now.connected || now.type != before.type { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func mayStillSend(_ operation: OfflineSyncClaim) throws -> Bool {
        try store.activeAccount() == operation.account && store.sending(operation.account).contains(operation.id)
    }

    /// Record what became of an operation. Also used for uploads that finished
    /// in the system's background session. `token` is the account's token the
    /// request was sent with, if any.
    @discardableResult
    func settle(_ operation: OfflineSyncClaim, _ outcome: OfflineSyncOutcome, _ config: OfflineSyncConfig, token: String?) throws -> OfflineSyncVerdict? {
        switch outcome {
        case .detached:
            return nil // Already marked, before the system could report back.
        case .stopped:
            try store.release(operation.id, at: 0, code: "INTERRUPTED", message: "Sending was interrupted by the system.")
            return .retry
        case let .failed(code, message, counts, permanent):
            if permanent { return try fail(operation, code, message, nil, nil) }
            if counts { return try retry(operation, config, code, message, nil, nil, nil) }
            let until = clock() + backoff(operation.networkFailures + 1, config)
            try store.release(operation.id, at: until, code: code, message: message)
            try store.deferOrigin(operation.account, operation.origin, until: until, code: code)
            try failed(operation, code, message, nil, willRetry: true)
            return .retry
        case let .answered(status, body, retryAfter):
            return try answered(operation, config, status, body, retryAfter, token)
        }
    }

    private func answered(
        _ operation: OfflineSyncClaim, _ config: OfflineSyncConfig, _ status: Int, _ body: String?, _ retryAfter: String?, _ token: String?
    ) throws -> OfflineSyncVerdict {
        let id = operation.id
        let code = "HTTP_\(status)"
        let verdict = OfflineSyncPolicy.classify(status)
        switch verdict {
        case .success:
            if try store.complete(id, status: status, body: body) {
                try report(operation, "OperationCompleted", ["operationId": id, "statusCode": status])
            }
        case .conflict:
            if try store.conflict(id, status: status, body: body) {
                try report(operation, "ConflictDetected", ["operationId": id, "statusCode": status])
            }
        case .auth:
            let current = try store.authorization(operation.account, origin: operation.origin)
            let foreign = try current == nil && token == nil && store.hasToken(operation.account)
            // Signing in again would not change what these requests send.
            if operation.authorizesItself || foreign { return try refused(operation, code, status, body) }
            if current == token { return try signInNeeded(operation, code) }
            try store.release(id, at: 0, code: code, message: "The token was replaced while this was being sent.")
            return .retry
        case .retry:
            let wait = OfflineSyncPolicy.retryAfter(retryAfter, now: clock())
            if let wait { try store.deferOrigin(operation.account, operation.origin, until: clock() + wait, code: code) }
            return try retry(operation, config, code, "The server answered \(status).", status, body, wait)
        case .permanent:
            return try refused(operation, code, status, body)
        }
        return verdict
    }

    private func refused(_ operation: OfflineSyncClaim, _ code: String, _ status: Int, _ body: String?) throws -> OfflineSyncVerdict {
        try fail(operation, code, "The server rejected the request (\(status)).", status, body)
    }

    private func signInNeeded(_ operation: OfflineSyncClaim, _ code: String) throws -> OfflineSyncVerdict {
        try store.requireAuthentication(operation.account)
        try store.release(operation.id, at: 0, code: code, message: "The server requires a new sign-in.")
        try report(operation, "AuthenticationRequired", ["account": operation.account])
        return .auth
    }

    private func retry(
        _ operation: OfflineSyncClaim, _ config: OfflineSyncConfig, _ code: String, _ message: String, _ status: Int?, _ body: String?, _ wait: Int64?
    ) throws -> OfflineSyncVerdict {
        if operation.attempts >= operation.maxAttempts { return try fail(operation, code, message, status, body) }
        // "Retry-After: 0" would use up every attempt within moments.
        let delay = wait.flatMap { $0 > 0 ? $0 : nil } ?? backoff(operation.attempts, config)
        try store.retryLater(operation.id, at: clock() + delay, code: code, message: message, status: status)
        try failed(operation, code, message, status, willRetry: true)
        return .retry
    }

    private func fail(_ operation: OfflineSyncClaim, _ code: String, _ message: String, _ status: Int?, _ body: String?) throws -> OfflineSyncVerdict {
        if try store.fail(operation.id, code: code, message: message, status: status, body: body) {
            try failed(operation, code, message, status, willRetry: false)
        }
        return .permanent
    }

    private func failed(_ operation: OfflineSyncClaim, _ code: String, _ message: String, _ status: Int?, willRetry: Bool) throws {
        var payload: [String: Any] = ["operationId": operation.id, "code": code, "message": message, "willRetry": willRetry]
        payload["statusCode"] = status
        try report(operation, "OperationFailed", payload)
    }

    /// Say nothing about an account that was switched away from meanwhile.
    private func report(_ operation: OfflineSyncClaim, _ event: String, _ payload: [String: Any]) throws {
        if try store.activeAccount() == operation.account { emit(event, payload) }
    }

    func progress(_ operation: OfflineSyncClaim, sent: Int64, total: Int64) throws {
        let now = clock()
        let due = flags.withLock { () -> Bool in
            if sent < total && now - (progressReported[operation.id] ?? 0) < 500 { return false }
            progressReported[operation.id] = sent < total ? now : nil
            return true
        }
        guard due else { return }
        try store.saveProgress(operation.id, sent: sent, total: total)
        try report(operation, "UploadProgress", ["operationId": operation.id, "sent": sent, "total": total])
    }
}
