package com.nativephp.mobile.ui.nativerender

class NativeElementBridge private constructor() {
    companion object {
        val sent = java.util.concurrent.CopyOnWriteArrayList<Pair<String, String>>()
        fun sendNativeEvent(eventName: String, payloadJson: String) {
            sent += eventName to payloadJson
        }
    }
}
