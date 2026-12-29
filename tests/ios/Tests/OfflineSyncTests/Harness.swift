import CryptoKit
import XCTest
@testable import OfflineSync

/// A real queue and HTTP client against a local server, with a clock we control.
class Harness: XCTestCase {
    var directory: URL!
    var server: LocalServer!
    var store: OfflineSyncStore!
    var runner: OfflineSyncRunner!
    var transport: OfflineSyncHttpTransport!
    var now: Int64 = 1_792_000_000_000
    var state = OfflineSyncNetworkState(connected: true, type: "wifi", metered: false)
    /// Runs each time the engine looks at the network, which it does just before it takes an operation.
    var onNetwork: () -> Void = {}
    private let lock = NSLock()
    private var recorded: [(String, [String: Any])] = []
    var events: [(String, [String: Any])] { lock.withLock { recorded } }
    var eventNames: [String] { events.map(\.0) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
        server = try LocalServer()
        launch()
        try configure()
    }

    override func tearDown() {
        store.close()
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    static func cipher(_ byte: UInt8 = 7) -> OfflineSyncCipher { OfflineSyncCipher { SymmetricKey(data: Data(repeating: byte, count: 32)) } }

    /// What a process start does.
    func launch(cipher: OfflineSyncCipher = Harness.cipher()) {
        store = OfflineSyncStore(directory: directory, cipher: cipher, clock: { [unowned self] in now })
        transport = OfflineSyncHttpTransport(directory: store.filesDirectory)
        runner = OfflineSyncRunner(
            store: store, transport: transport, network: { [unowned self] in onNetwork(); return state },
            emit: { [unowned self] name, payload in lock.withLock { recorded.append((name, payload)) } },
            clock: { [unowned self] in now }, random: { 0.5 }
        )
    }

    func relaunch(cipher: OfflineSyncCipher = Harness.cipher()) {
        store.close()
        launch(cipher: cipher)
    }

    func configure(_ values: [String: Any] = [:]) throws {
        let config = ["allow_insecure": true, "jitter_percent": 0, "timeout_ms": 1000].merging(values) { $1 }
        try store.setMeta("config", String(decoding: JSONSerialization.data(withJSONObject: config), as: UTF8.self))
    }

    func operation(_ path: String = "/items", _ values: [String: Any] = [:]) throws -> [String: Any] {
        try store.enqueue(["url": server.url + path, "method": "POST", "body": "{\"a\":1}"].merging(values) { $1 }, config: runner.config())
    }

    @discardableResult
    func enqueue(_ path: String = "/items", _ values: [String: Any] = [:]) throws -> String { try operation(path, values)["id"] as! String }

    func upload(_ file: URL, _ options: [String: Any] = [:]) -> [String: Any] {
        ["files": [["name": "photo", "path": file.path, "filename": "p.bin", "mime": "image/png"].merging(options) { $1 }], "fields": ["caption": "Hi"]]
    }

    func tempFile(_ size: Int) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("source-\(UUID().uuidString).bin")
        try Data((0..<size).map { UInt8($0 % 251) }).write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    func find(_ id: String, _ key: String) throws -> Any? { try store.find(id)[key] }
    func status(_ id: String) throws -> String? { try find(id, "status") as? String }
    func number(_ id: String, _ key: String) throws -> Int64? { try find(id, key) as? Int64 }

    func assertError(_ code: String, line: UInt = #line, _ block: () throws -> Void) {
        XCTAssertThrowsError(try block(), line: line) { XCTAssertEqual(($0 as? OfflineSyncError)?.code, code, line: line) }
    }
}
