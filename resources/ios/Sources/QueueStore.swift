import Foundation
import SQLite3

/// An operation taken from the queue, decrypted and ready to send.
struct OfflineSyncClaim {
    let id: String
    let account: String
    let method: String
    let origin: String
    let payload: [String: Any]
    let idempotencyKey: String
    let attempts: Int
    let maxAttempts: Int
    let networkFailures: Int
    let uploadUrl: String?
    let unmeteredOnly: Bool

    /// True when the request brings its own Authorization, so the account's token plays no part.
    var authorizesItself: Bool {
        (payload["headers"] as? [String: Any] ?? [:]).keys.contains { $0.lowercased() == "authorization" }
    }
}

/// The persistent queue. Every state change is one SQLite transaction, so a
/// crash at any point leaves each operation either before or after it.
///
/// Mirrored in QueueStore.kt: same schema, same transitions.
final class OfflineSyncStore {
    typealias Row = [String: Any]

    static let defaultAccount = "default"

    /// Failures of the network, not of the request. They never use up attempts.
    static let unreachable = "SERVER_UNREACHABLE"

    /// Android reads rows of up to 2 MB. A larger one could be stored there but
    /// never read again. The limits are the same here, so both accept the same.
    static let maxPayloadBytes = 1_500_000
    static let maxResponseBytes = 524_288

    /// Readable once the phone was unlocked after a restart, so that background
    /// syncs work while it is locked again.
    static var protection: [FileAttributeKey: Any] {
        #if os(iOS)
        return [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        return [:]
        #endif
    }

    /// Each entry takes the schema up one version, inside a transaction.
    static let migrations: [String] = [
        """
        CREATE TABLE operations (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            account TEXT NOT NULL,
            status TEXT NOT NULL,
            method TEXT NOT NULL,
            origin TEXT NOT NULL,
            payload BLOB NOT NULL,
            idempotency_key TEXT NOT NULL,
            unique_key TEXT,
            priority INTEGER NOT NULL DEFAULT 0,
            unmetered_only INTEGER NOT NULL DEFAULT 0,
            attempts INTEGER NOT NULL DEFAULT 0,
            max_attempts INTEGER NOT NULL,
            network_failures INTEGER NOT NULL DEFAULT 0,
            conflicts INTEGER NOT NULL DEFAULT 0,
            next_attempt_at INTEGER NOT NULL DEFAULT 0,
            error_code TEXT,
            error_message TEXT,
            response_status INTEGER,
            response BLOB,
            has_files INTEGER NOT NULL DEFAULT 0,
            detached INTEGER NOT NULL DEFAULT 0,
            upload_url BLOB,
            bytes_sent INTEGER NOT NULL DEFAULT 0,
            bytes_total INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            completed_at INTEGER
        );
        CREATE INDEX operations_queue ON operations (account, status, priority DESC, seq);
        CREATE UNIQUE INDEX operations_idempotency ON operations (account, idempotency_key);
        CREATE UNIQUE INDEX operations_unique ON operations (account, unique_key)
            WHERE unique_key IS NOT NULL AND status NOT IN ('completed', 'cancelled');
        CREATE TABLE dependencies (
            operation_id TEXT NOT NULL,
            depends_on TEXT NOT NULL,
            PRIMARY KEY (operation_id, depends_on)
        ) WITHOUT ROWID;
        CREATE INDEX dependencies_parent ON dependencies (depends_on);
        CREATE TABLE accounts (
            account TEXT PRIMARY KEY,
            authorization BLOB,
            origin TEXT,
            authentication_required INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        """,
    ]

    private struct SQLiteFailure: Error { let code: Int32 }

    let directory: URL
    let filesDirectory: URL
    private let file: URL
    private let cipher: OfflineSyncCipher
    private let clock: () -> Int64
    private let lock = NSRecursiveLock()
    private(set) var database: OpaquePointer?

    /// PHP sends settings once per process, so they must outlive a rebuild.
    private var lastConfig: String?

    init(directory: URL, cipher: OfflineSyncCipher, clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.directory = directory
        self.filesDirectory = directory.appendingPathComponent("files", isDirectory: true)
        self.file = directory.appendingPathComponent("queue.sqlite")
        self.cipher = cipher
        self.clock = clock
    }

    deinit { sqlite3_close_v2(database) }

    // MARK: - Opening

    private func open() throws -> OpaquePointer {
        if let database { return database }

        do {
            try FileManager.default.createDirectory(at: filesDirectory, withIntermediateDirectories: true, attributes: Self.protection)
            // A restored copy would be unreadable, since its key stays on this device.
            var target = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try target.setResourceValues(values)
        } catch {
            throw Self.isDiskFull(error)
                ? OfflineSyncError("STORAGE_FULL", "The device has no space left for the queue.")
                : OfflineSyncError("DATABASE_ERROR", "The queue directory could not be created.")
        }

        let db: OpaquePointer
        do {
            db = try openHealthy()
        } catch let error as SQLiteFailure where Self.isCorruption(error.code) {
            db = try rebuild()
        }
        database = db
        try deleteOrphanedFiles(db)
        return db
    }

    private func openHealthy() throws -> OpaquePointer {
        let db = try connect(file)
        do {
            // Completed work must survive power loss, or it would be sent again.
            // iOS needs fullfsync for a sync to reach the storage itself.
            try execute(db, "PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA fullfsync = ON;")
            guard try query(db, "PRAGMA quick_check(1)").first?["quick_check"] as? String == "ok" else { throw SQLiteFailure(code: SQLITE_CORRUPT) }
            try migrate(db)
            return db
        } catch {
            sqlite3_close_v2(db)
            throw error
        }
    }

    private func connect(_ url: URL) throws -> OpaquePointer {
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #endif
        var db: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &db, flags, nil)
        guard result == SQLITE_OK, let db else {
            sqlite3_close_v2(db)
            throw SQLiteFailure(code: result)
        }
        sqlite3_busy_timeout(db, 2500)
        return db
    }

