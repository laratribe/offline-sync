#if os(iOS)
import BackgroundTasks
import Foundation
import Network
import UIKit
import UserNotifications

/// Named in nativephp.json. NativePHP calls it from the app's init(), also when
/// iOS launches the app in the background, and before launching has finished:
/// the only time BGTaskScheduler accepts registrations.
func initializeOfflineSync() {
    OfflineSyncEngine.shared.start()
}

/// Connects the runner to iOS: network path, app lifecycle, background tasks,
/// the background URLSession and event delivery.
final class OfflineSyncEngine {
    static let shared = OfflineSyncEngine()

    static let refreshTask = "com.laratribe.offlinesync.refresh"
    static let processingTask = "com.laratribe.offlinesync.processing"

    let store: OfflineSyncStore
    let runner: OfflineSyncRunner
    private let transport: OfflineSyncHttpTransport
    private let uploader: OfflineSyncUploadSession

    private let queue = DispatchQueue(label: "laratribe.offline-sync", qos: .utility)
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var state = OfflineSyncNetworkState(connected: false, type: "unknown", metered: false)
    private var timer: DispatchWorkItem?
    private var started = false
    private var foreground = false
    /// Completed since the app was last open.
    private var unannounced = 0

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = support.appendingPathComponent("laratribe-offline-sync", isDirectory: true)
        store = OfflineSyncStore(directory: directory, cipher: .keychain())
        transport = OfflineSyncHttpTransport(directory: directory.appendingPathComponent("files", isDirectory: true))
        uploader = OfflineSyncUploadSession()

