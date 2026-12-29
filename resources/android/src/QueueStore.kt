package com.laratribe.offlinesync

import android.content.ContentValues
import android.database.Cursor
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.database.sqlite.SQLiteDatabaseLockedException
import android.database.sqlite.SQLiteDiskIOException
import android.database.sqlite.SQLiteException
import android.database.sqlite.SQLiteFullException
import android.database.sqlite.SQLiteTableLockedException
import android.os.Build
import android.system.ErrnoException
import android.system.OsConstants
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.util.UUID

/** An operation taken from the queue, decrypted and ready to send. */
class ClaimedOperation(
    val id: String,
    val account: String,
    val method: String,
    val origin: String,
    val payload: JSONObject,
    val idempotencyKey: String,
    val attempts: Int,
    val maxAttempts: Int,
    val networkFailures: Int,
    val uploadUrl: String?,
    val unmeteredOnly: Boolean,
) {
    /** True when the request brings its own Authorization, so the account's token plays no part. */
    val authorizesItself: Boolean
        get() = payload.optJSONObject("headers")?.keys()?.asSequence()?.any { it.equals("Authorization", ignoreCase = true) } == true
}

/**
 * The persistent queue. Every state change is one SQLite transaction, so a
 * crash at any point leaves each operation either before or after it.
 *
 * Mirrored in QueueStore.swift: same schema, same transitions.
 */
