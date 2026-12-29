import SQLite3
import XCTest
@testable import OfflineSync

final class QueueTests: Harness {
    private var file: URL { directory.appendingPathComponent("queue.sqlite") }

    private func raw(_ sql: String) {
        var db: OpaquePointer?
        sqlite3_open(file.path, &db)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    func testSurvivesARestart() throws {
        let id = try enqueue()
        relaunch()
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try find(id, "body") as? String, "{\"a\":1}")
    }

    func testRequeuesWhatWasInFlightWhenTheProcessDied() throws {
        let id = try enqueue()
        let key = try store.claim("default", metered: false)!.idempotencyKey
        relaunch()
        XCTAssertEqual(try store.recoverInterrupted(), 1)
        XCTAssertEqual(try status(id), "pending")
        XCTAssertEqual(try find(id, "error_code") as? String, "INTERRUPTED")
        XCTAssertEqual(try find(id, "idempotency_key") as? String, key)
    }

    func testAnOperationThatKeepsKillingTheAppStopsBeingRetried() throws {
        let id = try enqueue("/x", ["max_attempts": 2])
        for _ in 0..<2 {
            _ = try store.claim("default", metered: false)
            relaunch()
            try store.recoverInterrupted()
        }
        XCTAssertEqual(try status(id), "failed")
    }

    func testDetachedUploadsAreLeftToTheSystem() throws {
        let id = try enqueue()
        _ = try store.claim("default", metered: false)
        try store.detach(id)
        relaunch()
        XCTAssertEqual(try store.recoverInterrupted(alive: nil), 0, "not known yet")
        XCTAssertEqual(try store.recoverInterrupted(alive: [id]), 0, "still uploading")
        XCTAssertEqual(try store.recoverInterrupted(alive: []), 1, "cancelled by a force quit")
        XCTAssertEqual(try status(id), "pending")
        // The system reports late after all: that is still a success.
        try store.complete(id, status: 201, body: nil)
        XCTAssertEqual(try status(id), "completed")
    }

