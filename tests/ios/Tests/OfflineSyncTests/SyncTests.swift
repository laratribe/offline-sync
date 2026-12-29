import XCTest
@testable import OfflineSync

final class SyncTests: Harness {
    private var origin: String { OfflineSyncPolicy.origin(server.url)! }

    func testSendsAndCompletes() throws {
        try store.setAccount("u", authorization: "Bearer t", origin: origin)
        server.reply(.status(201, "{\"id\":9}"))
        let id = try enqueue()
        XCTAssertEqual(try runner.run("manual"), 1)
        let request = server.requests[0]
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(String(decoding: request.body, as: UTF8.self), "{\"a\":1}")
        XCTAssertEqual(request.header("Content-Type"), "application/json")
        XCTAssertEqual(request.header("Authorization"), "Bearer t")
        XCTAssertEqual(request.header("Idempotency-Key"), try find(id, "idempotency_key") as? String)
        XCTAssertEqual(try find(id, "response_body") as? String, "{\"id\":9}")
        XCTAssertEqual(eventNames, ["SyncStarted", "OperationCompleted", "SyncFinished"])
    }

    func testEveryMethodWorks() throws {
        for method in ["GET", "PUT", "PATCH", "DELETE"] {
            server.reply(.status(200))
            _ = try store.enqueue(["url": server.url + "/x", "method": method], config: runner.config())
            try runner.run("manual")
            XCTAssertEqual(server.requests.last?.method, method)
        }
    }

