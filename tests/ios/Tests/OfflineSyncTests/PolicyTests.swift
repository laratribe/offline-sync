import XCTest
@testable import OfflineSync

/// The Kotlin suite runs the same vectors, so both platforms retry alike.
final class PolicyTests: XCTestCase {
    private var vectors: [String: Any] = [:]

    override func setUpWithError() throws {
        // Read in place: some Xcode versions copy a linked folder as a broken link.
        let url = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../Fixtures/policy-vectors.json").standardizedFileURL
        vectors = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    private func each(_ name: String) -> [[String: Any]] { vectors[name] as! [[String: Any]] }
    private func int(_ value: Any?) -> Int64? { (value as? NSNumber)?.int64Value }

    func testClassify() {
        for pair in vectors["classify"] as! [[Any]] {
            XCTAssertEqual(OfflineSyncPolicy.classify(pair[0] as! Int).rawValue, pair[1] as! String, "\(pair)")
        }
    }

    func testBackoff() {
        for v in each("backoff") {
            XCTAssertEqual(OfflineSyncPolicy.backoff(
                attempt: v["attempt"] as! Int, base: int(v["base"])!, max: int(v["max"])!, jitterPercent: v["jitter"] as! Int, random: v["random"] as! Double
            ), int(v["expected"]), "\(v)")
        }
    }

    func testRetryAfter() {
        for v in each("retry_after") {
            XCTAssertEqual(OfflineSyncPolicy.retryAfter(v["header"] as? String, now: int(vectors["retry_after_now"])!), int(v["expected"]), "\(v)")
        }
    }

    func testOrigin() {
        for v in each("origin") { XCTAssertEqual(OfflineSyncPolicy.origin(v["url"] as! String), v["expected"] as? String) }
    }
}
