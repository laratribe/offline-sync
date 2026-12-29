package com.laratribe.offlinesync

import android.content.Context
import android.util.Log
import com.nativephp.mobile.bridge.BridgeFunction
import com.nativephp.mobile.bridge.BridgeResponse
import org.json.JSONArray
import org.json.JSONObject

/** Named in nativephp.json; NativePHP calls it when the activity starts. */
fun initializeOfflineSync(context: Context) {
    try {
        SyncEngine.get(context).start()
    } catch (e: Exception) {
        // Never keep the app from starting. The next call reports the problem.
        Log.e(SyncEngine.TAG, "Could not start (${e.javaClass.simpleName})")
    }
}

object OfflineSyncFunctions {
    abstract class Function(context: Context) : BridgeFunction {
        protected val engine by lazy { SyncEngine.get(context) }
        protected val store get() = engine.store

        final override fun execute(parameters: Map<String, Any>): Map<String, Any> = try {
            mapOf("ok" to true, "data" to run(JSONObject(parameters)))
        } catch (e: OfflineSyncError) {
            Log.w(SyncEngine.TAG, "${javaClass.simpleName} failed: ${e.code}")
            BridgeResponse.error(e.code, e.message)
        } catch (e: org.json.JSONException) {
            BridgeResponse.error("INVALID_PARAMETERS", "The parameters have the wrong shape.")
        }

        protected abstract fun run(parameters: JSONObject): JSONObject

        protected fun done(): JSONObject = JSONObject().put("done", true)
    }

    class Configure(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject {
            store.setMeta("config", parameters.toString())
            return done()
        }
    }

    class SetAccount(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject {
            val authorization = if (parameters.has("authorization")) parameters.getString("authorization") else null
            store.setAccount(parameters.getString("account"), authorization, if (authorization != null) parameters.getString("origin") else null)
            engine.operationAdded()
            return done()
        }
    }

    class ClearAccount(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject {
            engine.runner.clearAccount(parameters.getString("account"), parameters.optBoolean("delete_operations"))
            return done()
        }
    }

    class Enqueue(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject =
            store.enqueue(parameters, engine.runner.config()).also { engine.operationAdded() }
    }

    class Sync(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject {
            engine.requestSync("manual")
            return done()
        }
    }

    class Pause(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject {
            store.setMeta("paused", "1")
            return done()
        }
    }

    class Resume(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject {
            store.setMeta("paused", "0")
            engine.operationAdded()
            return done()
        }
    }

    class Cancel(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject = store.cancel(parameters.getString("id"))
    }

    class Retry(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject {
            val id = if (parameters.has("id")) parameters.getString("id") else null
            val result = JSONObject().put("count", store.retry(id))
            if (id != null) result.put("operation", store.find(id))
            engine.operationAdded()
            return result
        }
    }

    class Resolve(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject = store.resolve(
            parameters.getString("id"), parameters.getString("action"),
            if (parameters.has("body")) parameters.getString("body") else null,
            parameters.optJSONObject("headers"),
        ).also { engine.operationAdded() }
    }

    class List(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject {
            val statuses = parameters.optJSONArray("statuses") ?: JSONArray()
            return JSONObject().put(
                "operations",
                store.list((0 until statuses.length()).map(statuses::getString), parameters.optInt("limit", 100), parameters.optLong("after", 0)),
            )
        }
    }

    class Find(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject = store.find(parameters.getString("id"))
    }

    class Status(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject = engine.status()
    }

    class Purge(context: Context) : Function(context) {
        override fun run(parameters: JSONObject): JSONObject = JSONObject().put("count", store.purge())
    }
}
