package com.laratribe.offlinesync

import android.database.sqlite.SQLiteDatabase
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class QueueTest : Harness() {
    private val file get() = File(directory, "queue.sqlite")

    @Test fun survivesARestart() {
        val id = enqueue()
        relaunch()
        assertEquals("pending", status(id))
        assertEquals("{\"a\":1}", store.find(id).getString("body"))
    }

    @Test fun requeuesWhatWasInFlightWhenTheProcessDied() {
        val id = enqueue()
        val key = store.claim("default", false)!!.idempotencyKey
        relaunch()
        assertEquals(1, store.recoverInterrupted())
        val operation = store.find(id)
        assertEquals("pending", operation.getString("status"))
        assertEquals("INTERRUPTED", operation.getString("error_code"))
        assertEquals("the key must not change", key, operation.getString("idempotency_key"))
    }

    @Test fun anOperationThatKeepsKillingTheAppStopsBeingRetried() {
        val id = enqueue("/x", "max_attempts" to 2)
        repeat(2) {
            store.claim("default", false)
            relaunch()
            store.recoverInterrupted()
        }
        assertEquals("failed", status(id))
    }

    @Test fun nothingSensitiveIsReadableOnDisk() {
        store.setAccount("u1", "Bearer top-secret-token", "https://api.test:443")
        enqueue("/secret-path", "body" to "{\"name\":\"Rahul-private\"}")
        store.close()
        val bytes = directory.walk().filter { it.isFile }.joinToString("") { String(it.readBytes(), Charsets.ISO_8859_1) }
        for (secret in listOf("top-secret-token", "Rahul-private", "secret-path")) assertFalse(secret, bytes.contains(secret))
    }

    @Test fun aLostKeyFailsTheOperationInsteadOfTheEngine() {
        val id = enqueue()
        store.close()
        store = QueueStore(directory, AesGcmCipher { javax.crypto.spec.SecretKeySpec(ByteArray(32) { 9 }, "AES") }) { now }
        assertNull(store.claim("default", false))
        assertEquals("PAYLOAD_UNREADABLE", store.find(id).getString("error_code"))
    }

    @Test fun deduplicates() {
        val first = enqueue("/x", "unique_key" to "student-1")
        val second = operation("/x", "unique_key" to "student-1")
        assertEquals(first, second.getString("id"))
        assertTrue(second.getBoolean("deduplicated"))

        store.claim("default", false)
        store.complete(first, 200, null)
        assertNotEquals("a finished operation no longer blocks its key", first, enqueue("/x", "unique_key" to "student-1"))

        val keyed = enqueue("/y", "idempotency_key" to "k1")
        assertEquals(keyed, enqueue("/y", "idempotency_key" to "k1"))
    }

    @Test fun isolatesAccounts() {
        store.setAccount("a", null, null)
        val id = enqueue()
        store.setAccount("b", null, null)
        assertNull(store.claim("b", false))
        assertEquals(0, store.list(listOf("pending"), 10, 0).length())
        assertError("NOT_FOUND") { store.find(id) }
        assertError("NOT_FOUND") { store.cancel(id) }
        assertEquals(0, store.retry(null))
        store.clearAccount("b", false)
        store.setAccount("a", null, null)
        assertEquals("pending", status(id))
        store.clearAccount("a", true)
        store.setAccount("a", null, null)
        assertError("NOT_FOUND") { store.find(id) }
    }

    @Test fun bindsTokensToTheirOrigin() {
        store.setAccount("a", "Bearer t", "https://api.test:443")
        assertEquals("Bearer t", store.authorization("a", "https://api.test:443"))
        assertNull(store.authorization("a", "https://evil.test:443"))
        assertNull(store.authorization("b", "https://api.test:443"))
    }

    @Test fun ordersByPriorityThenAge() {
        val first = enqueue()
        val second = enqueue()
        val urgent = enqueue("/x", "priority" to 5)
        assertEquals(listOf(urgent, first, second), List(3) { store.claim("default", false)!!.id })
    }

    @Test fun waitsForDependencies() {
        val parent = enqueue()
        val child = enqueue("/child", "priority" to 9, "depends_on" to JSONArray().put(parent))
        assertEquals(parent, store.claim("default", false)!!.id)
        assertNull(store.claim("default", false))
        store.fail(parent, "HTTP_422", "", 422, null)
        assertNull("a failed parent holds its children", store.claim("default", false))
        store.retry(parent)
        store.claim("default", false)
        store.complete(parent, 200, null)
        assertEquals(child, store.claim("default", false)!!.id)
        assertError("DEPENDENCY_NOT_FOUND") { enqueue("/x", "depends_on" to JSONArray().put("nope")) }
    }

    @Test fun cancelsWithDependents() {
        val parent = enqueue()
        val child = enqueue("/x", "depends_on" to JSONArray().put(parent))
        val grandchild = enqueue("/x", "depends_on" to JSONArray().put(child))
        store.cancel(parent)
        assertEquals("cancelled", status(grandchild))
        assertEquals("DEPENDENCY_CANCELLED", store.find(child).getString("error_code"))
        assertError("INVALID_STATE") { store.cancel(parent) }

        val sending = enqueue()
        store.claim("default", false)
        assertError("INVALID_STATE") { store.cancel(sending) }
    }

    @Test fun refusesWhatWebPagesShouldNotSend() {
        assertError("INVALID_OPERATION") { enqueue("/x", "url" to "file:///etc/hosts") }
        assertError("INVALID_OPERATION") { enqueue("/x", "method" to "TRACE") }
        configure("allow_insecure" to false)
        assertError("INVALID_OPERATION") { enqueue() }
    }

    @Test fun enforcesLimits() {
        configure("max_operations" to 1, "max_file_bytes" to 10)
        assertError("FILE_TOO_LARGE") { enqueue("/x", *upload(tempFile(11))) }
        assertError("FILE_NOT_FOUND") { enqueue("/x", *upload(File("/nope"))) }
        enqueue()
        assertError("QUEUE_FULL") { enqueue() }
        assertEquals("no copies are left behind", 0, store.filesDirectory.list()!!.size)
    }

    @Test fun rebuildsACorruptedDatabaseAndKeepsWhatIsReadable() {
        val ids = List(300) { enqueue("/n/$it", "body" to "x".repeat(500)) }
        store.close()
        val pages = file.length() / 4096
        RandomAccessFile(file, "rw").use {
            for (page in pages - 12 until pages - 8) {
                it.seek(page * 4096)
                it.write(ByteArray(4096) { 0x5A })
            }
        }
        launch()
        val left = store.counts("default").optInt("pending")
        assertTrue("kept $left of ${ids.size}", left in 200 until ids.size)
        assertEquals(left.toString(), store.meta("recovered_operations"))
        assertTrue("the damaged file is kept", directory.list()!!.any { it.startsWith("queue.corrupt-") })
        enqueue()
    }

    @Test fun replacesAFileThatIsNoDatabaseAtAll() {
        enqueue()
        store.close()
        file.writeBytes(ByteArray(8192) { 1 })
        File(file.path + "-wal").delete()
        launch()
        configure()
        assertEquals("pending", status(enqueue()))
        assertEquals("0", store.meta("recovered_operations"))
    }

    @Test fun refusesADatabaseFromANewerVersionWithoutTouchingIt() {
        enqueue()
        store.close()
        SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE).use { it.version = 99 }
        launch()
        assertError("MIGRATION_FAILED") { store.counts("default") }
        SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE).use { it.version = QueueStore.MIGRATIONS.size }
        assertEquals(1, store.counts("default").getInt("pending"))
    }

    @Test fun reportsAFullDisk() {
        enqueue()
        val database = QueueStore::class.java.getDeclaredField("database").apply { isAccessible = true }.get(store) as SQLiteDatabase
        // The limit is per connection. Inside a transaction we have the writing one.
        database.beginTransactionNonExclusive()
        database.maximumSize = database.pageSize * 40L
        database.endTransaction()
        var failure: String? = null
        for (i in 0..200) try { enqueue("/x", "body" to "x".repeat(4000)) } catch (e: OfflineSyncError) { failure = e.code; break }
        assertEquals("STORAGE_FULL", failure)
        assertTrue(store.counts("default").getInt("pending") > 0)
    }

    @Test fun reportsALockedDatabase() {
        enqueue()
        SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE).use { other ->
            other.execSQL("BEGIN IMMEDIATE")
            assertError("DATABASE_LOCKED") { enqueue() }
            other.execSQL("COMMIT")
        }
        enqueue()
        assertEquals(2, store.counts("default").getInt("pending"))
    }

    @Test fun handlesThousandsOfOperationsFromManyThreads() {
        val pool = Executors.newFixedThreadPool(8)
        repeat(2000) { pool.execute { enqueue("/n/$it", "body" to "{}") } }
        pool.shutdown()
        assertTrue(pool.awaitTermination(120, TimeUnit.SECONDS))
        assertEquals(2000, store.counts("default").getInt("pending"))
        val seen = HashSet<String>()
        while (true) seen += (store.claim("default", false) ?: break).id
        assertEquals("each is claimed exactly once", 2000, seen.size)
    }

    @Test fun purgesFinishedOperationsOnly() {
        val done = enqueue()
        store.claim("default", false)
        store.complete(done, 200, null)
        enqueue()
        now += 1000
        assertEquals(1, store.purge())
        assertEquals(1, store.counts("default").getInt("pending"))
    }
}
