package com.laratribe.offlinesync

import okhttp3.Call
import okhttp3.Headers
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okio.Buffer
import okio.BufferedSink
import okio.ForwardingSink
import okio.buffer
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.io.InterruptedIOException
import java.io.RandomAccessFile
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.UnknownHostException
import java.util.Base64
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLException

sealed class Outcome {
    class Answered(val status: Int, val body: String?, val retryAfter: String?) : Outcome()

    /** [counts] is false when the server was never reached. */
    class Failed(val code: String, val message: String, val counts: Boolean, val permanent: Boolean = false) : Outcome()

    /** We stopped it ourselves. */
    object Stopped : Outcome()
}

interface Transport {
    fun send(operation: ClaimedOperation, authorization: String?, config: SyncConfig, uploads: UploadListener): Outcome
    fun probe(url: String, config: SyncConfig): Boolean

    /** Cancel the current request, and refuse new ones until [start]. */
    fun stop()
    fun start()
}

interface UploadListener {
    /** Asked before each part of a resumable upload. */
    fun mayContinue(): Boolean
    fun progress(sent: Long, total: Long)
    fun location(url: String?)
}

class HttpTransport : Transport {
    private companion object {
        const val TUS_CHUNK = 5L * 1024 * 1024

        /** The upload is gone, or its address has expired. A new one can be created. */
        val EXPIRED = listOf(403, 404, 410)
    }

    // Redirects would replay a body, and possibly a token, to a place nobody
    // chose. OkHttp may try a host's other addresses when one does not connect,
    // but OneShot keeps it from resending anything behind the queue's back.
    private val client = OkHttpClient.Builder()
        .followRedirects(false)
        .followSslRedirects(false)
        .build()

    @Volatile private var current: Call? = null
    @Volatile private var stopped = false

    override fun stop() {
        stopped = true
        current?.cancel()
    }

    override fun start() {
        stopped = false
    }

    override fun probe(url: String, config: SyncConfig): Boolean = try {
        call(Request.Builder().url(url).build(), minOf(config.timeoutMs, 10_000)) { it.isSuccessful }
    } catch (e: IOException) {
        false
    } catch (e: IllegalArgumentException) {
        false
    }

    override fun send(operation: ClaimedOperation, authorization: String?, config: SyncConfig, uploads: UploadListener): Outcome {
        val files = operation.payload.getJSONArray("files")

        return try {
            for (i in 0 until files.length()) {
                val file = File(files.getJSONObject(i).getString("path"))
                if (!file.isFile) return Outcome.Failed("FILE_NOT_FOUND", "The file ${file.name} no longer exists.", true, permanent = true)
                if (!file.canRead()) return Outcome.Failed("FILE_UNREADABLE", "The file ${file.name} can no longer be read.", true, permanent = true)
            }

            val headers = headers(operation, authorization, config)
            when {
                files.length() == 0 -> exchange(request(operation, headers), config.timeoutMs, config.maxResponseBytes)
                files.getJSONObject(0).optString("protocol") == "tus" -> tus(operation, headers, authorization, config, uploads)
                else -> exchange(
                    Request.Builder().url(operation.payload.getString("url")).headers(headers)
                        .method(operation.method, ProgressBody(multipart(operation.payload), uploads)).build(),
                    config.uploadTimeoutMs, config.maxResponseBytes,
                )
            }
        } catch (e: IOException) {
            if (stopped) Outcome.Stopped else classify(e)
        } catch (e: IllegalArgumentException) {
            Outcome.Failed("INVALID_REQUEST", "The request could not be built.", true, permanent = true)
        }
    }

    private fun classify(e: IOException): Outcome.Failed = when (e) {
        is UnknownHostException -> Outcome.Failed(QueueStore.UNREACHABLE, "The server name could not be resolved.", false)
        is ConnectException, is NoRouteToHostException -> Outcome.Failed(QueueStore.UNREACHABLE, "The server could not be reached.", false)
        is SSLException -> Outcome.Failed("TLS_FAILED", "A secure connection could not be established.", true)
        is InterruptedIOException -> Outcome.Failed("TIMEOUT", "The server did not answer in time.", true)
        else -> Outcome.Failed("CONNECTION_LOST", "The connection was lost before the server answered.", true)
    }

