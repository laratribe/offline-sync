import Foundation

enum OfflineSyncOutcome {
    case answered(status: Int, body: String?, retryAfter: String?)
    /// `counts` is false when the server was never reached.
    case failed(code: String, message: String, counts: Bool, permanent: Bool)
    /// We stopped it ourselves.
    case stopped
    /// Handed to the system's background session, which reports the outcome later.
    case detached
}

/// Whoever wants to know how an upload is getting on.
struct OfflineSyncUploadListener {
    let progress: (_ sent: Int64, _ total: Int64) throws -> Void
    let location: (_ url: String) throws -> Void
    /// Asked before each part of a resumable upload.
    var mayContinue: () -> Bool = { true }
}

/// Moves whole uploads out of the process, so they continue while it is suspended.
protocol OfflineSyncBackgroundUploader: AnyObject {
    /// False when the system would not take it; it is then sent in-process.
    func upload(_ request: URLRequest, body: URL, operationId: String) -> Bool
    /// Operations the system still works on. Nil when that is not known yet.
    func activeOperations() -> Set<String>?
    func cancel(_ operations: Set<String>)
}

protocol OfflineSyncTransport: AnyObject {
    func send(_ operation: OfflineSyncClaim, authorization: String?, config: OfflineSyncConfig, uploads: OfflineSyncUploadListener) throws -> OfflineSyncOutcome
    func probe(_ url: String, config: OfflineSyncConfig) -> Bool

    /// Cancel the current request, and refuse new ones until `start()`.
    func stop()
    func start()
}

/// Blocking HTTP for the sync thread. Never call it on the main thread.
final class OfflineSyncHttpTransport: NSObject, OfflineSyncTransport, URLSessionDataDelegate {
    private static let tusChunk: Int64 = 5 * 1024 * 1024

    /// The upload is gone, or its address has expired. A new one can be created.
    private static let expired = [403, 404, 410]

    private final class Exchange {
        let done = DispatchSemaphore(value: 0)
        let limit: Int
        let progress: ((Int64, Int64) -> Void)?
        var body = Data()
        var error: Error?

        init(limit: Int, progress: ((Int64, Int64) -> Void)?) {
            self.limit = limit
            self.progress = progress
        }
    }

    private struct Answer {
        let status: Int
        let body: String?
        let response: HTTPURLResponse
    }

    private let directory: URL
    weak var background: OfflineSyncBackgroundUploader?
    private let lock = NSLock()
    private var exchanges: [Int: Exchange] = [:]
    private var current: URLSessionTask?
    private var stopped = false

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// `directory` receives multipart bodies while they are being sent.
    init(directory: URL) {
        self.directory = directory
    }

    func stop() {
        lock.lock()
        stopped = true
        let task = current
        lock.unlock()
        task?.cancel()
    }

    func start() { lock.withLock { stopped = false } }

    func probe(_ url: String, config: OfflineSyncConfig) -> Bool {
        guard let url = URL(string: url) else { return false }
        let answer = try? exchange(URLRequest(url: url), timeoutMs: min(config.timeoutMs, 10_000), limit: 0)
        return (200...299).contains(answer?.status ?? 0)
    }

