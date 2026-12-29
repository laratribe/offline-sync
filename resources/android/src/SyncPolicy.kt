package com.laratribe.offlinesync

import java.net.URI
import java.text.ParsePosition
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone

/** An error with a code the PHP layer maps to an exception. */
class OfflineSyncError(val code: String, override val message: String) : Exception(message)

enum class Verdict { SUCCESS, RETRY, CONFLICT, AUTH, PERMANENT }

/**
 * Retry decisions. Pure functions, mirrored in SyncPolicy.swift and held
 * together by tests/Fixtures/policy-vectors.json.
 */
object SyncPolicy {
    private const val MAX_RETRY_AFTER_MS = 604_800_000L

    fun classify(status: Int): Verdict = when (status) {
        in 200..299 -> Verdict.SUCCESS
        401 -> Verdict.AUTH
        409, 412 -> Verdict.CONFLICT
        408, 423, 425, 429, 500, 502, 503, 504 -> Verdict.RETRY
        else -> Verdict.PERMANENT
    }

    /** Exponential delay of which [jitterPercent] is random. [random] is 0 to 1. */
    fun backoff(attempt: Int, base: Long, max: Long, jitterPercent: Int, random: Double): Long {
        var delay = minOf(base, max)
        var step = 1
        while (step < attempt && delay < max) {
            delay = minOf(delay * 2, max)
            step++
        }
        val jitter = delay * jitterPercent / 100
        return delay - jitter + (jitter * random).toLong()
    }

    /** Milliseconds to wait, from a Retry-After of seconds or an HTTP date. */
    fun retryAfter(header: String?, now: Long): Long? {
        val value = header?.trim().orEmpty()
        if (value.isEmpty()) return null

        if (value.all { it in '0'..'9' }) {
            val seconds = value.toLongOrNull() ?: return null
            return if (seconds > MAX_RETRY_AFTER_MS / 1000) MAX_RETRY_AFTER_MS else seconds * 1000
        }

        val format = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss zzz", Locale.US)
        format.timeZone = TimeZone.getTimeZone("GMT")
        val date = format.parse(value, ParsePosition(0)) ?: return null
        return (date.time - now).coerceIn(0, MAX_RETRY_AFTER_MS)
    }

    /** scheme://host:port in lower case. Tokens are bound to this. */
    fun origin(url: String): String? = try {
        val uri = URI(url)
        val scheme = uri.scheme?.lowercase(Locale.ROOT)
        val host = uri.host?.lowercase(Locale.ROOT)
        when {
            host.isNullOrEmpty() -> null
            scheme == "https" -> "https://$host:${if (uri.port == -1) 443 else uri.port}"
            scheme == "http" -> "http://$host:${if (uri.port == -1) 80 else uri.port}"
            else -> null
        }
    } catch (e: Exception) {
        null
    }
}
