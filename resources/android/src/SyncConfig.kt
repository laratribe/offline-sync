package com.laratribe.offlinesync

import org.json.JSONObject

/** Settings sent by the PHP layer and stored with the queue, so background runs have them. */
class SyncConfig(json: JSONObject = JSONObject()) {
    val autoSync = json.optBoolean("auto_sync", true)
    val background = json.optBoolean("background", true)
    val unmeteredOnly = json.optBoolean("unmetered_only", false)
    val allowInsecure = json.optBoolean("allow_insecure", false)
    val healthUrl: String = json.optString("health_url", "")
    val timeoutMs = json.optLong("timeout_ms", 30_000)
    val uploadTimeoutMs = json.optLong("upload_timeout_ms", 600_000)
    val maxAttempts = json.optInt("max_attempts", 8)
    val baseDelayMs = json.optLong("base_delay_ms", 5_000)
    val maxDelayMs = json.optLong("max_delay_ms", 3_600_000)
    val jitterPercent = json.optInt("jitter_percent", 50)
    val idempotencyHeader: String = json.optString("idempotency_header", "Idempotency-Key")
    val notify = json.optBoolean("notify", false)
    val notifyTitle: String = json.optString("notify_title", "Sync complete")
    val notifyBody: String = json.optString("notify_body", ":count change(s) synchronized")
    val maxOperations = json.optInt("max_operations", 10_000)
    // SQLite rows over 2 MB cannot be read back on Android.
    val maxBodyBytes = json.optInt("max_body_bytes", 1_048_576).coerceAtMost(1_048_576)
    val maxFileBytes = json.optLong("max_file_bytes", 104_857_600)
    val maxResponseBytes = json.optLong("max_response_bytes", 262_144).coerceAtMost(524_288)
    val retentionMs = json.optLong("retention_ms", 259_200_000)
}