    private fun headers(operation: ClaimedOperation, authorization: String?, config: SyncConfig): Headers {
        val headers = Headers.Builder().set("Accept", "application/json")
        if (authorization != null) headers.set("Authorization", authorization)
        val custom = operation.payload.getJSONObject("headers")
        for (name in custom.keys()) headers.set(name, custom.getString(name))
        return headers.set(config.idempotencyHeader, operation.idempotencyKey).build()
    }

    private fun request(operation: ClaimedOperation, headers: Headers): Request {
        val body = when {
            operation.payload.has("body") -> operation.payload.getString("body").toByteArray()
                .toRequestBody((headers["Content-Type"] ?: "application/json").toMediaType())
            operation.method in setOf("POST", "PUT", "PATCH") -> ByteArray(0).toRequestBody()
            else -> null
        }
        return Request.Builder().url(operation.payload.getString("url")).headers(headers).method(operation.method, body).build()
    }

    private fun multipart(payload: JSONObject): RequestBody {
        val body = MultipartBody.Builder().setType(MultipartBody.FORM)
        payload.optJSONObject("fields")?.let { fields -> fields.keys().forEach { body.addFormDataPart(it, fields.getString(it)) } }
        val files = payload.getJSONArray("files")
        for (i in 0 until files.length()) {
            val file = files.getJSONObject(i)
            val source = File(file.getString("path"))
            body.addFormDataPart(file.getString("name"), file.getString("filename"), FilePart(source, file.getString("mime"), 0, source.length()))
        }
        return body.build()
    }

    private fun <T> call(request: Request, timeoutMs: Long, read: (Response) -> T): T {
        val call = client.newBuilder()
            .callTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .writeTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .build().newCall(request.newBuilder().method(request.method, request.body?.let(::OneShot)).build())
        current = call
        try {
            if (stopped) throw IOException("stopped")
            return call.execute().use(read)
        } finally {
            current = null
        }
    }

    private fun exchange(request: Request, timeoutMs: Long, limit: Long): Outcome =
        call(request, timeoutMs) { Outcome.Answered(it.code, it.text(limit), it.header("Retry-After")) }

    /** Reads at most [limit] bytes, so a huge answer cannot exhaust memory. */
    private fun Response.text(limit: Long): String? {
        val buffer = Buffer()
        val source = body?.source() ?: return null
        while (buffer.size < limit) {
            if (source.read(buffer, minOf(8192, limit - buffer.size)) == -1L) break
        }
        return if (buffer.size == 0L) null else buffer.readUtf8()
    }

