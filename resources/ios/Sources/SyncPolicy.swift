import Foundation

/// An error with a code the PHP layer maps to an exception.
struct OfflineSyncError: Error {
    let code: String
    let message: String

    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

enum OfflineSyncVerdict: String {
    case success, retry, conflict, auth, permanent
}

/// Retry decisions. Pure functions, mirrored in SyncPolicy.kt and held
/// together by tests/Fixtures/policy-vectors.json.
enum OfflineSyncPolicy {
    private static let maxRetryAfter: Int64 = 604_800_000

    static func classify(_ status: Int) -> OfflineSyncVerdict {
        switch status {
        case 200...299: return .success
        case 401: return .auth
        case 409, 412: return .conflict
        case 408, 423, 425, 429, 500, 502, 503, 504: return .retry
        default: return .permanent
        }
    }

    /// Exponential delay of which `jitterPercent` is random. `random` is 0 to 1.
    static func backoff(attempt: Int, base: Int64, max: Int64, jitterPercent: Int, random: Double) -> Int64 {
        var delay = min(base, max)
        var step = 1
        while step < attempt && delay < max {
            delay = min(delay * 2, max)
            step += 1
        }
        let jitter = delay * Int64(jitterPercent) / 100
        return delay - jitter + Int64(Double(jitter) * random)
    }

    /// Milliseconds to wait, from a Retry-After of seconds or an HTTP date.
    static func retryAfter(_ header: String?, now: Int64) -> Int64? {
        let value = (header ?? "").trimmingCharacters(in: .whitespaces)
        if value.isEmpty { return nil }

        if value.allSatisfy({ ("0"..."9").contains($0) }) {
            guard let seconds = Int64(value) else { return nil }
            return seconds > maxRetryAfter / 1000 ? maxRetryAfter : seconds * 1000
        }

        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "GMT")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = format.date(from: value) else { return nil }
        return min(Swift.max(Int64(date.timeIntervalSince1970 * 1000) - now, 0), maxRetryAfter)
    }

    /// scheme://host:port in lower case. Tokens are bound to this.
    static func origin(_ url: String) -> String? {
        guard let parts = URLComponents(string: url),
              let host = parts.host?.lowercased(), !host.isEmpty,
              let scheme = parts.scheme?.lowercased() else { return nil }
        switch scheme {
        case "https": return "https://\(host):\(parts.port ?? 443)"
        case "http": return "http://\(host):\(parts.port ?? 80)"
        default: return nil
        }
    }
}

/// Settings sent by the PHP layer and stored with the queue, so background runs have them.
struct OfflineSyncConfig {
    private let json: [String: Any]

    init(_ json: [String: Any] = [:]) { self.json = json }

    private func bool(_ key: String, _ fallback: Bool) -> Bool { (json[key] as? NSNumber)?.boolValue ?? fallback }
    private func int(_ key: String, _ fallback: Int64) -> Int64 { (json[key] as? NSNumber)?.int64Value ?? fallback }
    private func string(_ key: String, _ fallback: String) -> String { json[key] as? String ?? fallback }

    var autoSync: Bool { bool("auto_sync", true) }
    var background: Bool { bool("background", true) }
    var unmeteredOnly: Bool { bool("unmetered_only", false) }
    var allowInsecure: Bool { bool("allow_insecure", false) }
    var healthUrl: String { string("health_url", "") }
    var timeoutMs: Int64 { int("timeout_ms", 30_000) }
    var uploadTimeoutMs: Int64 { int("upload_timeout_ms", 600_000) }
    var maxAttempts: Int { Int(int("max_attempts", 8)) }
    var baseDelayMs: Int64 { int("base_delay_ms", 5_000) }
    var maxDelayMs: Int64 { int("max_delay_ms", 3_600_000) }
    var jitterPercent: Int { Int(int("jitter_percent", 50)) }
    var idempotencyHeader: String { string("idempotency_header", "Idempotency-Key") }
    var notify: Bool { bool("notify", false) }
    var notifyTitle: String { string("notify_title", "Sync complete") }
    var notifyBody: String { string("notify_body", ":count change(s) synchronized") }
    var maxOperations: Int { Int(int("max_operations", 10_000)) }
    var maxBodyBytes: Int { min(Int(int("max_body_bytes", 1_048_576)), 1_048_576) }
    var maxFileBytes: Int64 { int("max_file_bytes", 104_857_600) }
    var maxResponseBytes: Int { min(Int(int("max_response_bytes", 262_144)), 524_288) }
    var retentionMs: Int64 { int("retention_ms", 259_200_000) }
}
