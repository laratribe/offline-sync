import CryptoKit
import SQLite3
import XCTest
@testable import OfflineSync

/// Bugs that were found by reading the code. Mirrored in RegressionTest.kt.
final class RegressionTests: Harness {
    private let chunk = 5 * 1024 * 1024
    private var received = Data()

    private var origin: String { OfflineSyncPolicy.origin(server.url)! }

    /// A tus server that keeps what it gets. `special` may answer instead.
    private func serveTus(location: String = "/files/1", special: @escaping (ReceivedRequest) -> Reply?) {
        server.handler = { [unowned self] request in
            if let reply = special(request) { return reply }
            switch request.method {
            case "POST": return .status(201, "", ["Location": location])
            case "HEAD": return .status(200, "", ["Upload-Offset": "\(received.count)"])
            default:
                received.append(request.body)
                return .status(204, "", ["Upload-Offset": "\(received.count)"])
            }
        }
    }

    private func errorCode(_ id: String) throws -> String? { try find(id, "error_code") as? String }

    private func inBackground(_ block: @escaping () throws -> Void) -> XCTestExpectation {
        let done = expectation(description: "run")
        DispatchQueue.global().async {
            try? block()
            done.fulfill()
        }
        return done
    }

    // MARK: - Queue

    func testCompletingAnOperationAndReleasingItsDependentsIsOneStep() throws {
        let parent = try enqueue()
        try enqueue("/x", ["depends_on": [parent]])
        _ = try store.claim("default", metered: false)
        var db: OpaquePointer?
        sqlite3_open(directory.appendingPathComponent("queue.sqlite").path, &db)
        let sql = "CREATE TRIGGER broken BEFORE DELETE ON dependencies BEGIN SELECT RAISE(ABORT, 'broken'); END"
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        assertError("DATABASE_ERROR") { try store.complete(parent, status: 200, body: nil) }
        XCTAssertEqual(try status(parent), "syncing", "otherwise the dependent waits forever")
    }

    func testAnUnavailableKeyFailsNothing() throws {
        let ids = [try enqueue(), try enqueue()]
        relaunch(cipher: OfflineSyncCipher { throw OfflineSyncError("SECURE_STORAGE_UNAVAILABLE", "The Keychain is busy.") })
        assertError("SECURE_STORAGE_UNAVAILABLE") { try runner.run("background") }
        relaunch()
        for id in ids { XCTAssertEqual(try status(id), "pending") }
        XCTAssertEqual(try number(ids[0], "attempts"), 0)

        server.reply(.status(200))
        server.reply(.status(200))
        now += 60_000
        XCTAssertEqual(try runner.run("timer"), 2)
    }

    func testAnUnreadableTokenAsksForSignIn() throws {
        try store.setAccount("u", authorization: "Bearer t", origin: origin)
        relaunch(cipher: Harness.cipher(9))
        let id = try enqueue()
        _ = try? runner.run("manual")
        XCTAssertTrue(try store.authenticationRequired("u"))
        XCTAssertEqual(try status(id), "pending")
        XCTAssertTrue(eventNames.contains("AuthenticationRequired"))
        XCTAssertEqual(server.requests.count, 0)
    }

    func testACancelledOperationDoesNotBlockItsIdempotencyKey() throws {
        let first = try enqueue("/x", ["idempotency_key": "k1"])
        _ = try store.cancel(first)
        let second = try operation("/x", ["idempotency_key": "k1"])
        XCTAssertEqual(second["status"] as? String, "pending")
        XCTAssertNotEqual(second["id"] as? String, first)
    }

