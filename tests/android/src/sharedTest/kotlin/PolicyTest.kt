package com.laratribe.offlinesync

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith

/** The Swift suite runs the same vectors, so both platforms retry alike. */
@RunWith(AndroidJUnit4::class)
class PolicyTest {
    private val vectors = JSONObject(javaClass.classLoader!!.getResource("policy-vectors.json")!!.readText())

    private fun each(name: String, block: (JSONObject) -> Unit) {
        val list = vectors.getJSONArray(name)
        for (i in 0 until list.length()) block(list.getJSONObject(i))
    }

    @Test fun classify() {
        val list = vectors.getJSONArray("classify")
        for (i in 0 until list.length()) {
            val (status, verdict) = list.getJSONArray(i).let { it.getInt(0) to it.getString(1) }
            assertEquals("$status", verdict, SyncPolicy.classify(status).name.lowercase())
        }
    }

    @Test fun backoff() = each("backoff") {
        assertEquals(
            "$it", it.getLong("expected"),
            SyncPolicy.backoff(it.getInt("attempt"), it.getLong("base"), it.getLong("max"), it.getInt("jitter"), it.getDouble("random")),
        )
    }

    @Test fun retryAfter() = each("retry_after") {
        val expected = if (it.isNull("expected")) null else it.getLong("expected")
        assertEquals("$it", expected, SyncPolicy.retryAfter(it.getString("header"), vectors.getLong("retry_after_now")))
    }

    @Test fun origin() = each("origin") {
        assertEquals(if (it.isNull("expected")) null else it.getString("expected"), SyncPolicy.origin(it.getString("url")))
    }
}
