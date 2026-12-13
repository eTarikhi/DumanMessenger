package com.example.duman_messenger

import android.bluetooth.le.AdvertiseCallback
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM-only tests for the pure [advertiseFailureIsBenign] classifier used by the G2-C test server's
 * `AdvertiseCallback.onStartFailure`.
 *
 * Pins the teardown correction: `ADVERTISE_FAILED_ALREADY_STARTED` is always benign (so it is never
 * surfaced as a `server_failure`, including when it races with `stop()` during teardown), while every
 * genuine advertising error code still classifies as a real failure. No Android stack is required:
 * the error codes are compile-time `static final int` constants.
 */
class AdvertiseFailureTest {

    @Test
    fun `already started is benign`() {
        assertTrue(
            "ALREADY_STARTED must never be reported as a genuine failure",
            advertiseFailureIsBenign(AdvertiseCallback.ADVERTISE_FAILED_ALREADY_STARTED),
        )
    }

    @Test
    fun `genuine advertise failures are not benign`() {
        for (code in listOf(
            AdvertiseCallback.ADVERTISE_FAILED_DATA_TOO_LARGE,
            AdvertiseCallback.ADVERTISE_FAILED_TOO_MANY_ADVERTISERS,
            AdvertiseCallback.ADVERTISE_FAILED_INTERNAL_ERROR,
            AdvertiseCallback.ADVERTISE_FAILED_FEATURE_UNSUPPORTED,
        )) {
            assertFalse("error code $code must remain a real failure", advertiseFailureIsBenign(code))
        }
    }

    @Test
    fun `unknown error codes are not benign`() {
        for (code in listOf(0, 6, 42, -1)) {
            assertFalse("unrecognised error code $code must remain a real failure", advertiseFailureIsBenign(code))
        }
    }
}