    func send(_ operation: OfflineSyncClaim, authorization: String?, config: OfflineSyncConfig, uploads: OfflineSyncUploadListener) throws -> OfflineSyncOutcome {
        let files = operation.payload["files"] as? [[String: Any]] ?? []

        for file in files {
            let path = file["path"] as? String ?? ""
            let name = (path as NSString).lastPathComponent
            if !FileManager.default.fileExists(atPath: path) {
                return .failed(code: "FILE_NOT_FOUND", message: "The file \(name) no longer exists.", counts: true, permanent: true)
            }
            if !FileManager.default.isReadableFile(atPath: path) {
                return .failed(code: "FILE_UNREADABLE", message: "The file \(name) can no longer be read.", counts: true, permanent: true)
            }
        }

        guard let target = operation.payload["url"] as? String, let url = URL(string: target) else {
            return .failed(code: "INVALID_REQUEST", message: "The request could not be built.", counts: true, permanent: true)
        }

        var request = Self.request(url, operation)
        request.httpMethod = operation.method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        for (name, value) in operation.payload["headers"] as? [String: Any] ?? [:] {
            request.setValue(value as? String ?? "\(value)", forHTTPHeaderField: name)
        }
        request.setValue(operation.idempotencyKey, forHTTPHeaderField: config.idempotencyHeader)

        do {
            if files.isEmpty {
                if let body = operation.payload["body"] as? String {
                    request.httpBody = Data(body.utf8)
                    if request.value(forHTTPHeaderField: "Content-Type") == nil {
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    }
                }
                return outcome(try exchange(request, timeoutMs: config.timeoutMs, limit: config.maxResponseBytes))
            }

            if files[0]["protocol"] as? String == "tus" {
                return try tus(operation, request: request, file: files[0], authorization: authorization, config: config, uploads: uploads)
            }

            let body = directory.appendingPathComponent("\(operation.id)-body")
            let boundary = "offline-sync-\(operation.id)"
            try writeMultipart(operation.payload, files: files, boundary: boundary, to: body)
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

            if let background, background.upload(request, body: body, operationId: operation.id) { return .detached }

            defer { try? FileManager.default.removeItem(at: body) }
            var failure: Error?
            var reported: Int64 = -1
            let answer = try exchange(request, file: body, timeoutMs: config.uploadTimeoutMs, limit: config.maxResponseBytes) {
                reported = $0
                do { try uploads.progress($0, $1) } catch { failure = error }
            }
            if let failure { throw failure }
            // The system may skip the last report, or every one of a quick upload.
            let total = (try? FileManager.default.attributesOfItem(atPath: body.path)[.size] as? NSNumber)?.int64Value ?? 0
            if (200...299).contains(answer.status), reported < total { try uploads.progress(total, total) }
            return outcome(answer)
        } catch let error as URLError {
            if lock.withLock({ stopped }) { return .stopped }
            return Self.classify(error)
        }
    }

    /// An upload outlives the network it began on, so the system must know too
    /// which networks are allowed.
    private static func request(_ url: URL, _ operation: OfflineSyncClaim) -> URLRequest {
        var request = URLRequest(url: url)
        request.allowsExpensiveNetworkAccess = !operation.unmeteredOnly
        request.allowsConstrainedNetworkAccess = !operation.unmeteredOnly
        return request
    }

    static func classify(_ error: Error) -> OfflineSyncOutcome {
        switch (error as? URLError)?.code {
        case .cannotFindHost?, .dnsLookupFailed?:
            return .failed(code: OfflineSyncStore.unreachable, message: "The server name could not be resolved.", counts: false, permanent: false)
        case .cannotConnectToHost?, .notConnectedToInternet?, .internationalRoamingOff?, .dataNotAllowed?, .callIsActive?:
            return .failed(code: OfflineSyncStore.unreachable, message: "The server could not be reached.", counts: false, permanent: false)
        case .appTransportSecurityRequiresSecureConnection?:
            return .failed(code: "TLS_FAILED", message: "App Transport Security refused the connection.", counts: true, permanent: true)
        case .secureConnectionFailed?, .serverCertificateHasBadDate?, .serverCertificateUntrusted?,
             .serverCertificateHasUnknownRoot?, .serverCertificateNotYetValid?, .clientCertificateRejected?, .clientCertificateRequired?:
            return .failed(code: "TLS_FAILED", message: "A secure connection could not be established.", counts: true, permanent: false)
        case .timedOut?:
            return .failed(code: "TIMEOUT", message: "The server did not answer in time.", counts: true, permanent: false)
        default:
            return .failed(code: "CONNECTION_LOST", message: "The connection was lost before the server answered.", counts: true, permanent: false)
        }
    }

    private func outcome(_ answer: Answer) -> OfflineSyncOutcome {
        .answered(status: answer.status, body: answer.body, retryAfter: answer.response.value(forHTTPHeaderField: "Retry-After"))
    }

    // MARK: - One request