    func testIncompleteFilesGetDefaultsAndBrokenOnesAreRefused() throws {
        let file = try tempFile(10)
        let files = { (extra: [String: Any]) -> [String: Any] in ["files": [["name": "photo", "path": file.path].merging(extra) { $1 }]] }
        let id = try enqueue("/x", files([:]))
        let listed = (try store.list(["pending"], limit: 10, after: 0)[0]["files"] as? [[String: Any]])?.first
        XCTAssertEqual(listed?["filename"] as? String, file.lastPathComponent)
        XCTAssertEqual(listed?["mime"] as? String, "application/octet-stream")
        server.reply(.status(200))
        try runner.run("manual")
        XCTAssertEqual(try status(id), "completed")

        for bad in [["name": ""], ["name": "a\"b"], ["filename": "a\r\nX: 1"], ["mime": "a/b\r\nX: 1"]] {
            assertError("INVALID_OPERATION") { try enqueue("/x", files(bad)) }
        }
        assertError("INVALID_OPERATION") { try enqueue("/x", files([:]).merging(["fields": ["a\"\r\nX": "1"]]) { $1 }) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.filesDirectory.path), [])
    }

    func testRowsNeverGrowPastWhatAndroidCanRead() throws {
        // Under the 1 MB body limit, but every quote is escaped when it is stored.
        let quotes = String(repeating: "\"", count: 1_040_000)
        assertError("INVALID_OPERATION") { try enqueue("/x", ["body": quotes]) }

        let id = try enqueue("/x", ["body": String(repeating: "x", count: 1_040_000)])
        server.reply(.status(409))
        try runner.run("manual")
        assertError("INVALID_OPERATION") { _ = try store.resolve(id, action: "resend", body: quotes, headers: nil) }
        XCTAssertEqual(try status(id), "conflict")

        // Bytes that are not text take three times the space once decoded.
        _ = try store.resolve(id, action: "resend", body: nil, headers: nil)
        _ = try store.claim("default", metered: false)
        try store.complete(id, status: 200, body: String(repeating: "\u{FFFD}", count: 524_288))
        XCTAssertLessThanOrEqual((try find(id, "response_body") as? String)?.utf8.count ?? 0, 524_288)
    }

    // MARK: - Scheduling

    func testTheNextRunIsPlannedForTheCurrentNetwork() throws {
        XCTAssertNil(try runner.nextRun())
        state = OfflineSyncNetworkState(connected: true, type: "cellular", metered: true)
        try enqueue("/x", ["unmetered_only": true])
        let normal = try enqueue()
        server.reply(.status(503))
        try runner.run("manual")
        XCTAssertEqual(try runner.nextRun()?.at, now + 5000, "not at once, for the operation that needs Wi-Fi")
        XCTAssertEqual(try runner.nextRun()?.unmetered, false)

        _ = try store.cancel(normal)
        XCTAssertEqual(try runner.nextRun()?.unmetered, true)
        state.metered = false
        XCTAssertEqual(try runner.nextRun()?.at, 0)
        try store.setMeta("paused", "1")
        XCTAssertNil(try runner.nextRun())
    }

    func testAFailedHealthCheckHoldsBackEveryServer() throws {
        try configure(["health_url": "http://127.0.0.1:1/up"])
        try enqueue()
        try runner.run("background")
        XCTAssertEqual(server.requests.count, 0)
        XCTAssertEqual(try store.nextAttemptAt("default"), now + 30_000)
    }

    func testRetryAfterZeroStillWaits() throws {
        server.reply(.status(503, "", ["Retry-After": "0"]))
        let id = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(try number(id, "next_attempt_at"), now + 5000)
    }

    // MARK: - Stopping

    func testAStopBetweenTakingAndSendingIsNotLost() throws {
        server.reply(.status(200))
        let id = try enqueue()
        onNetwork = { [unowned self] in runner.stop() }
        try runner.run("background")
        XCTAssertEqual(server.requests.count, 0)
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try number(id, "attempts"), 0)

        onNetwork = {}
        try runner.run("manual")
        XCTAssertEqual(try status(id), "completed")
    }

    func testARunThatWasStoppedBeforeItStartedSendsNothing() throws {
        server.reply(.status(200))
        let id = try enqueue()
        let signal = OfflineSyncStopSignal()
        runner.stop(signal)
        try runner.run("background", wait: true, signal: signal)
        XCTAssertEqual(server.requests.count, 0)
        try runner.run("manual")
        XCTAssertEqual(try status(id), "completed")
    }

    func testStoppingOneRunLeavesAnotherAlone() throws {
        server.handler = { _ in
            usleep(500_000)
            return .status(200)
        }
        try configure(["timeout_ms": 10_000])
        let id = try enqueue()
        let done = inBackground { [runner] in try runner!.run("manual") }
        usleep(200_000)
        runner.stop(OfflineSyncStopSignal())
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try status(id), "completed")
    }

    // MARK: - Accounts

    func testALate401ForAnOldTokenDoesNotUndoANewSignIn() throws {
        try store.setAccount("u", authorization: "Bearer old", origin: origin)
        server.handler = { [unowned self] request in
            if request.header("Authorization") == "Bearer new" { return .status(200) }
            try! store.setAccount("u", authorization: "Bearer new", origin: origin)
            return .status(401)
        }
        let id = try enqueue()
        try runner.run("manual")
        XCTAssertFalse(try store.authenticationRequired("u"))
        XCTAssertEqual(try status(id), "completed")
        XCTAssertEqual(server.requests.count, 2)
    }

    func testA401OnlyHoldsTheAccountWhenItsTokenWasRefused() throws {
        try store.setAccount("u", authorization: "Bearer t", origin: origin)
        server.reply(.status(401))
        server.reply(.status(200))
        let own = try enqueue("/x", ["headers": ["authorization": "Basic own"], "priority": 1])
        let normal = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(try errorCode(own), "HTTP_401")
        XCTAssertEqual(try status(own), "failed")
        XCTAssertEqual(try status(normal), "completed")

        // The token belongs to another server, so signing in again cannot help.
        try store.setAccount("v", authorization: "Bearer t", origin: "https://api.test:443")
        server.reply(.status(401))
        let elsewhere = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(try status(elsewhere), "failed")
        XCTAssertFalse(try store.authenticationRequired("v"))
    }

    func testSigningOutStopsTheRequestInFlight() throws {
        for (index, delete) in [false, true].enumerated() {
            try store.setAccount("u", authorization: "Bearer t", origin: origin)
            try configure(["timeout_ms": 30_000])
            server.reply(.hang)
            let id = try enqueue()
            let done = inBackground { [runner] in try runner!.run("manual") }
            while server.requests.count <= index { usleep(10_000) }
            try runner.clearAccount("u", deleteOperations: delete)
            let result = XCTWaiter.wait(for: [done], timeout: 3)
            runner.stop()
            XCTAssertEqual(result, .completed, "the request must not go on")
            try store.setAccount("u", authorization: nil, origin: nil)
            XCTAssertFalse(try store.authenticationRequired("u"))
            if delete {
                assertError("NOT_FOUND") { _ = try store.find(id) }
            } else {
                XCTAssertEqual(try status(id), "pending")
            }
        }
    }

    func testSigningOutCancelsUploadsTheSystemIsSending() throws {
        final class System: OfflineSyncBackgroundUploader {
            var taken: Set<String> = [], cancelled: Set<String> = []
            let store: OfflineSyncStore
            init(_ store: OfflineSyncStore) { self.store = store }
            func activeOperations() -> Set<String>? { taken }
            func cancel(_ operations: Set<String>) { cancelled.formUnion(operations) }
            func upload(_ request: URLRequest, body: URL, operationId: String) -> Bool {
                try! store.detach(operationId)
                taken.insert(operationId)
                return true
            }
        }
        let system = System(store)
        runner.background = system
        transport.background = system
        let other = try enqueue("/x", upload(tempFile(10)))
        try runner.run("manual")
        try store.setAccount("u", authorization: "Bearer old", origin: origin)
        let ids = [try enqueue("/x", upload(tempFile(10))), try enqueue("/x", upload(tempFile(10)))]
        try runner.run("manual")
        let claim = try XCTUnwrap(store.detachedClaim(ids[0]))

        // Several uploads were sent with the old token. Their 401s arrive after the new sign-in.
        try store.setAccount("u", authorization: "Bearer new", origin: origin)
        XCTAssertEqual(try runner.settle(claim, .answered(status: 401, body: nil, retryAfter: nil), runner.config(), token: "Bearer old"), .retry)
        XCTAssertFalse(try store.authenticationRequired("u"))

        try runner.clearAccount("u", deleteOperations: true)
        XCTAssertEqual(system.cancelled, [ids[1]], "not those of other accounts, nor what already ended")
        XCTAssertTrue(system.taken.contains(other))
    }

    func testSigningOutAnotherAccountLeavesTheRequestAlone() throws {
        try configure(["timeout_ms": 10_000])
        server.handler = { _ in
            usleep(500_000)
            return .status(200)
        }
        let id = try enqueue()
        let done = inBackground { [runner] in try runner!.run("manual") }
        usleep(200_000)
        try runner.clearAccount("someone-else", deleteOperations: true)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try status(id), "completed")
    }

    // MARK: - Resumable uploads

    private func resumable(_ size: Int) throws -> String { try enqueue("/files", upload(tempFile(size), ["protocol": "tus"])) }

    func testALockedUploadIsTriedAgain() throws {
        var heads = 0, patches = 0
        serveTus {
            if $0.method == "PATCH" {
                patches += 1
                if patches == 1 { return .disconnect }
            }
            if $0.method == "HEAD" {
                heads += 1
                if heads == 1 { return .status(423, "", ["Retry-After": "60"]) }
            }
            return nil
        }
        let id = try resumable(100)
        try runner.run("manual")
        now += 5000
        try runner.run("timer")
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try number(id, "next_attempt_at"), now + 60_000)
        now += 60_000
        try runner.run("timer")
        XCTAssertEqual(try status(id), "completed")
    }

    func testAnUploadTheServerDidNotStoreIsNotReportedAsCompleted() throws {
        var patches = 0
        serveTus {
            guard $0.method == "PATCH" else { return nil }
            patches += 1
            return patches == 1 ? .status(204, "", ["Upload-Offset": "0"]) : nil
        }
        let id = try resumable(100)
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try errorCode(id), "UPLOAD_OFFSET_MISMATCH")
        now += 5000
        try runner.run("timer")
        XCTAssertEqual(try status(id), "completed")
        XCTAssertEqual(received.count, 100)
    }

    func testAnExpiredUploadStartsAgain() throws {
        var patches = 0
        var gone = false
        serveTus { [unowned self] in
            if $0.method == "PATCH" {
                patches += 1
                if patches == 2 { gone = true }
            }
            if $0.method == "POST" {
                gone = false
                received = Data()
            }
            return gone ? .status(404) : nil
        }
        let id = try resumable(chunk + 100)
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        now += 5000
        try runner.run("timer")
        XCTAssertEqual(try status(id), "completed")
        XCTAssertEqual(received.count, chunk + 100)
    }

    func testA401FromAnUploadHostWithoutTheTokenDoesNotHoldTheAccount() throws {
        try store.setAccount("u", authorization: "Bearer t", origin: origin)
        var patches = 0
        serveTus(location: server.url.replacingOccurrences(of: "127.0.0.1", with: "localhost") + "/files/1") {
            guard $0.method == "PATCH" else { return nil }
            XCTAssertNil($0.header("Authorization"))
            patches += 1
            return patches == 1 ? .status(401) : nil
        }
        let id = try resumable(100)
        try runner.run("manual")
        XCTAssertFalse(try store.authenticationRequired("u"))
        XCTAssertEqual(try status(id), "pending")
        now += 5000
        try runner.run("timer")
        XCTAssertEqual(try status(id), "completed")
    }

    func testAnUploadForWifiPausesWhenTheNetworkBecomesMetered() throws {
        serveTus { [unowned self] in
            if $0.method == "PATCH" { state.metered = true }
            return nil
        }
        let id = try enqueue("/files", upload(tempFile(chunk + 100), ["protocol": "tus"]).merging(["unmetered_only": true]) { $1 })
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(received.count, chunk)
        XCTAssertEqual(try number(id, "attempts"), 0)
        state.metered = false
        try runner.run("connectivity")
        XCTAssertEqual(try status(id), "completed")
        XCTAssertEqual(received.count, chunk + 100)
    }
}