        // The runner needs closures over a finished self, hence the indirection.
        runner = OfflineSyncRunner(
            store: store, transport: transport,
            network: { OfflineSyncEngine.shared.network() },
            emit: { OfflineSyncEngine.emit($0, $1) },
            networkGrace: 1
        )
        runner.background = uploader
        transport.background = uploader
    }

    func start() {
        guard !started else { return }
        started = true

        for identifier in [Self.refreshTask, Self.processingTask] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] in self?.handle($0) }
        }
        uploader.start(
            store: store, runner: runner,
            launched: { [weak self] in self?.autoSync("launch") },
            finished: { [weak self] in self?.uploadFinished(completed: $0) }
        )

        monitor.pathUpdateHandler = { [weak self] in self?.pathChanged($0) }
        monitor.start(queue: DispatchQueue(label: "laratribe.offline-sync.network"))

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.lock.withLock {
                self?.foreground = true
                self?.unannounced = 0
            }
            self?.autoSync("foreground")
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.lock.withLock { self?.foreground = false }
            self?.enteredBackground()
        }
    }

    // MARK: - Connectivity

    func network() -> OfflineSyncNetworkState { lock.withLock { state } }

    /// "Satisfied" means there is a route, not that the internet answers. iOS has
    /// no public way to ask that, so the request itself (or health_url) is the test.
    private func pathChanged(_ path: NWPath) {
        let type = path.usesInterfaceType(.wifi) ? "wifi"
            : path.usesInterfaceType(.cellular) ? "cellular"
            : path.usesInterfaceType(.wiredEthernet) ? "ethernet" : "unknown"
        let connected = path.status == .satisfied
        let now = OfflineSyncNetworkState(connected: connected, type: connected ? type : "none", metered: path.isExpensive || path.isConstrained)

        let changed = lock.withLock { () -> Bool in
            defer { state = now }
            return state != now
        }
        guard changed else { return }

        Self.emit("ConnectivityChanged", ["connected": now.connected, "type": now.type, "metered": now.metered])
        if connected {
            performInTime { signal in
                try self.store.forgetNetworkBackoff()
                if try self.runner.config().autoSync { try self.sync("connectivity", signal) }
            }
        }
    }

    // MARK: - Running

    private func perform(_ block: @escaping () throws -> Void) {
        queue.async {
            do {
                try block()
            } catch let error as OfflineSyncError {
                NativeLog.error("OfflineSync \(error.code): \(error.message)")
            } catch {
                // The type only. Messages can contain URLs or user data.
                NativeLog.error("OfflineSync unexpected \(type(of: error))")
            }
        }
    }

    /// The same, with iOS asked not to suspend us before it is done. A request
    /// cut off by suspension would count as a lost connection.
    private func performInTime(_ block: @escaping (OfflineSyncStopSignal) throws -> Void) {
        let signal = OfflineSyncStopSignal()
        // Only this run: any other has its own time, or that of a background task.
        let time = OfflineSyncBackgroundTime { [weak self] in self?.runner.stop(signal) }
        perform {
            defer { time.end() }
            try block(signal)
        }
    }

    func requestSync(_ reason: String) { performInTime { try self.sync(reason, $0) } }

    private func autoSync(_ reason: String) {
        performInTime { if try self.runner.config().autoSync { try self.sync(reason, $0) } }
    }

    private func uploadFinished(completed: Bool) {
        // Holds the app awake until the notification is handed over too.
        let time = OfflineSyncBackgroundTime {}
        notifyCompleted(completed ? 1 : 0) { time.end() }
        requestSync("background")
    }

    /// After enqueue(). Asks for background time first, in case we are suspended next.
    func operationAdded() {
        performInTime { signal in
            try self.schedule()
            if try self.runner.config().autoSync { try self.sync("enqueue", signal) }
        }
    }

    private func sync(_ reason: String, _ signal: OfflineSyncStopSignal) throws {
        defer { rescheduleQuietly() }
        let completed = try runner.run(reason, signal: signal)
        let time = OfflineSyncBackgroundTime {}
        notifyCompleted(completed) { time.end() }
    }

    private func rescheduleQuietly() {
        do {
            try schedule()
        } catch {
            NativeLog.error("OfflineSync could not schedule: \((error as? OfflineSyncError)?.code ?? "UNKNOWN_ERROR")")
            // Before the first unlock after a restart the queue cannot be read.
            // Without a new request, iOS would not run us again until the app is opened.
            submit(earliest: Date(timeIntervalSinceNow: 900))
        }
    }

    /// iOS suspends us within seconds. Ask for time to finish the current run.
    private func enteredBackground() {
        performInTime { signal in
            if try self.runner.config().autoSync { try self.sync("background", signal) } else { try self.schedule() }
        }
    }

    // MARK: - Background tasks

    /// Arrange for the next due operation: a timer while we run, iOS for after.
    /// Whether and when iOS grants a task depends on battery, usage and settings.
    private func schedule() throws {
        let config = try runner.config()
        let due = try runner.nextRun()?.at

        let work = due.map { _ in DispatchWorkItem { [weak self] in self?.requestSync("timer") } }
        lock.withLock {
            timer?.cancel()
            timer = nil
        }
        if let due, let work, config.autoSync {
            let delay = due - Int64(Date().timeIntervalSince1970 * 1000)
            if delay > 0 {
                lock.withLock { timer = work }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(Int(delay)), execute: work)
            }
        }

        guard let due, config.background else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTask)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTask)
            return
        }

        submit(earliest: Date(timeIntervalSince1970: Double(due) / 1000))
    }

    private func submit(earliest: Date) {
        let refresh = BGAppRefreshTaskRequest(identifier: Self.refreshTask)
        refresh.earliestBeginDate = earliest
        let processing = BGProcessingTaskRequest(identifier: Self.processingTask)
        processing.requiresNetworkConnectivity = true
        processing.earliestBeginDate = earliest
        for request in [refresh, processing] {
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                // Background App Refresh is off, or this is the simulator. The
                // queue is synced when the app is next opened.
                NativeLog.debug("OfflineSync background task not scheduled: \((error as NSError).code)")
            }
        }
    }

    private func handle(_ task: BGTask) {
        let finish = OfflineSyncOnce { task.setTaskCompleted(success: $0) }
        let signal = OfflineSyncStopSignal()
        task.expirationHandler = { [weak self] in
            self?.runner.stop(signal)
            self?.runner.stop()
            finish.call(false)
        }
        // On a cold launch the first network state arrives moments after us.
        queue.asyncAfter(deadline: .now() + 0.5) {
            // First, because after expiry there may be no time left to ask again.
            self.rescheduleQuietly()
            do {
                guard try self.runner.config().background else { return finish.call(true) }
                let completed = try self.runner.run("background", wait: true, signal: signal)
                try self.schedule()
                // iOS may suspend us as soon as the task is completed.
                self.notifyCompleted(completed) { finish.call(true) }
            } catch {
                NativeLog.error("OfflineSync background run failed: \((error as? OfflineSyncError)?.code ?? "UNKNOWN_ERROR")")
                finish.call(false)
            }
        }
    }

    // MARK: - Reporting

    func status() throws -> [String: Any] {
        let account = try store.activeAccount()
        let state = network()
        var result: [String: Any] = [
            "account": account,
            "counts": try store.counts(account),
            "running": runner.isRunning,
            "paused": try store.meta("paused") == "1",
            "authentication_required": try store.authenticationRequired(account),
            "connected": state.connected,
            "connection_type": state.type,
            "metered": state.metered,
            "background_available": Self.backgroundRefreshAvailable(),
            "platform": "ios",
        ]
        result["last_sync_at"] = try store.meta("last_sync_at").flatMap { Int64($0) }
        result["next_attempt_at"] = try store.nextAttemptAt(account).flatMap { $0 > 0 ? $0 : nil }
        result["recovered_at"] = try store.meta("recovered_at").flatMap { Int64($0) }
        result["recovered_operations"] = try store.meta("recovered_operations").flatMap { Int($0) }
        return result
    }

    private static func backgroundRefreshAvailable() -> Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return false }
        let read = { UIApplication.shared.backgroundRefreshStatus == .available }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    /// Tell PHP. With no live screen nobody hears it, which is fine: the queue
    /// holds the truth and events only announce that it changed.
    static func emit(_ event: String, _ payload: [String: Any]) {
        DispatchQueue.main.async {
            LaravelBridge.shared.send?("LaraTribe\\OfflineSync\\Events\\\(event)", payload)
        }
    }

    /// Tell the user, unless they are looking at the app. `done` is always called.
    private func notifyCompleted(_ completed: Int, done: @escaping () -> Void) {
        // The next notification replaces this one, so it must include it.
        let count = lock.withLock { () -> Int in
            if completed == 0 || foreground { return 0 }
            unannounced += completed
            return unannounced
        }
        guard count > 0, let config = try? runner.config(), config.notify else { return done() }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard [.authorized, .provisional].contains(settings.authorizationStatus) else { return done() }
            let content = UNMutableNotificationContent()
            content.title = config.notifyTitle
            content.body = config.notifyBody.replacingOccurrences(of: ":count", with: "\(count)")
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "laratribe.offline-sync", content: content, trigger: nil)) { _ in done() }
        }
    }
}

/// Asks iOS to keep the app running, until `end()` or until time is up.
private final class OfflineSyncBackgroundTime {
    private let lock = NSLock()
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private var ended = false

    init(expired: @escaping () -> Void) {
        let granted = UIApplication.shared.beginBackgroundTask(withName: "offline-sync") {
            expired()
            self.end()
        }
        let late = lock.withLock { () -> Bool in
            identifier = granted
            return ended
        }
        if late { release() }
    }

    func end() {
        lock.withLock { ended = true }
        release()
    }

    private func release() {
        let granted = lock.withLock { () -> UIBackgroundTaskIdentifier in
            defer { identifier = .invalid }
            return identifier
        }
        if granted != .invalid { UIApplication.shared.endBackgroundTask(granted) }
    }
}

/// Expiry and completion race; a BGTask must be completed exactly once.
private final class OfflineSyncOnce {
    private let lock = NSLock()
    private var action: ((Bool) -> Void)?

    init(_ action: @escaping (Bool) -> Void) { self.action = action }

    func call(_ value: Bool) {
        let action = lock.withLock { () -> ((Bool) -> Void)? in
            defer { self.action = nil }
            return self.action
        }
        action?(value)
    }
}
#endif