    func testStaysQuietOffline() throws {
        state.connected = false
        let id = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try number(id, "attempts"), 0)
        XCTAssertTrue(events.isEmpty)
    }

    func testResendsWithTheSameKeyWhenTheAnswerIsLost() throws {
        server.reply(.disconnect)
        server.reply(.status(200))
        let id = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try find(id, "error_code") as? String, "CONNECTION_LOST")
        XCTAssertEqual(server.requests.count, 1, "the system must not resend by itself")
        now += 5000
        try runner.run("timer")
        XCTAssertEqual(try status(id), "completed")
        XCTAssertEqual(server.requests[0].header("Idempotency-Key"), server.requests[1].header("Idempotency-Key"))
    }

    func testTimesOut() throws {
        server.reply(.hang)
        let id = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(try find(id, "error_code") as? String, "TIMEOUT")
        XCTAssertEqual(try number(id, "attempts"), 1)
    }

    func testAnUnreachableServerNeverUsesUpAttempts() throws {
        let id = try enqueue("/x", ["url": "http://127.0.0.1:1/x", "max_attempts": 1])
        let dns = try enqueue("/x", ["url": "http://does-not-exist.invalid/x", "max_attempts": 1])
        for _ in 0..<3 {
            try runner.run("manual")
            now += 4_000_000
        }
        for each in [id, dns] {
            XCTAssertEqual(try status(each), "pending")
            XCTAssertEqual(try number(each, "attempts"), 0)
            XCTAssertEqual(try find(each, "error_code") as? String, "SERVER_UNREACHABLE")
        }
        try runner.run("manual")
        XCTAssertGreaterThan(try store.nextAttemptAt("default")!, now)
        try store.forgetNetworkBackoff()
        XCTAssertEqual(try store.nextAttemptAt("default"), 0)
    }

    func testGivesUpAfterMaxAttemptsAndCanBeRetried() throws {
        let id = try enqueue("/x", ["max_attempts": 2])
        server.reply(.status(500))
        server.reply(.status(500))
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        try runner.run("manual")
        XCTAssertEqual(server.requests.count, 1, "not due yet")
        now += 5000
        try runner.run("timer")
        XCTAssertEqual(try status(id), "failed")
        server.reply(.status(200))
        XCTAssertEqual(try store.retry(nil), 1)
        try runner.run("manual")
        XCTAssertEqual(try status(id), "completed")
    }

    func testHonoursRetryAfterForTheWholeServer() throws {
        server.reply(.status(429, "", ["Retry-After": "60"]))
        let first = try enqueue(), second = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(server.requests.count, 1)
        for id in [first, second] { XCTAssertEqual(try number(id, "next_attempt_at"), now + 60_000) }
        now += 60_000
        server.reply(.status(200))
        server.reply(.status(200))
        XCTAssertEqual(try runner.run("timer"), 2)
    }

    func testValidationErrorsFailAtOnceAndTheQueueMovesOn() throws {
        server.reply(.status(422, "{\"errors\":{}}"))
        server.reply(.status(200))
        let bad = try enqueue(), good = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(try status(bad), "failed")
        XCTAssertEqual(try find(bad, "response_body") as? String, "{\"errors\":{}}")
        XCTAssertEqual(try status(good), "completed")
    }

    func testRedirectsAreNotFollowed() throws {
        server.reply(.status(302, "", ["Location": "/elsewhere"]))
        let id = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(try find(id, "error_code") as? String, "HTTP_302")
        XCTAssertEqual(server.requests.count, 1)
    }

    func testAnExpiredTokenHoldsTheQueueUntilSignIn() throws {
        try store.setAccount("u", authorization: "Bearer old", origin: origin)
        server.reply(.status(401))
        let first = try enqueue()
        try enqueue()
        try runner.run("manual")
        try runner.run("manual")
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(try status(first), "pending")
        XCTAssertEqual(try number(first, "attempts"), 0)
        XCTAssertTrue(eventNames.contains("AuthenticationRequired"))
        try store.setAccount("u", authorization: "Bearer new", origin: origin)
        server.reply(.status(200))
        server.reply(.status(200))
        XCTAssertEqual(try runner.run("manual"), 2)
        XCTAssertEqual(server.requests[1].header("Authorization"), "Bearer new")
    }

    func testDoesNotSendTheTokenElsewhere() throws {
        try store.setAccount("u", authorization: "Bearer t", origin: "https://api.test:443")
        server.reply(.status(200))
        try enqueue()
        try runner.run("manual")
        XCTAssertNil(server.requests[0].header("Authorization"))
    }

    func testResolvesConflicts() throws {
        server.reply(.status(409, "{\"version\":2}"))
        let id = try enqueue("/x", ["headers": ["If-Match": "v1", "X-Kept": "1"]])
        try runner.run("manual")
        XCTAssertEqual(try status(id), "conflict")
        XCTAssertEqual(try find(id, "response_body") as? String, "{\"version\":2}")
        XCTAssertTrue(eventNames.contains("ConflictDetected"))

        _ = try store.resolve(id, action: "resend", body: "{\"merged\":true}", headers: ["X-Overwrite": "1"])
        server.reply(.status(200))
        try runner.run("manual")
        let (first, second) = (server.requests[0], server.requests[1])
        XCTAssertEqual(first.header("If-Match"), "v1")
        XCTAssertNil(second.header("If-Match"))
        XCTAssertEqual(second.header("X-Kept"), "1")
        XCTAssertEqual(second.header("X-Overwrite"), "1")
        XCTAssertEqual(String(decoding: second.body, as: UTF8.self), "{\"merged\":true}")
        XCTAssertNotEqual(first.header("Idempotency-Key"), second.header("Idempotency-Key"))

        server.reply(.status(412))
        let other = try enqueue()
        try runner.run("manual")
        _ = try store.resolve(other, action: "discard", body: nil, headers: nil)
        XCTAssertEqual(try status(other), "completed")
        assertError("INVALID_STATE") { _ = try store.resolve(other, action: "discard", body: nil, headers: nil) }
    }

    func testPauseHoldsTheQueue() throws {
        try store.setMeta("paused", "1")
        let id = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        try store.setMeta("paused", "0")
        server.reply(.status(200))
        try runner.run("manual")
        XCTAssertEqual(try status(id), "completed")
    }

    func testParallelRunsNeverSendTwice() throws {
        server.handler = { _ in .status(200) }
        for _ in 0..<40 { try enqueue() }
        DispatchQueue.concurrentPerform(iterations: 6) { _ = try! runner.run("manual", wait: $0 % 2 == 0) }
        let keys = server.requests.compactMap { $0.header("Idempotency-Key") }
        XCTAssertEqual(keys.count, 40)
        XCTAssertEqual(Set(keys).count, 40)
    }

    func testLosingOrSwitchingTheNetworkCostsNoAttempt() throws {
        for after in [
            OfflineSyncNetworkState(connected: false, type: "none", metered: false),
            OfflineSyncNetworkState(connected: true, type: "cellular", metered: true),
        ] {
            state = OfflineSyncNetworkState(connected: true, type: "wifi", metered: false)
            var requests = 0
            server.handler = { [unowned self] _ in
                requests += 1
                if requests > 1 { return .status(200) }
                state = after
                return .disconnect
            }
            let id = try enqueue("/items", ["max_attempts": 1])
            try runner.run("manual")
            if !after.connected {
                XCTAssertEqual(try status(id), "pending")
                XCTAssertEqual(try number(id, "attempts"), 0)
                state.connected = true
                try runner.run("connectivity")
            }
            XCTAssertEqual(try status(id), "completed")
            XCTAssertEqual(requests, 2)
        }
    }

    func testBeingStoppedByTheSystemCostsNoAttempt() throws {
        server.reply(.hang)
        try configure(["timeout_ms": 30_000])
        let id = try enqueue()
        let done = expectation(description: "stopped")
        DispatchQueue.global().async { [runner] in
            _ = try? runner!.run("background")
            done.fulfill()
        }
        while server.requests.isEmpty { usleep(10_000) }
        runner.stop()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try number(id, "attempts"), 0)
    }

    func testWaitsWhileTheHealthCheckFails() throws {
        try configure(["health_url": server.url + "/up"])
        server.reply(.status(503))
        let id = try enqueue()
        try runner.run("manual")
        XCTAssertEqual(server.requests.map(\.path), ["/up"])
        XCTAssertEqual(try status(id), "pending")
        now += 30_000
        server.reply(.status(200))
        server.reply(.status(200))
        try runner.run("timer")
        XCTAssertEqual(try status(id), "completed")
    }

    func testMeteredNetworksHoldBackUnmeteredOperations() throws {
        state = OfflineSyncNetworkState(connected: true, type: "cellular", metered: true)
        let id = try enqueue("/x", ["unmetered_only": true])
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        state.metered = false
        server.reply(.status(200))
        try runner.run("connectivity")
        XCTAssertEqual(try status(id), "completed")
    }

    func testUploadsACopySoTheOriginalMayDisappear() throws {
        let file = try tempFile(200_000)
        let content = try Data(contentsOf: file)
        let id = try enqueue("/x", upload(file))
        try FileManager.default.removeItem(at: file)
        server.reply(.status(201))
        try runner.run("manual")
        let body = server.requests[0].body
        for part in [content, Data("name=\"photo\"; filename=\"p.bin\"".utf8), Data("name=\"caption\"".utf8)] { XCTAssertNotNil(body.range(of: part)) }
        XCTAssertEqual(try status(id), "completed")
        XCTAssertTrue(eventNames.contains("UploadProgress"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.filesDirectory.path), [])
    }

    func testReportsAMissingFileThatWasNotCopied() throws {
        let file = try tempFile(10)
        let id = try enqueue("/x", upload(file, ["copy": false]))
        try FileManager.default.removeItem(at: file)
        try runner.run("manual")
        XCTAssertEqual(try status(id), "failed")
        XCTAssertEqual(try find(id, "error_code") as? String, "FILE_NOT_FOUND")
        XCTAssertEqual((try find(id, "files") as? [[String: Any]])?.first?["filename"] as? String, "p.bin")
    }

    func testResumesAnUploadAfterTheProcessDied() throws {
        var received = Data()
        var patches = 0
        server.handler = { request in
            switch request.method {
            case "POST": return .status(201, "", ["Location": "/files/1"])
            case "HEAD": return .status(200, "", ["Upload-Offset": "\(received.count)"])
            default:
                XCTAssertEqual(request.header("Upload-Offset"), "\(received.count)")
                patches += 1
                if patches == 2 { return .disconnect }
                received.append(request.body)
                return .status(204, "", ["Upload-Offset": "\(received.count)"])
            }
        }
        let file = try tempFile(6 * 1024 * 1024)
        let id = try enqueue("/files", upload(file, ["protocol": "tus"]))
        try runner.run("manual")
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try number(id, "bytes_sent"), 5 * 1024 * 1024)

        relaunch()
        now += 5000
        try runner.run("launch")
        XCTAssertEqual(try status(id), "completed")
        XCTAssertEqual(received, try Data(contentsOf: file))
        XCTAssertEqual(patches, 3, "the first chunk was not sent again")
    }

    func testHandsUploadsToTheSystemAndRecordsTheOutcomeLater() throws {
        final class System: OfflineSyncBackgroundUploader {
            var taken: [String] = []
            let store: OfflineSyncStore
            init(_ store: OfflineSyncStore) { self.store = store }
            func activeOperations() -> Set<String>? { Set(taken) }
            func cancel(_ operations: Set<String>) { taken.removeAll(where: operations.contains) }
            func upload(_ request: URLRequest, body: URL, operationId: String) -> Bool {
                try! store.detach(operationId)
                taken.append(operationId)
                return true
            }
        }
        let system = System(store)
        runner.background = system
        transport.background = system
        let id = try enqueue("/x", upload(tempFile(100)))
        try runner.run("manual")
        try runner.run("manual")
        XCTAssertEqual(system.taken, [id], "handed over once")
        XCTAssertEqual(try status(id), "syncing")

        let claim = try XCTUnwrap(store.detachedClaim(id))
        XCTAssertEqual(try runner.settle(claim, .answered(status: 201, body: "ok", retryAfter: nil), runner.config(), token: nil), .success)
        XCTAssertEqual(try status(id), "completed")
        XCTAssertEqual(server.requests.count, 0)
    }
}
