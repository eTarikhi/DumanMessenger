package com.example.duman_messenger

/**
 * Increment 7B-3 diagnostic formatting, shared by the G2-C GATT client and server.
 *
 * Diagnostic events carry a device-local monotonic timestamp (`t=`, milliseconds since device
 * boot, captured by the caller via `SystemClock.elapsedRealtime()`). The value is *not*
 * wall-clock time and is **not comparable across devices** — only same-device event ordering is
 * meaningful. Cross-device correlation must use the logcat wall-clock prefix, never `t=`.
 *
 * Event values are bounded by construction: statuses, boolean flags, indices, sizes and counts
 * only. Payload bytes, keys, fingerprints and message contents must never be placed in a field.
 * This object is deliberately free of Android imports so it stays JVM-testable.
 */
internal object G2cDiagnostics {
    /**
     * Renders `field=value field=value … t=<nowMs>`. A null value renders as `null`; a field
     * list of zero yields `t=<nowMs>`. Pure function: the caller supplies the clock reading.
     */
    fun detail(nowMs: Long, vararg fields: Pair<String, Any?>): String {
        val body = fields.joinToString(" ") { (key, value) -> "$key=$value" }
        return if (body.isEmpty()) "t=$nowMs" else "$body t=$nowMs"
    }
}
