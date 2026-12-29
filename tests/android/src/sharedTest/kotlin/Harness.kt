package com.laratribe.offlinesync

import androidx.test.core.app.ApplicationProvider
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Before
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import javax.crypto.spec.SecretKeySpec

/** A real queue and HTTP client against a local server, with a clock we control. */
abstract class Harness {
    val directory = File(ApplicationProvider.getApplicationContext<android.content.Context>().cacheDir, "queue-${System.nanoTime()}")
    val cipher = AesGcmCipher { SecretKeySpec(ByteArray(32) { 7 }, "AES") }
    val server = MockWebServer()
    val events = CopyOnWriteArrayList<Pair<String, JSONObject>>()
    var now = 1_792_000_000_000L
    var state = NetworkState(true, "wifi", false)

    /** Runs each time the engine looks at the network, which it does just before it takes an operation. */
    var onNetwork: () -> Unit = {}
    lateinit var store: QueueStore
    lateinit var runner: SyncRunner

    @Before fun boot() {
        directory.mkdirs()
        server.start()
        launch()
        configure()
    }

    @After fun shutdown() {
        store.close()
        server.shutdown()
        directory.deleteRecursively()
    }

    /** What a process start does. */
    fun launch(cipher: PayloadCipher = this.cipher) {
        store = QueueStore(directory, cipher) { now }
        runner = SyncRunner(store, HttpTransport(), { onNetwork(); state }, { name, payload -> events += name to payload }, { now }, { 0.5 })
    }

    fun relaunch(cipher: PayloadCipher = this.cipher) {
        store.close()
        launch(cipher)
    }

    fun configure(vararg values: Pair<String, Any>) =
        store.setMeta("config", JSONObject(mapOf("allow_insecure" to true, "jitter_percent" to 0, "timeout_ms" to 1000) + values).toString())

    fun enqueue(path: String = "/items", vararg values: Pair<String, Any>): String = operation(path, *values).getString("id")

    fun operation(path: String = "/items", vararg values: Pair<String, Any>): JSONObject =
        store.enqueue(JSONObject(mapOf("url" to server.url(path).toString(), "method" to "POST", "body" to "{\"a\":1}") + values), runner.config())

    fun upload(file: File, vararg options: Pair<String, Any>) = arrayOf(
        "files" to JSONArray().put(JSONObject(mapOf("name" to "photo", "path" to file.path, "filename" to "p.bin", "mime" to "image/png") + options)),
        "fields" to JSONObject().put("caption", "Hi"),
    )

    fun tempFile(size: Int) = File(directory, "source-$size.bin").apply { writeBytes(ByteArray(size) { (it % 251).toByte() }) }

    fun status(id: String): String = store.find(id).getString("status")

    fun eventNames() = events.map { it.first }

    fun assertError(code: String, block: () -> Unit) {
        try {
            block()
        } catch (e: OfflineSyncError) {
            assertEquals(code, e.code)
            return
        }
        fail("Expected $code")
    }
}