class QueueStore(
    private val directory: File,
    private val cipher: PayloadCipher,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    companion object {
        const val DEFAULT_ACCOUNT = "default"

        /** Failures of the network, not of the request. They never use up attempts. */
        const val UNREACHABLE = "SERVER_UNREACHABLE"

        /**
         * Android reads rows of up to 2 MB. A larger one could be stored but
         * never read again, and would block the whole queue.
         */
        const val MAX_PAYLOAD_BYTES = 1_500_000
        const val MAX_RESPONSE_BYTES = 524_288

        private val UNSAFE = Regex("[\"\r\n\u0000]")
        private val MIME = Regex("[\\w.+-]+/[\\w.+-]+")

        /** Each entry takes the schema up one version, inside a transaction. */
        val MIGRATIONS = listOf(
            listOf(
                """CREATE TABLE operations (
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
                )""",
                "CREATE INDEX operations_queue ON operations (account, status, priority DESC, seq)",
                "CREATE UNIQUE INDEX operations_idempotency ON operations (account, idempotency_key)",
                """CREATE UNIQUE INDEX operations_unique ON operations (account, unique_key)
                    WHERE unique_key IS NOT NULL AND status NOT IN ('completed', 'cancelled')""",
                """CREATE TABLE dependencies (
                    operation_id TEXT NOT NULL,
                    depends_on TEXT NOT NULL,
                    PRIMARY KEY (operation_id, depends_on)
                ) WITHOUT ROWID""",
                "CREATE INDEX dependencies_parent ON dependencies (depends_on)",
                """CREATE TABLE accounts (
                    account TEXT PRIMARY KEY,
                    authorization BLOB,
                    origin TEXT,
                    authentication_required INTEGER NOT NULL DEFAULT 0
                )""",
                "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
            ),
        )
    }

    private val file = File(directory, "queue.sqlite")
    val filesDirectory = File(directory, "files")
    private var database: SQLiteDatabase? = null

    /** PHP sends settings once per process, so they must outlive a rebuild. */
    private var lastConfig: String? = null

    // Opening

    /** The default handler deletes a corrupted database. This one keeps it. */
    private val keepCorruptFile = DatabaseErrorHandler { }

    private fun open(): SQLiteDatabase {
        database?.let { return it }

        if (!filesDirectory.isDirectory && !filesDirectory.mkdirs()) {
            throw OfflineSyncError("STORAGE_FULL", "The queue directory could not be created.")
        }

        val db = try {
            openHealthy()
        } catch (e: SQLiteException) {
            if (!isCorruption(e)) throw e
            rebuild()
        }

        database = db
        deleteOrphanedFiles(db)
        return db
    }

    private fun openHealthy(): SQLiteDatabase {
        // FULL because completed work must survive power loss, or be sent again.
        // OpenParams reach every pooled connection; a PRAGMA would reach just one.
        // Android 8 has no such setting, and already uses FULL.
        val db = if (Build.VERSION.SDK_INT >= 28) {
            SQLiteDatabase.openDatabase(
                file,
                SQLiteDatabase.OpenParams.Builder()
                    .addOpenFlags(SQLiteDatabase.CREATE_IF_NECESSARY)
                    .setErrorHandler(keepCorruptFile)
                    .setJournalMode("WAL")
                    .setSynchronousMode("FULL")
                    .build(),
            )
        } else {
            val flags = SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.ENABLE_WRITE_AHEAD_LOGGING
            SQLiteDatabase.openDatabase(file.path, null, flags, keepCorruptFile)
        }
        try {
            db.rawQuery("PRAGMA quick_check(1)", null).use {
                if (!it.moveToFirst() || it.getString(0) != "ok") {
                    throw SQLiteDatabaseCorruptException("quick_check failed")
                }
            }
            migrate(db)
            return db
        } catch (e: Exception) {
            db.close()
            throw e
        }
    }

    private fun migrate(db: SQLiteDatabase) {
        val current = db.version
        if (current > MIGRATIONS.size) {
            throw OfflineSyncError("MIGRATION_FAILED", "The queue was written by a newer version of the app (schema $current).")
        }
        if (current == MIGRATIONS.size) return

        try {
            transaction(db) {
                for (version in current until MIGRATIONS.size) MIGRATIONS[version].forEach(db::execSQL)
                db.version = MIGRATIONS.size
            }
        } catch (e: SQLiteException) {
            if (isCorruption(e) || isFull(e)) throw e
            throw OfflineSyncError("MIGRATION_FAILED", "The queue could not be upgraded from schema $current. Its data is unchanged.")
        }
    }

    /** Move the damaged file aside and copy every row that can still be read. */
    private fun rebuild(): SQLiteDatabase {
        val damaged = File(directory, "queue.corrupt-${clock()}.sqlite")
        if (!file.renameTo(damaged)) throw OfflineSyncError("DATABASE_CORRUPT", "The queue is corrupted and could not be moved aside.")
        for (suffix in listOf("-wal", "-shm")) {
            File(file.path + suffix).takeIf { it.exists() }?.renameTo(File(damaged.path + suffix))
        }

        val fresh = openHealthy()
        var recovered = 0
        try {
            SQLiteDatabase.openDatabase(damaged.path, null, SQLiteDatabase.OPEN_READWRITE, keepCorruptFile).use { old ->
                for (table in listOf("meta", "accounts", "dependencies")) {
                    var offset = 0
                    while (salvage(old, fresh, table, "LIMIT 1 OFFSET ${offset++}") != null) Unit
                }
                val last = try {
                    count(old, "SELECT seq FROM sqlite_sequence WHERE name = 'operations'", emptyArray())
                } catch (e: RuntimeException) {
                    100_000
                }
                // By key, one at a time, so that a damaged page only costs its own rows.
                for (seq in 1..last) if (salvage(old, fresh, "operations", "WHERE seq = $seq") == true) recovered++
            }
        } catch (e: SQLiteException) {
            // Not even the header is readable.
        }

        lastConfig?.let { setMeta(fresh, "config", it) }
        setMeta(fresh, "recovered_at", clock().toString())
        setMeta(fresh, "recovered_operations", recovered.toString())
        return fresh
    }

    /** Copy one row. True when copied, false when refused, null when absent or unreadable. */
    private fun salvage(from: SQLiteDatabase, to: SQLiteDatabase, table: String, which: String): Boolean? = try {
        from.rawQuery("SELECT * FROM $table $which", null).use {
            if (!it.moveToFirst()) null
            else to.insertWithOnConflict(table, null, it.row(), SQLiteDatabase.CONFLICT_IGNORE) != -1L
        }
    } catch (e: RuntimeException) {
        null
    }

    private fun isCorruption(e: Throwable) =
        e is SQLiteDatabaseCorruptException || e.message?.contains("not a database") == true || e.message?.contains("malformed") == true

    private fun isFull(e: SQLiteException) =
        e is SQLiteFullException || e.message.orEmpty().let { "is full" in it || "SQLITE_FULL" in it }

    @Synchronized
    fun close() {
        database?.close()
        database = null
    }

    @Synchronized
    private fun <T> read(block: (SQLiteDatabase) -> T): T = translate { block(open()) }

    @Synchronized
    private fun <T> write(block: (SQLiteDatabase) -> T): T = translate {
        val db = open()
        transaction(db) { block(db) }
    }

    private fun <T> transaction(db: SQLiteDatabase, block: () -> T): T {
        db.beginTransactionNonExclusive()
        val result = try {
            block()
        } catch (e: Throwable) {
            // SQLite rolls back by itself when the disk is full. Ending the
            // transaction then fails too, which must not hide the real cause.
            try { db.endTransaction() } catch (ignored: SQLiteException) { }
            throw e
        }
        db.setTransactionSuccessful()
        db.endTransaction()
        return result
    }

    private fun <T> translate(block: () -> T): T = try {
        block()
    } catch (e: SQLiteException) {
        when {
            isCorruption(e) -> {
                close() // The next call reopens, notices and rebuilds.
                throw OfflineSyncError("DATABASE_CORRUPT", "The queue is damaged. It will be rebuilt on the next call.")
            }
            isFull(e) -> throw OfflineSyncError("STORAGE_FULL", "The device has no space left for the queue.")
            e is SQLiteDatabaseLockedException || e is SQLiteTableLockedException ->
                throw OfflineSyncError("DATABASE_LOCKED", "The queue is locked by another connection.")
            e is SQLiteDiskIOException -> throw OfflineSyncError("DATABASE_ERROR", "The queue could not be read from or written to storage.")
            else -> throw OfflineSyncError("DATABASE_ERROR", "The queue database failed (${e.javaClass.simpleName}).")
        }
    }

    // Settings and accounts

    private fun meta(db: SQLiteDatabase, key: String): String? =
        db.rawQuery("SELECT value FROM meta WHERE key = ?", arrayOf(key)).use { if (it.moveToFirst()) it.getString(0) else null }

    private fun setMeta(db: SQLiteDatabase, key: String, value: String) =
        db.execSQL("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arrayOf(key, value))

    fun meta(key: String): String? = read { meta(it, key) }

    fun setMeta(key: String, value: String) {
        if (key == "config") lastConfig = value
        write { setMeta(it, key, value) }
    }

    private fun activeAccount(db: SQLiteDatabase) = meta(db, "account") ?: DEFAULT_ACCOUNT

    fun activeAccount(): String = read { activeAccount(it) }

    fun setAccount(account: String, authorization: String?, origin: String?) = write { db ->
        db.execSQL("INSERT OR IGNORE INTO accounts (account) VALUES (?)", arrayOf(account))
        if (authorization != null) {
            db.execSQL(
                "UPDATE accounts SET authorization = ?, origin = ?, authentication_required = 0 WHERE account = ?",
                arrayOf(cipher.encrypt(authorization.toByteArray(), "account:$account"), origin, account),
            )
        }
        setMeta(db, "account", account)
    }

    fun clearAccount(account: String, deleteOperations: Boolean) {
        val ids = write { db ->
            db.execSQL("DELETE FROM accounts WHERE account = ?", arrayOf(account))
            if (activeAccount(db) == account) setMeta(db, "account", DEFAULT_ACCOUNT)
            if (deleteOperations) deleteWhere(db, "account = ?", arrayOf(account)) else emptyList()
        }
        ids.forEach(::deleteFiles)
    }

    /** The Authorization value for this account, if [origin] is the one it belongs to. */
    fun authorization(account: String, origin: String): String? = read { db ->
        db.rawQuery("SELECT authorization FROM accounts WHERE account = ? AND origin = ?", arrayOf(account, origin)).use {
            if (it.moveToFirst() && !it.isNull(0)) String(cipher.decrypt(it.getBlob(0), "account:$account")) else null
        }
    }

    /** Whether the account has a token, for whichever server. */
    fun hasToken(account: String): Boolean = read { db ->
        count(db, "SELECT COUNT(*) FROM accounts WHERE account = ? AND authorization IS NOT NULL", arrayOf(account)) > 0
    }

    /** The account's operations that are being sent. */
    fun sending(account: String): List<String> = read { db ->
        db.rawQuery("SELECT id FROM operations WHERE account = ? AND status = 'syncing'", arrayOf(account)).use { it.strings() }
    }

    fun authenticationRequired(account: String): Boolean = read { db ->
        count(db, "SELECT COUNT(*) FROM accounts WHERE account = ? AND authentication_required = 1", arrayOf(account)) > 0
    }

    // Queueing

    fun enqueue(operation: JSONObject, config: SyncConfig): JSONObject {
        val url = operation.optString("url")
        val method = operation.optString("method")
        val origin = SyncPolicy.origin(url) ?: throw OfflineSyncError("INVALID_OPERATION", "The url is not valid.")

        // Web pages can call the bridge directly, so nothing is taken on trust.
        if (method !in setOf("GET", "POST", "PUT", "PATCH", "DELETE")) throw OfflineSyncError("INVALID_OPERATION", "Unsupported method.")
        if (origin.startsWith("http://") && !config.allowInsecure) throw OfflineSyncError("INVALID_OPERATION", "Plain http is not allowed.")
        val body = operation.optString("body", "")
        if (body.toByteArray().size > config.maxBodyBytes) {
            throw OfflineSyncError("INVALID_OPERATION", "The request body exceeds ${config.maxBodyBytes} bytes.")
        }

        val account = activeAccount()
        val uniqueKey = operation.optString("unique_key", "").ifEmpty { null }
        val id = UUID.randomUUID().toString()
        val idempotencyKey = operation.optString("idempotency_key", "").ifEmpty { id }

        // Look before copying files. The insert below checks again.
        read { existing(it, account, idempotencyKey, uniqueKey) }?.let { return find(it).put("deduplicated", true) }

        operation.optJSONObject("fields")?.keys()?.forEach { if (UNSAFE.containsMatchIn(it)) throw unsafe() }

        val files = operation.optJSONArray("files") ?: JSONArray()
        val stored: JSONArray
        try {
            stored = storeFiles(id, files, config.maxFileBytes)
        } catch (e: Exception) {
            deleteFiles(id)
            throw e
        }

        val payload = JSONObject()
            .put("url", url)
            .put("headers", operation.optJSONObject("headers") ?: JSONObject())
            .put("files", stored)
        if (operation.has("body")) payload.put("body", body)
        operation.optJSONObject("fields")?.let { payload.put("fields", it) }

        try {
            val sealed = sealPayload(id, payload)
            val duplicate = write { db ->
                // Its request was given up, so its key is free again.
                deleteWhere(db, "account = ? AND idempotency_key = ? AND status = 'cancelled'", arrayOf(account, idempotencyKey))
                existing(db, account, idempotencyKey, uniqueKey)?.let { return@write it }

                val open = count(db, "SELECT COUNT(*) FROM operations WHERE account = ? AND status NOT IN ('completed', 'cancelled')", arrayOf(account))
                if (open >= config.maxOperations) throw OfflineSyncError("QUEUE_FULL", "The queue already holds $open unfinished operations.")

                val now = clock()
                db.insertOrThrow("operations", null, ContentValues().apply {
                    put("id", id)
                    put("account", account)
                    put("status", "pending")
                    put("method", method)
                    put("origin", origin)
                    put("payload", sealed)
                    put("idempotency_key", idempotencyKey)
                    put("unique_key", uniqueKey)
                    put("priority", operation.optInt("priority", 0))
                    put("unmetered_only", if (operation.optBoolean("unmetered_only", config.unmeteredOnly)) 1 else 0)
                    put("max_attempts", operation.optInt("max_attempts", config.maxAttempts).coerceIn(1, 100))
                    put("has_files", if (stored.length() > 0) 1 else 0)
                    put("bytes_total", (0 until stored.length()).sumOf { stored.getJSONObject(it).getLong("size") })
                    put("created_at", now)
                    put("updated_at", now)
                })

                val dependencies = operation.optJSONArray("depends_on") ?: JSONArray()
                for (i in 0 until dependencies.length()) {
                    val parent = dependencies.getString(i)
                    when (statusOf(db, account, parent)) {
                        "completed" -> Unit
                        null, "cancelled" -> throw OfflineSyncError("DEPENDENCY_NOT_FOUND", "Dependency $parent does not exist or was cancelled.")
                        else -> db.execSQL("INSERT OR IGNORE INTO dependencies VALUES (?, ?)", arrayOf(id, parent))
                    }
                }
                null
            }

            if (duplicate != null) {
                deleteFiles(id)
                return find(duplicate).put("deduplicated", true)
            }
        } catch (e: Exception) {
            deleteFiles(id)
            throw e
        }

        return find(id)
    }

    private fun sealPayload(id: String, payload: JSONObject): ByteArray {
        val sealed = cipher.encrypt(payload.toString().toByteArray(), "payload:$id")
        if (sealed.size > MAX_PAYLOAD_BYTES) {
            throw OfflineSyncError("INVALID_OPERATION", "The request is too large to store. Send large data as a file.")
        }
        return sealed
    }

    private fun unsafe() = OfflineSyncError("INVALID_OPERATION", "File fields, filenames and types must not be empty or contain quotes or line breaks.")

    private fun existing(db: SQLiteDatabase, account: String, idempotencyKey: String, uniqueKey: String?): String? =
        db.rawQuery(
            """SELECT id FROM operations WHERE account = ? AND ((idempotency_key = ? AND status <> 'cancelled')
                OR (unique_key = ? AND status NOT IN ('completed', 'cancelled'))) LIMIT 1""",
            arrayOf(account, idempotencyKey, uniqueKey ?: ""),
        ).use { if (it.moveToFirst()) it.getString(0) else null }

    private fun statusOf(db: SQLiteDatabase, account: String, id: String): String? =
        db.rawQuery("SELECT status FROM operations WHERE account = ? AND id = ?", arrayOf(account, id))
            .use { if (it.moveToFirst()) it.getString(0) else null }

    // Files

    private fun storeFiles(id: String, files: JSONArray, limit: Long): JSONArray {
        val stored = JSONArray()
        for (i in 0 until files.length()) {
            val file = JSONObject(files.getJSONObject(i).toString())
            val source = File(file.getString("path"))
            if (!source.isFile) throw OfflineSyncError("FILE_NOT_FOUND", "The file ${source.name} does not exist.")
            if (!source.canRead()) throw OfflineSyncError("FILE_UNREADABLE", "The file ${source.name} cannot be read.")
            val size = source.length()
            if (size > limit) throw OfflineSyncError("FILE_TOO_LARGE", "The file ${source.name} exceeds $limit bytes.")

            // The PHP layer always sends these; web pages may not.
            val filename = file.optString("filename").ifEmpty { source.name }
            val mime = file.optString("mime").ifEmpty { "application/octet-stream" }
            val name = file.optString("name")
            if (name.isEmpty() || UNSAFE.containsMatchIn(name + filename) || !MIME.matches(mime)) throw unsafe()
            file.put("filename", filename).put("mime", mime)

            if (file.optBoolean("copy", true)) {
                if (filesDirectory.usableSpace < size + 1_048_576) {
                    throw OfflineSyncError("STORAGE_FULL", "There is no space to keep a copy of ${source.name}.")
                }
                val copy = File(filesDirectory, "$id-$i")
                try {
                    source.inputStream().use { input ->
                        copy.outputStream().use { output ->
                            input.copyTo(output)
                            output.fd.sync()
                        }
                    }
                } catch (e: IOException) {
                    if ((e.cause as? ErrnoException)?.errno == OsConstants.ENOSPC) {
                        throw OfflineSyncError("STORAGE_FULL", "There is no space to keep a copy of ${source.name}.")
                    }
                    throw OfflineSyncError("FILE_UNREADABLE", "The file ${source.name} could not be copied.")
                }
                file.put("path", copy.path)
            }
            stored.put(file.put("size", size))
        }
        return stored
    }

    private fun deleteFiles(id: String) {
        filesDirectory.listFiles { file -> file.name.startsWith("$id-") }?.forEach { it.delete() }
    }

    /** Copies whose operation was never stored, left by a crash during enqueue(). */
    private fun deleteOrphanedFiles(db: SQLiteDatabase) {
        filesDirectory.listFiles()?.forEach { file ->
            if (count(db, "SELECT COUNT(*) FROM operations WHERE id = ?", arrayOf(file.name.take(36))) == 0) file.delete()
        }
    }

    // Processing

    /**
     * Requeue what was being sent when the process died. Whether the server
     * got it is unknown; the unchanged idempotency key makes resending safe.
     */
    fun recoverInterrupted(alive: Set<String> = emptySet()): Int = write { db ->
        val ids = db.rawQuery("SELECT id FROM operations WHERE status = 'syncing'", null).use { it.strings() } - alive
        for (id in ids) {
            db.execSQL(
                """UPDATE operations SET detached = 0, updated_at = ?, next_attempt_at = 0,
                    status = CASE WHEN attempts >= max_attempts THEN 'failed' ELSE 'pending' END,
                    error_code = 'INTERRUPTED', error_message = 'The app stopped while this was being sent.'
                    WHERE id = ?""",
                arrayOf(clock(), id),
            )
        }
        ids.size
    }

    private val eligible = """account = ? AND status = 'pending' AND (unmetered_only = 0 OR CAST(? AS INTEGER) = 0)
        AND NOT EXISTS (SELECT 1 FROM dependencies WHERE operation_id = operations.id)"""

    /** Atomically take the next operation that may be sent now. */
    fun claim(account: String, metered: Boolean): ClaimedOperation? {
        while (true) {
            val row = write { db ->
                db.rawQuery(
                    "SELECT * FROM operations WHERE $eligible AND next_attempt_at <= ? ORDER BY priority DESC, seq LIMIT 1",
                    arrayOf(account, if (metered) "1" else "0", clock().toString()),
                ).use { cursor ->
                    if (!cursor.moveToFirst()) return@write null
                    val row = cursor.row()
                    db.execSQL(
                        "UPDATE operations SET status = 'syncing', attempts = attempts + 1, updated_at = ? WHERE id = ?",
                        arrayOf(clock(), row.getAsString("id")),
                    )
                    row
                }
            } ?: return null

            val id = row.getAsString("id")
            try {
                return ClaimedOperation(
                    id = id,
                    account = account,
                    method = row.getAsString("method"),
                    origin = row.getAsString("origin"),
                    payload = JSONObject(String(cipher.decrypt(row.getAsByteArray("payload"), "payload:$id"))),
                    idempotencyKey = row.getAsString("idempotency_key"),
                    attempts = row.getAsInteger("attempts") + 1,
                    maxAttempts = row.getAsInteger("max_attempts"),
                    networkFailures = row.getAsInteger("network_failures"),
                    unmeteredOnly = row.getAsInteger("unmetered_only") == 1,
                    uploadUrl = row.getAsByteArray("upload_url")?.let { String(cipher.decrypt(it, "upload:$id")) },
                )
            } catch (e: OfflineSyncError) {
                // A Keystore that is busy says nothing about the request.
                if (e.code != UNREADABLE) {
                    release(id, clock() + 30_000, e.code, e.message)
                    throw e
                }
                fail(id, "PAYLOAD_UNREADABLE", "The stored request can no longer be decrypted.", null, null)
            }
        }
    }

    /** When the next waiting operation becomes due, or null if none waits. */
    fun nextAttemptAt(account: String, metered: Boolean = false): Long? = read { db ->
        db.rawQuery("SELECT MIN(next_attempt_at) FROM operations WHERE $eligible", arrayOf(account, if (metered) "1" else "0"))
            .use { if (it.moveToFirst() && !it.isNull(0)) it.getLong(0) else null }
    }

    /** True when everything that could be sent insists on an unmetered network. */
    fun onlyUnmeteredWaiting(account: String): Boolean = nextAttemptAt(account, metered = true) == null

    // Outcomes. Each applies only while the operation is still being sent, except
    // success: that is a fact about the server and is always recorded.

    private fun settle(id: String, guard: String, set: String, vararg args: Any?): Boolean = write { update(it, id, guard, set, *args) }

    private fun update(db: SQLiteDatabase, id: String, guard: String, set: String, vararg args: Any?): Boolean =
        db.compileStatement("UPDATE operations SET detached = 0, updated_at = ?, $set WHERE id = ? AND $guard").use { statement ->
            (listOf<Any?>(clock()) + args + id).forEachIndexed { index, value ->
                when (value) {
                    null -> statement.bindNull(index + 1)
                    is ByteArray -> statement.bindBlob(index + 1, value)
                    is Number -> statement.bindLong(index + 1, value.toLong())
                    else -> statement.bindString(index + 1, value.toString())
                }
            }
            statement.executeUpdateDelete() > 0
        }

    /** Limited again here: bytes that are not text grow when they are decoded. */
    private fun sealResponse(id: String, body: String?) = body?.toByteArray()?.let {
        cipher.encrypt(if (it.size > MAX_RESPONSE_BYTES) it.copyOf(MAX_RESPONSE_BYTES) else it, "response:$id")
    }

    fun complete(id: String, responseStatus: Int?, body: String?, note: String? = null): Boolean {
        val response = sealResponse(id, body)
        // One transaction: a dependent that is not released with it would wait forever.
        val changed = write { db ->
            update(
                db, id, "status IN ('syncing', 'pending', 'failed', 'conflict')",
                """status = 'completed', completed_at = ?, error_code = ?, error_message = NULL, bytes_sent = bytes_total,
                    response_status = COALESCE(?, response_status), response = COALESCE(?, response), upload_url = NULL""",
                clock(), note, responseStatus, response,
            ).also { if (it) db.execSQL("DELETE FROM dependencies WHERE depends_on = ?", arrayOf(id)) }
        }
        if (changed) deleteFiles(id)
        return changed
    }

    fun fail(id: String, code: String, message: String, responseStatus: Int?, body: String?) = settle(
        id, "status = 'syncing'",
        "status = 'failed', error_code = ?, error_message = ?, response_status = ?, response = ?",
        code, message, responseStatus, sealResponse(id, body),
    )

    fun conflict(id: String, responseStatus: Int, body: String?) = settle(
        id, "status = 'syncing'",
        "status = 'conflict', conflicts = conflicts + 1, error_code = 'CONFLICT', error_message = 'The server reported a conflict.', response_status = ?, response = ?",
        responseStatus, sealResponse(id, body),
    )

    fun retryLater(id: String, at: Long, code: String, message: String, responseStatus: Int?) = settle(
        id, "status = 'syncing'",
        "status = 'pending', next_attempt_at = ?, error_code = ?, error_message = ?, response_status = ?",
        at, code, message, responseStatus,
    )

    /** Back to the queue without counting the attempt: the request was not at fault. */
    fun release(id: String, at: Long, code: String, message: String) = settle(
        id, "status = 'syncing'",
        """status = 'pending', attempts = MAX(attempts - 1, 0), next_attempt_at = ?, error_code = ?, error_message = ?,
            network_failures = network_failures + ${if (code == UNREACHABLE) 1 else 0}""",
        at, code, message,
    )

    fun requireAuthentication(account: String) = write { db ->
        db.execSQL("INSERT OR IGNORE INTO accounts (account) VALUES (?)", arrayOf(account))
        db.execSQL("UPDATE accounts SET authentication_required = 1 WHERE account = ?", arrayOf(account))
    }

    /** Hold back everything for a server that is down or asked to slow down, or for every server. */
    fun deferOrigin(account: String, origin: String?, until: Long, code: String) = write { db ->
        db.execSQL(
            """UPDATE operations SET next_attempt_at = ?, error_code = ?
                WHERE account = ? AND origin = COALESCE(?, origin) AND status = 'pending' AND next_attempt_at < ?""",
            arrayOf(until, code, account, origin, until),
        )
    }

    /** A new connection makes waiting out network failures pointless. */
    fun forgetNetworkBackoff() = write { db ->
        db.execSQL(
            "UPDATE operations SET next_attempt_at = 0, network_failures = 0 WHERE status = 'pending' AND error_code = ?",
            arrayOf(UNREACHABLE),
        )
    }

    fun saveUpload(id: String, uploadUrl: String?) =
        settle(id, "status = 'syncing'", "upload_url = ?", uploadUrl?.let { cipher.encrypt(it.toByteArray(), "upload:$id") })

    fun saveProgress(id: String, sent: Long, total: Long) =
        settle(id, "status = 'syncing'", "bytes_sent = ?, bytes_total = ?", sent, total)

    // Management

    fun cancel(id: String): JSONObject {
        val account = activeAccount()
        val cancelled = write { db ->
            when (statusOf(db, account, id)) {
                null -> throw OfflineSyncError("NOT_FOUND", "Operation $id does not exist.")
                "pending", "failed", "conflict" -> Unit
                "syncing" -> throw OfflineSyncError("INVALID_STATE", "The operation is being sent and can no longer be cancelled.")
                else -> throw OfflineSyncError("INVALID_STATE", "The operation is already finished.")
            }
            // Dependents can only be pending, or failed/conflicted from an earlier run.
            val ids = db.rawQuery(
                """WITH RECURSIVE tree(id) AS (VALUES (?) UNION
                    SELECT operation_id FROM dependencies JOIN tree ON depends_on = tree.id) SELECT id FROM tree""",
                arrayOf(id),
            ).use { it.strings() }
            for (each in ids) {
                db.execSQL(
                    "UPDATE operations SET status = 'cancelled', updated_at = ?, completed_at = ?, error_code = ? WHERE id = ?",
                    arrayOf(clock(), clock(), if (each == id) null else "DEPENDENCY_CANCELLED", each),
                )
                db.execSQL("DELETE FROM dependencies WHERE operation_id = ?", arrayOf(each))
            }
            ids
        }
        cancelled.forEach(::deleteFiles)
        return find(id)
    }

    fun retry(id: String?): Int {
        val account = activeAccount()
        return write { db ->
            if (id != null) {
                when (statusOf(db, account, id)) {
                    "failed" -> Unit
                    null -> throw OfflineSyncError("NOT_FOUND", "Operation $id does not exist.")
                    else -> throw OfflineSyncError("INVALID_STATE", "Only failed operations can be retried.")
                }
            }
            db.compileStatement(
                """UPDATE operations SET status = 'pending', attempts = 0, network_failures = 0, next_attempt_at = 0, updated_at = ?
                    WHERE account = ? AND status = 'failed'""" + if (id != null) " AND id = ?" else "",
            ).use {
                it.bindLong(1, clock())
                it.bindString(2, account)
                if (id != null) it.bindString(3, id)
                it.executeUpdateDelete()
            }
        }
    }

    fun resolve(id: String, action: String, body: String?, headers: JSONObject?): JSONObject {
        val account = activeAccount()
        if (read { statusOf(it, account, id) ?: throw OfflineSyncError("NOT_FOUND", "Operation $id does not exist.") } != "conflict") {
            throw OfflineSyncError("INVALID_STATE", "The operation is not in conflict.")
        }

        when (action) {
            "discard" -> complete(id, null, null, "RESOLVED_SERVER_WINS")
            "resend" -> write { db ->
                val sealed = db.rawQuery("SELECT payload FROM operations WHERE id = ?", arrayOf(id)).use { it.moveToFirst(); it.getBlob(0) }
                val payload = JSONObject(String(cipher.decrypt(sealed, "payload:$id")))
                if (body != null) {
                    if (payload.getJSONArray("files").length() > 0) {
                        throw OfflineSyncError("INVALID_OPERATION", "The data of a file upload cannot be replaced.")
                    }
                    payload.put("body", body)
                }

                val merged = JSONObject()
                val old = payload.getJSONObject("headers")
                for (name in old.keys()) {
                    if (name.lowercase() !in setOf("if-match", "if-none-match", "if-unmodified-since")) merged.put(name, old.get(name))
                }
                headers?.keys()?.forEach { merged.put(it, headers.get(it)) }
                payload.put("headers", merged)

                // A new key: this is a new decision, and a server may replay its
                // stored 409 for the old one.
                db.execSQL(
                    """UPDATE operations SET status = 'pending', payload = ?, idempotency_key = ?, attempts = 0,
                        next_attempt_at = 0, upload_url = NULL, updated_at = ? WHERE id = ?""",
                    arrayOf(sealPayload(id, payload), UUID.randomUUID().toString(), clock(), id),
                )
            }
            else -> throw OfflineSyncError("INVALID_PARAMETERS", "Unknown resolution.")
        }
        return find(id)
    }

    fun purge(olderThan: Long = Long.MAX_VALUE, account: String? = activeAccount()): Int {
        val ids = write { db ->
            val finished = "status IN ('completed', 'cancelled') AND completed_at < ?"
            if (account == null) deleteWhere(db, finished, arrayOf(olderThan.toString()))
            else deleteWhere(db, "$finished AND account = ?", arrayOf(olderThan.toString(), account))
        }
        ids.forEach(::deleteFiles)
        return ids.size
    }

    private fun deleteWhere(db: SQLiteDatabase, where: String, args: Array<String>): List<String> {
        val ids = db.rawQuery("SELECT id FROM operations WHERE $where", args).use { it.strings() }
        for (id in ids) {
            db.execSQL("DELETE FROM dependencies WHERE operation_id = ? OR depends_on = ?", arrayOf(id, id))
            db.execSQL("DELETE FROM operations WHERE id = ?", arrayOf(id))
        }
        return ids
    }

    // Reading

    fun find(id: String): JSONObject {
        val account = activeAccount()
        return read { db ->
            db.rawQuery("SELECT * FROM operations WHERE account = ? AND id = ?", arrayOf(account, id)).use {
                if (it.moveToFirst()) describe(db, it.row()) else throw OfflineSyncError("NOT_FOUND", "Operation $id does not exist.")
            }
        }
    }

    fun list(statuses: List<String>, limit: Int, after: Long): JSONArray {
        val account = activeAccount()
        return read { db ->
            val marks = statuses.joinToString(",") { "?" }
            db.rawQuery(
                "SELECT * FROM operations WHERE account = ? AND seq > ? AND status IN ($marks) ORDER BY seq LIMIT ?",
                arrayOf(account, after.toString(), *statuses.toTypedArray(), limit.coerceIn(1, 500).toString()),
            ).use { cursor ->
                val result = JSONArray()
                while (cursor.moveToNext()) result.put(describe(db, cursor.row()))
                result
            }
        }
    }

    fun counts(account: String): JSONObject = read { db ->
        db.rawQuery("SELECT status, COUNT(*) FROM operations WHERE account = ? GROUP BY status", arrayOf(account)).use {
            val counts = JSONObject()
            while (it.moveToNext()) counts.put(it.getString(0), it.getInt(1))
            counts
        }
    }

    private fun describe(db: SQLiteDatabase, row: ContentValues): JSONObject {
        val id = row.getAsString("id")
        val payload = try {
            JSONObject(String(cipher.decrypt(row.getAsByteArray("payload"), "payload:$id")))
        } catch (e: OfflineSyncError) {
            JSONObject()
        }
        val response = row.getAsByteArray("response")?.let {
            try { String(cipher.decrypt(it, "response:$id")) } catch (e: OfflineSyncError) { null }
        }
        val files = JSONArray()
        payload.optJSONArray("files")?.let { list ->
            for (i in 0 until list.length()) {
                val file = list.getJSONObject(i)
                files.put(JSONObject().put("name", file.get("name")).put("filename", file.get("filename")).put("mime", file.get("mime")).put("size", file.get("size")))
            }
        }

        // put(name, null) leaves the key out.
        return JSONObject()
            .put("id", id)
            .put("sequence", row.getAsLong("seq"))
            .put("status", row.getAsString("status"))
            .put("method", row.getAsString("method"))
            .put("url", payload.optString("url"))
            .put("headers", payload.optJSONObject("headers") ?: JSONObject())
            .put("body", if (payload.has("body")) payload.getString("body") else null)
            .put("files", files)
            .put("depends_on", JSONArray(db.rawQuery("SELECT depends_on FROM dependencies WHERE operation_id = ?", arrayOf(id)).use { it.strings() }))
            .put("idempotency_key", row.getAsString("idempotency_key"))
            .put("unique_key", row.getAsString("unique_key"))
            .put("response_body", response)
            .apply {
                for (key in listOf(
                    "priority", "attempts", "max_attempts", "conflicts", "bytes_sent", "bytes_total",
                    "created_at", "completed_at", "next_attempt_at", "response_status",
                )) put(key, row.get(key))
                for (key in listOf("error_code", "error_message")) put(key, row.get(key))
            }
    }

    private fun count(db: SQLiteDatabase, sql: String, args: Array<String>): Int =
        db.rawQuery(sql, args).use { it.moveToFirst(); it.getInt(0) }

    private fun Cursor.strings(): List<String> = buildList { while (moveToNext()) add(getString(0)) }

    private fun Cursor.row() = ContentValues().also { row ->
        for (i in 0 until columnCount) {
            when (getType(i)) {
                Cursor.FIELD_TYPE_NULL -> row.putNull(getColumnName(i))
                Cursor.FIELD_TYPE_INTEGER -> row.put(getColumnName(i), getLong(i))
                Cursor.FIELD_TYPE_BLOB -> row.put(getColumnName(i), getBlob(i))
                else -> row.put(getColumnName(i), getString(i))
            }
        }
    }
}