    /** Resumable upload, tus 1.0.0: create once, then continue from the server's offset. */
    private fun tus(
        operation: ClaimedOperation, headers: Headers, authorization: String?, config: SyncConfig, uploads: UploadListener,
    ): Outcome {
        val meta = operation.payload.getJSONArray("files").getJSONObject(0)
        val file = File(meta.getString("path"))
        val total = file.length()
        val url = operation.payload.getString("url")
        val limit = config.maxResponseBytes
        var location = operation.uploadUrl
        var offset = -1L

        // The upload URL may be on another host, which must not see the token.
        fun trusted(target: String) = SyncPolicy.origin(target) == operation.origin
        fun Request.Builder.authorized(target: String) = apply {
            header("Tus-Resumable", "1.0.0")
            if (authorization != null && trusted(target)) header("Authorization", authorization)
        }
        // Such a host refusing us says nothing about the account's sign-in.
        fun expired(status: Int, target: String) = status in EXPIRED || (status == 401 && !trusted(target))

        if (location != null) {
            val known = location
            var position: Long? = null
            val answer = call(Request.Builder().url(known).head().authorized(known).build(), config.timeoutMs) {
                position = it.header("Upload-Offset")?.toLongOrNull()
                Outcome.Answered(it.code, null, it.header("Retry-After"))
            }
            val stored = position?.takeIf { it in 0..total }
            when {
                answer.status in 200..299 && stored != null -> offset = stored
                answer.status in 200..299 || expired(answer.status, known) -> location = null
                else -> return answer
            }
        }

        if (location == null) {
            val fields = JSONObject((operation.payload.optJSONObject("fields") ?: JSONObject()).toString())
            fields.put("filename", meta.getString("filename")).put("filetype", meta.getString("mime"))
            val metadata = fields.keys().asSequence()
                .map { it.replace(Regex("[ ,]"), "_") + " " + Base64.getEncoder().encodeToString(fields.getString(it).toByteArray()) }
                .joinToString(",")
            val create = Request.Builder().url(url).headers(headers).authorized(url)
                .header("Upload-Length", total.toString()).header("Upload-Metadata", metadata)
                .post(ByteArray(0).toRequestBody()).build()

            var target: String? = null
            val answer = call(create, config.timeoutMs) {
                target = it.header("Location")?.let { value -> it.request.url.resolve(value)?.toString() }
                Outcome.Answered(it.code, it.text(limit), it.header("Retry-After"))
            }
            if (answer.status !in 200..299) return answer
            location = target ?: return Outcome.Failed("INVALID_RESPONSE", "The server did not say where to upload to.", true, permanent = true)
            if (location.startsWith("http://") && !config.allowInsecure) {
                return Outcome.Failed("INVALID_RESPONSE", "The server asked for an insecure upload.", true, permanent = true)
            }
            uploads.location(location)
            offset = 0
            if (total == 0L) return answer
        }

        val target = location
        var last: Outcome.Answered = Outcome.Answered(204, null, null)
        while (offset < total) {
            if (!uploads.mayContinue()) return Outcome.Stopped
            val length = minOf(TUS_CHUNK, total - offset)
            val patch = Request.Builder().url(target).authorized(target).header("Upload-Offset", offset.toString())
                .patch(FilePart(file, "application/offset+octet-stream", offset, length)).build()
            var next: String? = null
            last = call(patch, config.uploadTimeoutMs) {
                next = it.header("Upload-Offset")
                Outcome.Answered(it.code, it.text(limit), it.header("Retry-After"))
            }
            // 409 here means our offset is stale, not that the data conflicts.
            if (last.status == 409) return mismatch()
            if (expired(last.status, target)) return Outcome.Failed("UPLOAD_EXPIRED", "The upload expired and will start again.", true)
            if (last.status !in 200..299) return last
            // Believe what the server says it stored, or an incomplete file would count as sent.
            offset = if (next == null) offset + length else next?.toLongOrNull()?.takeIf { it in (offset + 1)..total } ?: return mismatch()
            uploads.progress(offset, total)
        }
        return last
    }

    private fun mismatch() = Outcome.Failed("UPLOAD_OFFSET_MISMATCH", "The upload will continue from the server's position.", true)

    private class OneShot(private val body: RequestBody) : RequestBody() {
        override fun contentType() = body.contentType()
        override fun contentLength() = body.contentLength()
        override fun isOneShot() = true
        override fun writeTo(sink: BufferedSink) = body.writeTo(sink)
    }

    private class FilePart(private val file: File, private val mime: String, private val offset: Long, private val length: Long) : RequestBody() {
        override fun contentType() = mime.toMediaType()
        override fun contentLength() = length
        override fun writeTo(sink: BufferedSink) {
            RandomAccessFile(file, "r").use { input ->
                input.seek(offset)
                val buffer = ByteArray(65_536)
                var left = length
                while (left > 0) {
                    val read = input.read(buffer, 0, minOf(buffer.size.toLong(), left).toInt())
                    if (read == -1) throw IOException("The file became shorter while it was being sent.")
                    sink.write(buffer, 0, read)
                    left -= read
                }
            }
        }
    }

    private class ProgressBody(private val body: RequestBody, private val uploads: UploadListener) : RequestBody() {
        override fun contentType() = body.contentType()
        override fun contentLength() = body.contentLength()
        override fun writeTo(sink: BufferedSink) {
            val total = contentLength()
            var sent = 0L
            val counting = object : ForwardingSink(sink) {
                override fun write(source: Buffer, byteCount: Long) {
                    super.write(source, byteCount)
                    sent += byteCount
                    uploads.progress(sent, total)
                }
            }
            counting.buffer().also(body::writeTo).flush()
        }
    }
}