    private func migrate(_ db: OpaquePointer) throws {
        let current = Int(try query(db, "PRAGMA user_version").first?["user_version"] as? Int64 ?? 0)
        if current > Self.migrations.count {
            throw OfflineSyncError("MIGRATION_FAILED", "The queue was written by a newer version of the app (schema \(current)).")
        }
        if current == Self.migrations.count { return }

        do {
            try transaction(db) {
                for version in current..<Self.migrations.count { try execute(db, Self.migrations[version]) }
                try execute(db, "PRAGMA user_version = \(Self.migrations.count)")
            }
        } catch let error as SQLiteFailure {
            if Self.isCorruption(error.code) || error.code & 0xFF == SQLITE_FULL { throw error }
            throw OfflineSyncError("MIGRATION_FAILED", "The queue could not be upgraded from schema \(current). Its data is unchanged.")
        }
    }

    /// Move the damaged file aside and copy every row that can still be read.
    private func rebuild() throws -> OpaquePointer {
        let damaged = directory.appendingPathComponent("queue.corrupt-\(clock()).sqlite")
        do {
            try FileManager.default.moveItem(at: file, to: damaged)
        } catch {
            throw OfflineSyncError("DATABASE_CORRUPT", "The queue is corrupted and could not be moved aside.")
        }
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.moveItem(atPath: file.path + suffix, toPath: damaged.path + suffix)
        }

        let fresh = try openHealthy()
        var recovered = 0
        if let old = try? connect(damaged) {
            defer { sqlite3_close_v2(old) }
            for table in ["meta", "accounts", "dependencies"] {
                var offset = 0
                while salvage(old, fresh, table, "LIMIT 1 OFFSET \(offset)") != nil { offset += 1 }
            }
            let last = (try? query(old, "SELECT seq FROM sqlite_sequence WHERE name = 'operations'"))?.first?["seq"] as? Int64 ?? 100_000
            // By key, one at a time, so that a damaged page only costs its own rows.
            if last > 0 {
                for seq in 1...last where salvage(old, fresh, "operations", "WHERE seq = \(seq)") == true { recovered += 1 }
            }
        }

