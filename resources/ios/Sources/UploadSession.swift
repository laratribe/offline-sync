#if os(iOS)
import Foundation
import UIKit

/// File uploads in the system's background URLSession. They go on while the app
/// is suspended, and after iOS ends it. When the user force-quits the app, iOS
/// cancels them; the queue then sends them again on the next launch.
final class OfflineSyncUploadSession: NSObject, OfflineSyncBackgroundUploader, URLSessionDataDelegate {
    static let identifier = "laratribe.offline-sync.uploads"

    /// Set by the app delegate when iOS wakes us for finished uploads.
    static var wakeCompletion: (() -> Void)?

    private var store: OfflineSyncStore?
    private var runner: OfflineSyncRunner?
    private var launched: () -> Void = {}
    private var finished: (_ completed: Bool) -> Void = { _ in }
    private var session: URLSession?
    private let lock = NSLock()
    private var responses: [Int: Data] = [:]
    private var known: Set<String>?

    /// `launched` runs once, when the uploads of an earlier process are known;
    /// `finished` after each upload, with whether it completed.
    func start(store: OfflineSyncStore, runner: OfflineSyncRunner, launched: @escaping () -> Void, finished: @escaping (_ completed: Bool) -> Void) {
        self.store = store
        self.runner = runner
        self.launched = launched
        self.finished = finished

        // Reconnects to uploads started by an earlier process.
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.timeoutIntervalForResource = 86_400
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session

        // Uploads that ended meanwhile are reported to the delegate first, so wait
        // a little before treating one that is not listed as lost.
        session.getAllTasks { [weak self] tasks in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                self?.lock.withLock { self?.known = [] }
                self?.launched()
            }
            _ = tasks
        }
    }

    func activeOperations() -> Set<String>? {
        guard let session, lock.withLock({ known != nil }) else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        var ids = Set<String>()
        session.getAllTasks { tasks in
            ids = Set(tasks.compactMap(\.taskDescription))
            semaphore.signal()
        }
        return semaphore.wait(timeout: .now() + 5) == .success ? ids : nil
    }

    /// Each reports back as cancelled, which returns it to the queue if it is still there.
    func cancel(_ operations: Set<String>) {
        session?.getAllTasks { tasks in
            for task in tasks where operations.contains(task.taskDescription ?? "") { task.cancel() }
        }
    }

    func upload(_ request: URLRequest, body: URL, operationId: String) -> Bool {
        guard let session, let store else { return false }
        let task = session.uploadTask(with: request, fromFile: body)
        task.taskDescription = operationId
        // Before resume(), or the outcome could arrive for an unmarked operation.
        guard (try? store.detach(operationId)) != nil else {
            task.cancel()
            return false
        }
        task.resume()
        return true
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            var body = responses[dataTask.taskIdentifier] ?? Data()
            body.append(data.prefix(max(0, 524_288 - body.count)))
            responses[dataTask.taskIdentifier] = body
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let id = task.taskDescription, let claim = try? store?.detachedClaim(id) else { return }
        try? runner?.progress(claim, sent: totalBytesSent, total: totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let body = lock.withLock { responses.removeValue(forKey: task.taskIdentifier) }
        guard let id = task.taskDescription, let store, let runner, let claim = try? store.detachedClaim(id) else { return }

        var completed = false
        do {
            let config = try runner.config()
            let outcome: OfflineSyncOutcome
            if let error {
                outcome = (error as? URLError)?.code == .cancelled ? .stopped : OfflineSyncHttpTransport.classify(error)
            } else if let response = task.response as? HTTPURLResponse {
                outcome = .answered(
                    status: response.statusCode,
                    body: body.map { String(decoding: $0.prefix(config.maxResponseBytes), as: UTF8.self) },
                    retryAfter: response.value(forHTTPHeaderField: "Retry-After")
                )
            } else {
                outcome = OfflineSyncHttpTransport.classify(URLError(.badServerResponse))
            }
            // The token it was sent with, which may have been replaced since. If
            // the system does not say, assume it was not: resending on every 401
            // would never end.
            let sent = try task.originalRequest?.value(forHTTPHeaderField: "Authorization") ?? store.authorization(claim.account, origin: claim.origin)
            completed = try runner.settle(claim, outcome, config, token: claim.authorizesItself ? nil : sent) == .success
        } catch {
            // Left as being sent. The next run finds it gone and requeues it.
            NativeLog.error("OfflineSync could not record an upload: \((error as? OfflineSyncError)?.code ?? "UNKNOWN_ERROR")")
        }
        try? FileManager.default.removeItem(at: store.filesDirectory.appendingPathComponent("\(id)-body"))
        finished(completed)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            Self.wakeCompletion?()
            Self.wakeCompletion = nil
        }
    }
}

/// NativePHP's app delegate does not implement this optional method, and iOS
/// offers no other way to learn that background uploads finished.
extension AppDelegate {
    @objc(application:handleEventsForBackgroundURLSession:completionHandler:)
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if identifier == OfflineSyncUploadSession.identifier {
            OfflineSyncUploadSession.wakeCompletion = completionHandler
        } else {
            completionHandler()
        }
    }
}
#endif