    private func exchange(
        _ original: URLRequest, file: URL? = nil, data: Data? = nil, timeoutMs: Int64, limit: Int, progress: ((Int64, Int64) -> Void)? = nil
    ) throws -> Answer {
        var request = original
        request.timeoutInterval = Double(timeoutMs) / 1000

        let task: URLSessionTask
        if let file {
            task = session.uploadTask(with: request, fromFile: file)
        } else if let data {
            task = session.uploadTask(with: request, from: data)
        } else {
            task = session.dataTask(with: request)
        }

        let exchange = Exchange(limit: limit, progress: progress)
        let isStopped = lock.withLock { () -> Bool in
            exchanges[task.taskIdentifier] = exchange
            current = task
            return stopped
        }
        defer {
            lock.withLock {
                exchanges[task.taskIdentifier] = nil
                current = nil
            }
        }
        if isStopped { task.cancel() } else { task.resume() }

        // timeoutInterval restarts with every byte, so a trickling server needs this too.
        if exchange.done.wait(timeout: .now() + .milliseconds(Int(timeoutMs) + 1000)) == .timedOut {
            task.cancel()
            throw URLError(.timedOut)
        }
        if let error = exchange.error { throw (error as? URLError) ?? URLError(.networkConnectionLost) }
        guard let response = task.response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return Answer(
            status: response.statusCode,
            body: exchange.body.isEmpty ? nil : String(decoding: exchange.body, as: UTF8.self),
            response: response
        )
    }