        if let lastConfig { try setMeta(fresh, "config", lastConfig) }
        try setMeta(fresh, "recovered_at", "\(clock())")
        try setMeta(fresh, "recovered_operations", "\(recovered)")
        return fresh
    }

    /// Copy one row. True when copied, false when refused, nil when absent or unreadable.
    private func salvage(_ from: OpaquePointer, _ to: OpaquePointer, _ table: String, _ which: String) -> Bool? {
        guard let row = (try? query(from, "SELECT * FROM \(table) \(which)"))?.first else { return nil }
        let names = Array(row.keys)
        let marks = names.map { _ in "?" }.joined(separator: ",")
        try? execute(to, "INSERT OR IGNORE INTO \(table) (\(names.joined(separator: ","))) VALUES (\(marks))", names.map { row[$0] })
        return sqlite3_changes(to) > 0
    }

    private static func isCorruption(_ code: Int32) -> Bool { [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) }

    static func isDiskFull(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError { return true }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isDiskFull) ?? false
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        sqlite3_close_v2(database)
        database = nil
    }

    // MARK: - SQLite

    private func query(_ db: OpaquePointer, _ sql: String, _ arguments: [Any?] = []) throws -> [Row] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw SQLiteFailure(code: sqlite3_extended_errcode(db)) }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, argument) in arguments.enumerated() {
            let position = Int32(index + 1)
            switch argument {
            case let value as Data: _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, position, $0.baseAddress, Int32(value.count), transient) }
            case let value as String: sqlite3_bind_text(statement, position, value, -1, transient)
            case let value as Int64: sqlite3_bind_int64(statement, position, value)
            case let value as Int: sqlite3_bind_int64(statement, position, Int64(value))
            case let value as Bool: sqlite3_bind_int64(statement, position, value ? 1 : 0)
            default: sqlite3_bind_null(statement, position)
            }
        }

        var rows: [Row] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW:
                var row: Row = [:]
                for column in 0..<sqlite3_column_count(statement) {
                    let name = String(cString: sqlite3_column_name(statement, column))
                    switch sqlite3_column_type(statement, column) {
                    case SQLITE_INTEGER: row[name] = sqlite3_column_int64(statement, column)
                    case SQLITE_FLOAT: row[name] = sqlite3_column_double(statement, column)
                    case SQLITE_TEXT: row[name] = String(cString: sqlite3_column_text(statement, column))
                    case SQLITE_BLOB:
                        let count = Int(sqlite3_column_bytes(statement, column))
                        row[name] = sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: count) } ?? Data()
                    default: break
                    }
                }
                rows.append(row)
            default: throw SQLiteFailure(code: sqlite3_extended_errcode(db))
            }
        }
    }

    private func execute(_ db: OpaquePointer, _ sql: String, _ arguments: [Any?]) throws { _ = try query(db, sql, arguments) }

    /// One or more statements without arguments.
    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteFailure(code: sqlite3_extended_errcode(db)) }
    }

    private func transaction<T>(_ db: OpaquePointer, _ block: () throws -> T) throws -> T {
        try execute(db, "BEGIN IMMEDIATE")
        do {
            let result = try block()
            try execute(db, "COMMIT")
            return result
        } catch {
            try? execute(db, "ROLLBACK")
            throw error
        }
    }

    private func read<T>(_ block: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try block(open())
        } catch let error as SQLiteFailure {
            throw translate(error)
        }
    }

    private func write<T>(_ block: (OpaquePointer) throws -> T) throws -> T {
        try read { db in try transaction(db) { try block(db) } }
    }

    private func translate(_ error: SQLiteFailure) -> OfflineSyncError {
        switch error.code & 0xFF {
        case SQLITE_CORRUPT, SQLITE_NOTADB:
            close() // The next call reopens, notices and rebuilds.
            return OfflineSyncError("DATABASE_CORRUPT", "The queue is damaged. It will be rebuilt on the next call.")
        case SQLITE_FULL: return OfflineSyncError("STORAGE_FULL", "The device has no space left for the queue.")
        case SQLITE_BUSY, SQLITE_LOCKED: return OfflineSyncError("DATABASE_LOCKED", "The queue is locked by another connection.")
        default: return OfflineSyncError("DATABASE_ERROR", "The queue database failed (SQLite \(error.code)).")
        }
    }

    private func count(_ db: OpaquePointer, _ sql: String, _ arguments: [Any?]) throws -> Int {
        Int(try query(db, "SELECT COUNT(*) AS n FROM \(sql)", arguments).first?["n"] as? Int64 ?? 0)
    }

    // MARK: - Settings and accounts

    private func meta(_ db: OpaquePointer, _ key: String) throws -> String? {
        try query(db, "SELECT value FROM meta WHERE key = ?", [key]).first?["value"] as? String
    }

    private func setMeta(_ db: OpaquePointer, _ key: String, _ value: String) throws {
        try execute(db, "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", [key, value])
    }

    func meta(_ key: String) throws -> String? { try read { try meta($0, key) } }

    func setMeta(_ key: String, _ value: String) throws {
        try write { db in
            if key == "config" { lastConfig = value }
            try setMeta(db, key, value)
        }
    }

    private func activeAccount(_ db: OpaquePointer) throws -> String { try meta(db, "account") ?? Self.defaultAccount }

    func activeAccount() throws -> String { try read { try activeAccount($0) } }

    func setAccount(_ account: String, authorization: String?, origin: String?) throws {
        try write { db in
            try execute(db, "INSERT OR IGNORE INTO accounts (account) VALUES (?)", [account])
            if let authorization {
                try execute(
                    db, "UPDATE accounts SET authorization = ?, origin = ?, authentication_required = 0 WHERE account = ?",
                    [cipher.encrypt(authorization, "account:\(account)"), origin, account]
                )
            }
            try setMeta(db, "account", account)
        }
    }

    func clearAccount(_ account: String, deleteOperations: Bool) throws {
        let ids = try write { db -> [String] in
            try execute(db, "DELETE FROM accounts WHERE account = ?", [account])
            if try activeAccount(db) == account { try setMeta(db, "account", Self.defaultAccount) }
            return deleteOperations ? try deleteWhere(db, "account = ?", [account]) : []
        }
        ids.forEach(deleteFiles)
    }

    /// The Authorization value for this account, if `origin` is the one it belongs to.
    func authorization(_ account: String, origin: String) throws -> String? {
        try read { db in
            let sealed = try query(db, "SELECT authorization FROM accounts WHERE account = ? AND origin = ?", [account, origin]).first?["authorization"] as? Data
            return try sealed.map { try cipher.decrypt($0, "account:\(account)") }
        }
    }

    /// Whether the account has a token, for whichever server.
    func hasToken(_ account: String) throws -> Bool {
        try read { try count($0, "accounts WHERE account = ? AND authorization IS NOT NULL", [account]) > 0 }
    }

    /// The account's operations that are being sent, also by the system.
    func sending(_ account: String) throws -> [String] {
        try read { try query($0, "SELECT id FROM operations WHERE account = ? AND status = 'syncing'", [account]).compactMap { $0["id"] as? String } }
    }

    func authenticationRequired(_ account: String) throws -> Bool {
        try read { try count($0, "accounts WHERE account = ? AND authentication_required = 1", [account]) > 0 }
    }

    // MARK: - Queueing

    private static func json(_ object: Any) throws -> String {
        guard JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object) else {
            throw OfflineSyncError("INVALID_PARAMETERS", "The parameters have the wrong shape.")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func payload(_ row: Row) throws -> Row {
        let id = row["id"] as? String ?? ""
        let text = try cipher.decrypt(row["payload"] as? Data ?? Data(), "payload:\(id)")
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Row ?? [:]
    }

    func enqueue(_ operation: Row, config: OfflineSyncConfig) throws -> Row {
        let url = operation["url"] as? String ?? ""
        let method = operation["method"] as? String ?? ""
        guard let origin = OfflineSyncPolicy.origin(url), URL(string: url) != nil else {
            throw OfflineSyncError("INVALID_OPERATION", "The url is not valid.")
        }

        // Web pages can call the bridge directly, so nothing is taken on trust.
        guard ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(method) else { throw OfflineSyncError("INVALID_OPERATION", "Unsupported method.") }
        if origin.hasPrefix("http://") && !config.allowInsecure { throw OfflineSyncError("INVALID_OPERATION", "Plain http is not allowed.") }
        let body = operation["body"] as? String
        if (body?.utf8.count ?? 0) > config.maxBodyBytes {
            throw OfflineSyncError("INVALID_OPERATION", "The request body exceeds \(config.maxBodyBytes) bytes.")
        }

        let account = try activeAccount()
        let uniqueKey = (operation["unique_key"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let id = UUID().uuidString.lowercased()
        let idempotencyKey = (operation["idempotency_key"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id

        // Look before copying files. The insert below checks again.
        if let duplicate = try read({ try existing($0, account, idempotencyKey, uniqueKey) }) {
            return try find(duplicate).merging(["deduplicated": true]) { $1 }
        }

        let fields = operation["fields"] as? Row
        if fields?.keys.contains(where: Self.isUnsafe) == true { throw Self.unsafe }

        do {
            let files = try storeFiles(id, operation["files"] as? [Row] ?? [], limit: config.maxFileBytes)
            var payload: Row = ["url": url, "headers": operation["headers"] as? Row ?? [:], "files": files]
            payload["body"] = body
            payload["fields"] = fields
            let sealed = try sealPayload(id, payload)

            let duplicate = try write { db -> String? in
                // Its request was given up, so its key is free again.
                _ = try deleteWhere(db, "account = ? AND idempotency_key = ? AND status = 'cancelled'", [account, idempotencyKey])
                if let duplicate = try existing(db, account, idempotencyKey, uniqueKey) { return duplicate }

                let open = try count(db, "operations WHERE account = ? AND status NOT IN ('completed', 'cancelled')", [account])
                if open >= config.maxOperations { throw OfflineSyncError("QUEUE_FULL", "The queue already holds \(open) unfinished operations.") }

                let values: Row = [
                    "id": id, "account": account, "status": "pending", "method": method, "origin": origin, "payload": sealed,
                    "idempotency_key": idempotencyKey, "unique_key": uniqueKey as Any,
                    "priority": (operation["priority"] as? NSNumber)?.intValue ?? 0,
                    "unmetered_only": (operation["unmetered_only"] as? NSNumber)?.boolValue ?? config.unmeteredOnly ? 1 : 0,
                    "max_attempts": min(max((operation["max_attempts"] as? NSNumber)?.intValue ?? config.maxAttempts, 1), 100),
                    "has_files": files.isEmpty ? 0 : 1,
                    "bytes_total": files.reduce(Int64(0)) { $0 + ($1["size"] as? Int64 ?? 0) },
                    "created_at": clock(), "updated_at": clock(),
                ]
                let names = Array(values.keys)
                try execute(
                    db, "INSERT INTO operations (\(names.joined(separator: ","))) VALUES (\(names.map { _ in "?" }.joined(separator: ",")))",
                    names.map { values[$0] }
                )

                for parent in operation["depends_on"] as? [String] ?? [] {
                    switch try status(db, account, parent) {
                    case "completed"?: break
                    case nil, "cancelled"?: throw OfflineSyncError("DEPENDENCY_NOT_FOUND", "Dependency \(parent) does not exist or was cancelled.")
                    default: try execute(db, "INSERT OR IGNORE INTO dependencies VALUES (?, ?)", [id, parent])
                    }
                }
                return nil
            }

            if let duplicate {
                deleteFiles(id)
                return try find(duplicate).merging(["deduplicated": true]) { $1 }
            }
        } catch {
            deleteFiles(id)
            throw error
        }
        return try find(id)
    }

    private func sealPayload(_ id: String, _ payload: Row) throws -> Data {
        let sealed = try cipher.encrypt(Self.json(payload), "payload:\(id)")
        if sealed.count > Self.maxPayloadBytes {
            throw OfflineSyncError("INVALID_OPERATION", "The request is too large to store. Send large data as a file.")
        }
        return sealed
    }

    private static func isUnsafe(_ text: String) -> Bool { text.unicodeScalars.contains { ["\"", "\r", "\n", "\0"].contains($0) } }

    private static let unsafe = OfflineSyncError(
        "INVALID_OPERATION", "File fields, filenames and types must not be empty or contain quotes or line breaks."
    )

    private func existing(_ db: OpaquePointer, _ account: String, _ idempotencyKey: String, _ uniqueKey: String?) throws -> String? {
        try query(
            db,
            """
            SELECT id FROM operations WHERE account = ? AND ((idempotency_key = ? AND status <> 'cancelled')
                OR (unique_key = ? AND status NOT IN ('completed', 'cancelled'))) LIMIT 1
            """,
            [account, idempotencyKey, uniqueKey]
        ).first?["id"] as? String
    }

    private func status(_ db: OpaquePointer, _ account: String, _ id: String) throws -> String? {
        try query(db, "SELECT status FROM operations WHERE account = ? AND id = ?", [account, id]).first?["status"] as? String
    }

    // MARK: - Files

    private func storeFiles(_ id: String, _ files: [Row], limit: Int64) throws -> [Row] {
        try files.enumerated().map { index, original in
            var file = original
            let path = file["path"] as? String ?? ""
            let name = (path as NSString).lastPathComponent
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                throw OfflineSyncError("FILE_NOT_FOUND", "The file \(name) does not exist.")
            }
            guard FileManager.default.isReadableFile(atPath: path),
                  let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value else {
                throw OfflineSyncError("FILE_UNREADABLE", "The file \(name) cannot be read.")
            }
            if size > limit { throw OfflineSyncError("FILE_TOO_LARGE", "The file \(name) exceeds \(limit) bytes.") }

            // The PHP layer always sends these; web pages may not.
            let field = file["name"] as? String ?? ""
            let filename = (file["filename"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
            let mime = (file["mime"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "application/octet-stream"
            if field.isEmpty || Self.isUnsafe(field + filename) || mime.range(of: "\\A[\\w.+-]+/[\\w.+-]+\\z", options: .regularExpression) == nil {
                throw Self.unsafe
            }
            file["filename"] = filename
            file["mime"] = mime

            if (file["copy"] as? NSNumber)?.boolValue ?? true {
                // APFS clones, so this costs neither time nor space.
                let copy = filesDirectory.appendingPathComponent("\(id)-\(index)")
                do {
                    try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: copy)
                    try FileManager.default.setAttributes(Self.protection, ofItemAtPath: copy.path)
                } catch {
                    throw Self.isDiskFull(error)
                        ? OfflineSyncError("STORAGE_FULL", "There is no space to keep a copy of \(name).")
                        : OfflineSyncError("FILE_UNREADABLE", "The file \(name) could not be copied.")
                }
                // Relative, because an app update moves the container.
                file["path"] = copy.lastPathComponent
                file["stored"] = true
            }
            file["size"] = size
            return file
        }
    }

    func deleteFiles(_ id: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: filesDirectory.path)) ?? [] where name.hasPrefix("\(id)-") {
            try? FileManager.default.removeItem(at: filesDirectory.appendingPathComponent(name))
        }
    }

    /// Copies whose operation was never stored, left by a crash during enqueue().
    private func deleteOrphanedFiles(_ db: OpaquePointer) throws {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: filesDirectory.path)) ?? [] {
            if try count(db, "operations WHERE id = ?", [String(name.prefix(36))]) == 0 {
                try? FileManager.default.removeItem(at: filesDirectory.appendingPathComponent(name))
            }
        }
    }

    // MARK: - Processing

    /// Requeue what was being sent when the process died. Whether the server
    /// got it is unknown; the unchanged idempotency key makes resending safe.
    /// `alive` holds uploads the system still works on. When that is not known
    /// yet, detached uploads are left alone.
    @discardableResult
    func recoverInterrupted(alive: Set<String>? = []) throws -> Int {
        try write { db in
            let rows = try query(db, "SELECT id, detached FROM operations WHERE status = 'syncing'").filter { row in
                guard row["detached"] as? Int64 == 1 else { return true }
                return alive.map { !$0.contains(row["id"] as? String ?? "") } ?? false
            }
            for row in rows {
                try execute(
                    db,
                    """
                    UPDATE operations SET detached = 0, updated_at = ?, next_attempt_at = 0,
                        status = CASE WHEN attempts >= max_attempts THEN 'failed' ELSE 'pending' END,
                        error_code = 'INTERRUPTED', error_message = 'The app stopped while this was being sent.'
                        WHERE id = ?
                    """,
                    [clock(), row["id"]]
                )
            }
            return rows.count
        }
    }

    private let eligible = """
        account = ? AND status = 'pending' AND (unmetered_only = 0 OR ? = 0)
        AND NOT EXISTS (SELECT 1 FROM dependencies WHERE operation_id = operations.id)
        """

    /// Atomically take the next operation that may be sent now.
    func claim(_ account: String, metered: Bool) throws -> OfflineSyncClaim? {
        while true {
            let taken = try write { db -> Row? in
                guard let row = try query(
                    db, "SELECT * FROM operations WHERE \(eligible) AND next_attempt_at <= ? ORDER BY priority DESC, seq LIMIT 1",
                    [account, metered ? 1 : 0, clock()]
                ).first else { return nil }
                try execute(db, "UPDATE operations SET status = 'syncing', attempts = attempts + 1, updated_at = ? WHERE id = ?", [clock(), row["id"]])
                return row
            }
            guard let row = taken, let id = row["id"] as? String else { return nil }

            do {
                var payload = try payload(row)
                payload["files"] = (payload["files"] as? [Row] ?? []).map { file -> Row in
                    guard (file["stored"] as? NSNumber)?.boolValue == true, let name = file["path"] as? String else { return file }
                    return file.merging(["path": filesDirectory.appendingPathComponent(name).path]) { $1 }
                }
                return OfflineSyncClaim(
                    id: id, account: account, method: row["method"] as? String ?? "", origin: row["origin"] as? String ?? "",
                    payload: payload, idempotencyKey: row["idempotency_key"] as? String ?? "",
                    attempts: Int(row["attempts"] as? Int64 ?? 0) + 1, maxAttempts: Int(row["max_attempts"] as? Int64 ?? 1),
                    networkFailures: Int(row["network_failures"] as? Int64 ?? 0),
                    uploadUrl: try (row["upload_url"] as? Data).map { try cipher.decrypt($0, "upload:\(id)") },
                    unmeteredOnly: row["unmetered_only"] as? Int64 == 1
                )
            } catch let error as OfflineSyncError {
                // A Keychain that is unavailable says nothing about the request.
                if error.code != OfflineSyncCipher.unreadable {
                    try release(id, at: clock() + 30_000, code: error.code, message: error.message)
                    throw error
                }
                try fail(id, code: "PAYLOAD_UNREADABLE", message: "The stored request can no longer be decrypted.", status: nil, body: nil)
            }
        }
    }

    /// A claim for an upload the system finished, possibly for a process that is gone.
    func detachedClaim(_ id: String) throws -> OfflineSyncClaim? {
        try read { db in
            guard let row = try query(db, "SELECT * FROM operations WHERE id = ?", [id]).first else { return nil }
            return OfflineSyncClaim(
                id: id, account: row["account"] as? String ?? "", method: row["method"] as? String ?? "", origin: row["origin"] as? String ?? "",
                payload: (try? payload(row)) ?? [:], idempotencyKey: row["idempotency_key"] as? String ?? "",
                attempts: Int(row["attempts"] as? Int64 ?? 0), maxAttempts: Int(row["max_attempts"] as? Int64 ?? 1),
                networkFailures: Int(row["network_failures"] as? Int64 ?? 0), uploadUrl: nil,
                unmeteredOnly: row["unmetered_only"] as? Int64 == 1
            )
        }
    }

    /// When the next waiting operation becomes due, or nil if none waits.
    func nextAttemptAt(_ account: String, metered: Bool = false) throws -> Int64? {
        try read { try query($0, "SELECT MIN(next_attempt_at) AS due FROM operations WHERE \(eligible)", [account, metered ? 1 : 0]).first?["due"] as? Int64 }
    }

    // MARK: - Outcomes

    // Each applies only while the operation is still being sent, except success:
    // that is a fact about the server and is always recorded.

    private func settle(_ id: String, _ guardSql: String, _ set: String, _ arguments: [Any?]) throws -> Bool {
        try write { try update($0, id, guardSql, set, arguments) }
    }

    private func update(_ db: OpaquePointer, _ id: String, _ guardSql: String, _ set: String, _ arguments: [Any?]) throws -> Bool {
        try execute(db, "UPDATE operations SET updated_at = ?, \(set) WHERE id = ? AND \(guardSql)", [clock()] + arguments + [id])
        return sqlite3_changes(db) > 0
    }

    /// Limited again here: bytes that are not text grow when they are decoded.
    private func sealResponse(_ id: String, _ body: String?) throws -> Data? {
        try body.map { body in
            var end = body.utf8.index(body.startIndex, offsetBy: Self.maxResponseBytes, limitedBy: body.endIndex) ?? body.endIndex
            while end.samePosition(in: body.unicodeScalars) == nil { end = body.utf8.index(before: end) }
            return try cipher.encrypt(String(body[..<end]), "response:\(id)")
        }
    }

    @discardableResult
    func complete(_ id: String, status: Int?, body: String?, note: String? = nil) throws -> Bool {
        let response = try sealResponse(id, body)
        // One transaction: a dependent that is not released with it would wait forever.
        let changed = try write { db -> Bool in
            let changed = try update(
                db, id, "status IN ('syncing', 'pending', 'failed', 'conflict')",
                """
                status = 'completed', detached = 0, completed_at = ?, error_code = ?, error_message = NULL, bytes_sent = bytes_total,
                    response_status = COALESCE(?, response_status), response = COALESCE(?, response), upload_url = NULL
                """,
                [clock(), note, status, response]
            )
            if changed { try execute(db, "DELETE FROM dependencies WHERE depends_on = ?", [id]) }
            return changed
        }
        if changed { deleteFiles(id) }
        return changed
    }

    @discardableResult
    func fail(_ id: String, code: String, message: String, status: Int?, body: String?) throws -> Bool {
        try settle(
            id, "status = 'syncing'",
            "status = 'failed', detached = 0, error_code = ?, error_message = ?, response_status = ?, response = ?",
            [code, message, status, sealResponse(id, body)]
        )
    }

    @discardableResult
    func conflict(_ id: String, status: Int, body: String?) throws -> Bool {
        try settle(
            id, "status = 'syncing'",
            """
            status = 'conflict', detached = 0, conflicts = conflicts + 1, error_code = 'CONFLICT',
                error_message = 'The server reported a conflict.', response_status = ?, response = ?
            """,
            [status, sealResponse(id, body)]
        )
    }

    @discardableResult
    func retryLater(_ id: String, at: Int64, code: String, message: String, status: Int?) throws -> Bool {
        try settle(
            id, "status = 'syncing'",
            "status = 'pending', detached = 0, next_attempt_at = ?, error_code = ?, error_message = ?, response_status = ?",
            [at, code, message, status]
        )
    }

    /// Back to the queue without counting the attempt: the request was not at fault.
    @discardableResult
    func release(_ id: String, at: Int64, code: String, message: String) throws -> Bool {
        try settle(
            id, "status = 'syncing'",
            """
            status = 'pending', detached = 0, attempts = MAX(attempts - 1, 0), next_attempt_at = ?, error_code = ?, error_message = ?,
                network_failures = network_failures + \(code == Self.unreachable ? 1 : 0)
            """,
            [at, code, message]
        )
    }

    /// The system's background session has it now.
    func detach(_ id: String) throws { _ = try settle(id, "status = 'syncing'", "detached = 1", []) }

    func requireAuthentication(_ account: String) throws {
        try write { db in
            try execute(db, "INSERT OR IGNORE INTO accounts (account) VALUES (?)", [account])
            try execute(db, "UPDATE accounts SET authentication_required = 1 WHERE account = ?", [account])
        }
    }

    /// Hold back everything for a server that is down or asked to slow down, or for every server.
    func deferOrigin(_ account: String, _ origin: String?, until: Int64, code: String) throws {
        try write {
            try execute(
                $0,
                """
                UPDATE operations SET next_attempt_at = ?, error_code = ?
                    WHERE account = ? AND origin = COALESCE(?, origin) AND status = 'pending' AND next_attempt_at < ?
                """,
                [until, code, account, origin, until]
            )
        }
    }

    /// A new connection makes waiting out network failures pointless.
    func forgetNetworkBackoff() throws {
        try write {
            try execute($0, "UPDATE operations SET next_attempt_at = 0, network_failures = 0 WHERE status = 'pending' AND error_code = ?", [Self.unreachable])
        }
    }

    func saveUpload(_ id: String, url: String) throws {
        _ = try settle(id, "status = 'syncing'", "upload_url = ?", [cipher.encrypt(url, "upload:\(id)")])
    }

    func saveProgress(_ id: String, sent: Int64, total: Int64) throws {
        _ = try settle(id, "status = 'syncing'", "bytes_sent = ?, bytes_total = ?", [sent, total])
    }

    // MARK: - Management

    func cancel(_ id: String) throws -> Row {
        let account = try activeAccount()
        let cancelled = try write { db -> [String] in
            switch try status(db, account, id) {
            case nil: throw OfflineSyncError("NOT_FOUND", "Operation \(id) does not exist.")
            case "pending"?, "failed"?, "conflict"?: break
            case "syncing"?: throw OfflineSyncError("INVALID_STATE", "The operation is being sent and can no longer be cancelled.")
            default: throw OfflineSyncError("INVALID_STATE", "The operation is already finished.")
            }
            let ids = try query(
                db,
                """
                WITH RECURSIVE tree(id) AS (VALUES (?) UNION
                    SELECT operation_id FROM dependencies JOIN tree ON depends_on = tree.id) SELECT id FROM tree
                """,
                [id]
            ).compactMap { $0["id"] as? String }
            for each in ids {
                try execute(
                    db, "UPDATE operations SET status = 'cancelled', updated_at = ?, completed_at = ?, error_code = ? WHERE id = ?",
                    [clock(), clock(), each == id ? nil : "DEPENDENCY_CANCELLED", each]
                )
                try execute(db, "DELETE FROM dependencies WHERE operation_id = ?", [each])
            }
            return ids
        }
        cancelled.forEach(deleteFiles)
        return try find(id)
    }

    func retry(_ id: String?) throws -> Int {
        let account = try activeAccount()
        return try write { db in
            if let id {
                switch try status(db, account, id) {
                case "failed"?: break
                case nil: throw OfflineSyncError("NOT_FOUND", "Operation \(id) does not exist.")
                default: throw OfflineSyncError("INVALID_STATE", "Only failed operations can be retried.")
                }
            }
            try execute(
                db,
                """
                UPDATE operations SET status = 'pending', attempts = 0, network_failures = 0, next_attempt_at = 0, updated_at = ?
                    WHERE account = ? AND status = 'failed'\(id == nil ? "" : " AND id = ?")
                """,
                [clock(), account] + (id.map { [$0] } ?? [])
            )
            return Int(sqlite3_changes(db))
        }
    }

    func resolve(_ id: String, action: String, body: String?, headers: Row?) throws -> Row {
        let account = try activeAccount()
        guard let status = try read({ try status($0, account, id) }) else { throw OfflineSyncError("NOT_FOUND", "Operation \(id) does not exist.") }
        guard status == "conflict" else { throw OfflineSyncError("INVALID_STATE", "The operation is not in conflict.") }

        switch action {
        case "discard":
            try complete(id, status: nil, body: nil, note: "RESOLVED_SERVER_WINS")
        case "resend":
            try write { db in
                var payload = try payload(try query(db, "SELECT id, payload FROM operations WHERE id = ?", [id]).first ?? [:])
                if let body {
                    if !(payload["files"] as? [Row] ?? []).isEmpty {
                        throw OfflineSyncError("INVALID_OPERATION", "The data of a file upload cannot be replaced.")
                    }
                    payload["body"] = body
                }
                let kept = (payload["headers"] as? Row ?? [:]).filter {
                    !["if-match", "if-none-match", "if-unmodified-since"].contains($0.key.lowercased())
                }
                payload["headers"] = kept.merging(headers ?? [:]) { $1 }

                // A new key: this is a new decision, and a server may replay its
                // stored 409 for the old one.
                try execute(
                    db,
                    """
                    UPDATE operations SET status = 'pending', payload = ?, idempotency_key = ?, attempts = 0,
                        next_attempt_at = 0, upload_url = NULL, updated_at = ? WHERE id = ?
                    """,
                    [sealPayload(id, payload), UUID().uuidString.lowercased(), clock(), id]
                )
            }
        default: throw OfflineSyncError("INVALID_PARAMETERS", "Unknown resolution.")
        }
        return try find(id)
    }

    /// Finished operations of the active account.
    func purge() throws -> Int { try purge("completed_at < ? AND account = ?", [Int64.max, activeAccount()]) }

    /// Finished operations of any account that ended before `olderThan`.
    @discardableResult
    func expire(olderThan: Int64) throws -> Int { try purge("completed_at < ?", [olderThan]) }

    private func purge(_ condition: String, _ arguments: [Any?]) throws -> Int {
        let ids = try write { try deleteWhere($0, "status IN ('completed', 'cancelled') AND \(condition)", arguments) }
        ids.forEach(deleteFiles)
        return ids.count
    }

    private func deleteWhere(_ db: OpaquePointer, _ condition: String, _ arguments: [Any?]) throws -> [String] {
        let ids = try query(db, "SELECT id FROM operations WHERE \(condition)", arguments).compactMap { $0["id"] as? String }
        for id in ids {
            try execute(db, "DELETE FROM dependencies WHERE operation_id = ? OR depends_on = ?", [id, id])
            try execute(db, "DELETE FROM operations WHERE id = ?", [id])
        }
        return ids
    }

    // MARK: - Reading

    func find(_ id: String) throws -> Row {
        try read { db in
            guard let row = try query(db, "SELECT * FROM operations WHERE account = ? AND id = ?", [activeAccount(db), id]).first else {
                throw OfflineSyncError("NOT_FOUND", "Operation \(id) does not exist.")
            }
            return try describe(db, row)
        }
    }

    func list(_ statuses: [String], limit: Int, after: Int64) throws -> [Row] {
        try read { db in
            let marks = statuses.map { _ in "?" }.joined(separator: ",")
            return try query(
                db, "SELECT * FROM operations WHERE account = ? AND seq > ? AND status IN (\(marks)) ORDER BY seq LIMIT ?",
                [activeAccount(db), after] + statuses + [min(max(limit, 1), 500)]
            ).map { try describe(db, $0) }
        }
    }

    func counts(_ account: String) throws -> [String: Int] {
        try read { db in
            try query(db, "SELECT status, COUNT(*) AS n FROM operations WHERE account = ? GROUP BY status", [account])
                .reduce(into: [:]) { $0[$1["status"] as? String ?? ""] = Int($1["n"] as? Int64 ?? 0) }
        }
    }

    private func describe(_ db: OpaquePointer, _ row: Row) throws -> Row {
        let id = row["id"] as? String ?? ""
        let payload = (try? payload(row)) ?? [:]

        var result: Row = [
            "id": id,
            "sequence": row["seq"] as Any,
            "url": payload["url"] ?? "",
            "headers": payload["headers"] ?? [:],
            "files": (payload["files"] as? [Row] ?? []).map { file in file.filter { ["name", "filename", "mime", "size"].contains($0.key) } },
            "depends_on": try query(db, "SELECT depends_on FROM dependencies WHERE operation_id = ?", [id]).compactMap { $0["depends_on"] },
        ]
        result["body"] = payload["body"]
        result["response_body"] = (row["response"] as? Data).flatMap { try? cipher.decrypt($0, "response:\(id)") }
        for key in [
            "status", "method", "idempotency_key", "unique_key", "priority", "attempts", "max_attempts", "conflicts", "bytes_sent",
            "bytes_total", "created_at", "completed_at", "next_attempt_at", "response_status", "error_code", "error_message",
        ] { result[key] = row[key] }
        return result
    }
}