    func testNothingSensitiveIsReadableOnDisk() throws {
        try store.setAccount("u1", authorization: "Bearer top-secret-token", origin: "https://api.test:443")
        try enqueue("/secret-path", ["body": "{\"name\":\"Rahul-private\"}"])
        store.close()
        for name in try FileManager.default.subpathsOfDirectory(atPath: directory.path) {
            guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent(name).path) else { continue }
            for secret in ["top-secret-token", "Rahul-private", "secret-path"] { XCTAssertNil(data.range(of: Data(secret.utf8)), secret) }
        }
    }

    func testALostKeyFailsTheOperationInsteadOfTheEngine() throws {
        let id = try enqueue()
        store.close()
        launch(cipher: Harness.cipher(9))
        XCTAssertNil(try store.claim("default", metered: false))
        XCTAssertEqual(try find(id, "error_code") as? String, "PAYLOAD_UNREADABLE")
    }

    func testDeduplicates() throws {
        let first = try enqueue("/x", ["unique_key": "student-1"])
        let second = try operation("/x", ["unique_key": "student-1"])
        XCTAssertEqual(second["id"] as? String, first)
        XCTAssertEqual(second["deduplicated"] as? Bool, true)
        _ = try store.claim("default", metered: false)
        try store.complete(first, status: 200, body: nil)
        XCTAssertNotEqual(try enqueue("/x", ["unique_key": "student-1"]), first)
        XCTAssertEqual(try enqueue("/y", ["idempotency_key": "k1"]), try enqueue("/y", ["idempotency_key": "k1"]))
    }

    func testIsolatesAccounts() throws {
        try store.setAccount("a", authorization: nil, origin: nil)
        let id = try enqueue()
        try store.setAccount("b", authorization: nil, origin: nil)
        XCTAssertNil(try store.claim("b", metered: false))
        XCTAssertEqual(try store.list(["pending"], limit: 10, after: 0).count, 0)
        assertError("NOT_FOUND") { _ = try store.find(id) }
        assertError("NOT_FOUND") { _ = try store.cancel(id) }
        XCTAssertEqual(try store.retry(nil), 0)
        try store.clearAccount("b", deleteOperations: false)
        try store.setAccount("a", authorization: nil, origin: nil)
        XCTAssertEqual(try status(id), "pending")
        try store.clearAccount("a", deleteOperations: true)
        try store.setAccount("a", authorization: nil, origin: nil)
        assertError("NOT_FOUND") { _ = try store.find(id) }
    }

    func testBindsTokensToTheirOrigin() throws {
        try store.setAccount("a", authorization: "Bearer t", origin: "https://api.test:443")
        XCTAssertEqual(try store.authorization("a", origin: "https://api.test:443"), "Bearer t")
        XCTAssertNil(try store.authorization("a", origin: "https://evil.test:443"))
        XCTAssertNil(try store.authorization("b", origin: "https://api.test:443"))
    }

    func testOrdersByPriorityThenAge() throws {
        let first = try enqueue(), second = try enqueue(), urgent = try enqueue("/x", ["priority": 5])
        XCTAssertEqual(try (0..<3).map { _ in try store.claim("default", metered: false)!.id }, [urgent, first, second])
    }

    func testWaitsForDependencies() throws {
        let parent = try enqueue()
        let child = try enqueue("/child", ["priority": 9, "depends_on": [parent]])
        XCTAssertEqual(try store.claim("default", metered: false)?.id, parent)
        XCTAssertNil(try store.claim("default", metered: false))
        try store.fail(parent, code: "HTTP_422", message: "", status: 422, body: nil)
        XCTAssertNil(try store.claim("default", metered: false), "a failed parent holds its children")
        _ = try store.retry(parent)
        _ = try store.claim("default", metered: false)
        try store.complete(parent, status: 200, body: nil)
        XCTAssertEqual(try store.claim("default", metered: false)?.id, child)
        assertError("DEPENDENCY_NOT_FOUND") { try enqueue("/x", ["depends_on": ["nope"]]) }
    }

    func testCancelsWithDependents() throws {
        let parent = try enqueue()
        let child = try enqueue("/x", ["depends_on": [parent]])
        let grandchild = try enqueue("/x", ["depends_on": [child]])
        _ = try store.cancel(parent)
        XCTAssertEqual(try status(grandchild), "cancelled")
        XCTAssertEqual(try find(child, "error_code") as? String, "DEPENDENCY_CANCELLED")
        assertError("INVALID_STATE") { _ = try store.cancel(parent) }
        let sending = try enqueue()
        _ = try store.claim("default", metered: false)
        assertError("INVALID_STATE") { _ = try store.cancel(sending) }
    }

    func testRefusesWhatWebPagesShouldNotSend() throws {
        assertError("INVALID_OPERATION") { try enqueue("/x", ["url": "file:///etc/hosts"]) }
        assertError("INVALID_OPERATION") { try enqueue("/x", ["method": "TRACE"]) }
        try configure(["allow_insecure": false])
        assertError("INVALID_OPERATION") { try enqueue() }
    }

    func testEnforcesLimits() throws {
        try configure(["max_operations": 1, "max_file_bytes": 10])
        let file = try tempFile(11)
        assertError("FILE_TOO_LARGE") { try enqueue("/x", upload(file)) }
        assertError("FILE_NOT_FOUND") { try enqueue("/x", upload(URL(fileURLWithPath: "/nope"))) }
        try enqueue()
        assertError("QUEUE_FULL") { try enqueue() }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.filesDirectory.path), [])
    }

    func testRebuildsACorruptedDatabaseAndKeepsWhatIsReadable() throws {
        for i in 0..<300 { try enqueue("/n/\(i)", ["body": String(repeating: "x", count: 500)]) }
        store.close()
        let handle = try FileHandle(forUpdating: file)
        let pages = try handle.seekToEnd() / 4096
        try handle.seek(toOffset: (pages - 12) * 4096)
        try handle.write(contentsOf: Data(repeating: 0x5A, count: 4 * 4096))
        try handle.close()
        launch()
        let left = try store.counts("default")["pending"] ?? 0
        XCTAssertTrue((200..<300).contains(left), "kept \(left)")
        XCTAssertEqual(try store.meta("recovered_operations"), "\(left)")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("queue.corrupt-") })
        try enqueue()
    }

    func testReplacesAFileThatIsNoDatabaseAtAll() throws {
        try enqueue()
        store.close()
        try Data(repeating: 1, count: 8192).write(to: file)
        try? FileManager.default.removeItem(atPath: file.path + "-wal")
        launch()
        try configure()
        XCTAssertEqual(try status(enqueue()), "pending")
        XCTAssertEqual(try store.meta("recovered_operations"), "0")
    }

    func testRefusesADatabaseFromANewerVersionWithoutTouchingIt() throws {
        try enqueue()
        store.close()
        raw("PRAGMA user_version = 99")
        launch()
        assertError("MIGRATION_FAILED") { _ = try store.counts("default") }
        raw("PRAGMA user_version = \(OfflineSyncStore.migrations.count)")
        XCTAssertEqual(try store.counts("default")["pending"], 1)
    }

    func testReportsAFullDisk() throws {
        try enqueue()
        sqlite3_exec(store.database, "PRAGMA max_page_count = 40", nil, nil, nil)
        assertError("STORAGE_FULL") { for _ in 0..<200 { try enqueue("/x", ["body": String(repeating: "x", count: 4000)]) } }
        XCTAssertGreaterThan(try store.counts("default")["pending"] ?? 0, 0)
    }

    func testReportsALockedDatabase() throws {
        try enqueue()
        var other: OpaquePointer?
        sqlite3_open(file.path, &other)
        sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil)
        assertError("DATABASE_LOCKED") { try enqueue() }
        sqlite3_exec(other, "COMMIT", nil, nil, nil)
        sqlite3_close(other)
        try enqueue()
        XCTAssertEqual(try store.counts("default")["pending"], 2)
    }

    func testHandlesThousandsOfOperationsFromManyThreads() throws {
        DispatchQueue.concurrentPerform(iterations: 2000) { try! enqueue("/n/\($0)", ["body": "{}"]) }
        XCTAssertEqual(try store.counts("default")["pending"], 2000)
        var seen = Set<String>()
        while let claim = try store.claim("default", metered: false) { seen.insert(claim.id) }
        XCTAssertEqual(seen.count, 2000, "each is claimed exactly once")
    }

    func testPurgesFinishedOperationsOnly() throws {
        let done = try enqueue()
        _ = try store.claim("default", metered: false)
        try store.complete(done, status: 200, body: nil)
        try enqueue()
        now += 1000
        XCTAssertEqual(try store.purge(), 1)
        XCTAssertEqual(try store.counts("default")["pending"], 1)
    }
}
