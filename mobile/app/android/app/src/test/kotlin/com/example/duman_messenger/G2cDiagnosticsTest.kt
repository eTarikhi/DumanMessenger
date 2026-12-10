package com.example.duman_messenger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM-only tests for the diagnostic event formatter used by the 7B-3 transport instrumentation.
 * They pin the format contract that logcat readers rely on: field order, `null` rendering and
 * the trailing device-local monotonic `t=` stamp. No Android class is touched here.
 */
class G2cDiagnosticsTest {

    @Test
    fun `detail renders fields in order and appends the device-local monotonic stamp`() {
        assertEquals(
            "ret=true mtu=247 t=1234",
            G2cDiagnostics.detail(1234L, "ret" to true, "mtu" to 247),
        )
    }

    @Test
    fun `detail renders a null field as null instead of dropping it`() {
        assertEquals(
            "pend=none queued=null t=7",
            G2cDiagnostics.detail(7L, "pend" to "none", "queued" to null),
        )
    }

    @Test
    fun `detail with no fields renders only the timestamp`() {
        assertEquals("t=0", G2cDiagnostics.detail(0L))
    }

    @Test
    fun `detail keeps primitive fields inline for sizes indices statuses and flags`() {
        val line = G2cDiagnostics.detail(
            99L,
            "status" to 0,
            "pending" to 3,
            "queued" to 1,
            "closed" to false,
        )
        assertTrue(line.contains("status=0"))
        assertTrue(line.contains("pending=3"))
        assertTrue(line.contains("queued=1"))
        assertTrue(line.contains("closed=false"))
        assertTrue(line.endsWith("t=99"))
    }
}