    private func exchange(for task: URLSessionTask) -> Exchange? { lock.withLock { exchanges[task.taskIdentifier] } }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let exchange = exchange(for: dataTask) else { return }
        exchange.body.append(data.prefix(max(0, exchange.limit - exchange.body.count)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let exchange = exchange(for: task) else { return }
        exchange.error = error
        exchange.done.signal()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        exchange(for: task)?.progress?(totalBytesSent, totalBytesExpectedToSend)
    }

    /// A redirect would replay a body, and possibly a token, to a place nobody chose.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    // MARK: - Files

    private func writeMultipart(_ payload: [String: Any], files: [[String: Any]], boundary: String, to target: URL) throws {
        do {
            try? FileManager.default.removeItem(at: target)
            guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: OfflineSyncStore.protection) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }

            for (name, value) in payload["fields"] as? [String: Any] ?? [:] {
                try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            for file in files {
                let (name, filename, mime) = (file["name"] as? String ?? "file", file["filename"] as? String ?? "file", file["mime"] as? String ?? "application/octet-stream")
                try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n".utf8))
                let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: file["path"] as? String ?? ""))
                defer { try? input.close() }
                while try autoreleasepool(invoking: { () -> Bool in
                    guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                    try output.write(contentsOf: chunk)
                    return true
                }) {}
                try output.write(contentsOf: Data("\r\n".utf8))
            }
            try output.write(contentsOf: Data("--\(boundary)--\r\n".utf8))
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw OfflineSyncStore.isDiskFull(error)
                ? OfflineSyncError("STORAGE_FULL", "There is no space to prepare the upload.")
                : OfflineSyncError("FILE_UNREADABLE", "The upload could not be prepared.")
        }
    }

    /// Resumable upload, tus 1.0.0: create once, then continue from the server's offset.
    private func tus(
        _ operation: OfflineSyncClaim, request: URLRequest, file: [String: Any], authorization: String?,
        config: OfflineSyncConfig, uploads: OfflineSyncUploadListener
    ) throws -> OfflineSyncOutcome {
        let path = file["path"] as? String ?? ""
        let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber
        guard let total = size?.int64Value, let input = FileHandle(forReadingAtPath: path) else {
            return .failed(code: "FILE_UNREADABLE", message: "The file can no longer be read.", counts: true, permanent: true)
        }
        defer { try? input.close() }

        // The upload URL may be on another host, which must not see the token.
        func trusted(_ url: URL) -> Bool { OfflineSyncPolicy.origin(url.absoluteString) == operation.origin }
        // Such a host refusing us says nothing about the account's sign-in.
        func expired(_ status: Int, _ url: URL) -> Bool { Self.expired.contains(status) || (status == 401 && !trusted(url)) }
        func tusRequest(_ method: String, _ url: URL) -> URLRequest {
            var request = Self.request(url, operation)
            request.httpMethod = method
            request.setValue("1.0.0", forHTTPHeaderField: "Tus-Resumable")
            if let authorization, trusted(url) {
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
            }
            return request
        }

        var location = operation.uploadUrl.flatMap { URL(string: $0) }
        var offset: Int64 = 0

        if let known = location {
            let answer = try exchange(tusRequest("HEAD", known), timeoutMs: config.timeoutMs, limit: 0)
            let position = answer.response.value(forHTTPHeaderField: "Upload-Offset").flatMap { Int64($0) }
            if (200...299).contains(answer.status), let position, (0...total).contains(position) {
                offset = position
            } else if (200...299).contains(answer.status) || expired(answer.status, known) {
                location = nil
            } else {
                return outcome(answer)
            }
        }

        if location == nil {
            var fields = (operation.payload["fields"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
            fields["filename"] = file["filename"] as? String
            fields["filetype"] = file["mime"] as? String
            var create = request
            create.httpMethod = "POST"
            create.setValue("1.0.0", forHTTPHeaderField: "Tus-Resumable")
            create.setValue("\(total)", forHTTPHeaderField: "Upload-Length")
            create.setValue(fields.map { name, value in
                name.replacingOccurrences(of: "[ ,]", with: "_", options: .regularExpression) + " " + Data(value.utf8).base64EncodedString()
            }.joined(separator: ","), forHTTPHeaderField: "Upload-Metadata")

            let answer = try exchange(create, timeoutMs: config.timeoutMs, limit: config.maxResponseBytes)
            guard (200...299).contains(answer.status) else { return outcome(answer) }
            guard let header = answer.response.value(forHTTPHeaderField: "Location"),
                  let target = URL(string: header, relativeTo: create.url)?.absoluteURL else {
                return .failed(code: "INVALID_RESPONSE", message: "The server did not say where to upload to.", counts: true, permanent: true)
            }
            guard target.scheme?.lowercased() == "https" || config.allowInsecure else {
                return .failed(code: "INVALID_RESPONSE", message: "The server asked for an insecure upload.", counts: true, permanent: true)
            }
            try uploads.location(target.absoluteString)
            location = target
            if total == 0 { return outcome(answer) }
        }

        guard let target = location else { return .stopped }
        var last = OfflineSyncOutcome.answered(status: 204, body: nil, retryAfter: nil)

        let mismatch = OfflineSyncOutcome.failed(
            code: "UPLOAD_OFFSET_MISMATCH", message: "The upload will continue from the server's position.", counts: true, permanent: false
        )

        while offset < total {
            guard uploads.mayContinue() else { return .stopped }
            let length = min(Self.tusChunk, total - offset)
            guard (try? input.seek(toOffset: UInt64(offset))) != nil,
                  let chunk = try? input.read(upToCount: Int(length)), Int64(chunk.count) == length else {
                return .failed(code: "FILE_UNREADABLE", message: "The file changed while it was being sent.", counts: true, permanent: true)
            }
            var patch = tusRequest("PATCH", target)
            patch.setValue("application/offset+octet-stream", forHTTPHeaderField: "Content-Type")
            patch.setValue("\(offset)", forHTTPHeaderField: "Upload-Offset")

            let answer = try exchange(patch, data: chunk, timeoutMs: config.uploadTimeoutMs, limit: config.maxResponseBytes)
            // 409 here means our offset is stale, not that the data conflicts.
            if answer.status == 409 { return mismatch }
            if expired(answer.status, target) {
                return .failed(code: "UPLOAD_EXPIRED", message: "The upload expired and will start again.", counts: true, permanent: false)
            }
            last = outcome(answer)
            guard (200...299).contains(answer.status) else { return last }

            // Believe what the server says it stored, or an incomplete file would count as sent.
            if let next = answer.response.value(forHTTPHeaderField: "Upload-Offset") {
                guard let position = Int64(next), position > offset, position <= total else { return mismatch }
                offset = position
            } else {
                offset += length
            }
            try uploads.progress(offset, total)
        }
        return last
    }
}
