package com.nativephp.mobile.lifecycle

object NativePHPLifecycle {
    private val listeners = java.util.concurrent.CopyOnWriteArrayList<Pair<String, (Map<String, Any>) -> Unit>>()

    fun on(event: String, callback: (Map<String, Any>) -> Unit): String {
        listeners += event to callback
        return event
    }

    fun post(event: String, data: Map<String, Any> = emptyMap()) = listeners.filter { it.first == event }.forEach { it.second(data) }

    object Events {
        const val ON_RESUME = "onResume"
        const val ON_PAUSE = "onPause"
    }
}
