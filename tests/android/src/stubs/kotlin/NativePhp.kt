// The parts of nativephp/mobile 4.10 this plugin touches, with the same signatures.
package com.nativephp.mobile.bridge

interface BridgeFunction {
    fun execute(parameters: Map<String, Any>): Map<String, Any>
}

object BridgeResponse {
    fun error(code: String, message: String, data: Map<String, Any> = emptyMap()): Map<String, Any> =
        mapOf("status" to "error", "code" to code, "message" to message, "data" to data)
}
