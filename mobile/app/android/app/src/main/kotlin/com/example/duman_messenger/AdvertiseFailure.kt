package com.example.duman_messenger

import android.bluetooth.le.AdvertiseCallback

/**
 * Pure, Android-free classification of an `AdvertiseCallback.onStartFailure` error code for the
 * G2-C test server role.
 *
 * `ADVERTISE_FAILED_ALREADY_STARTED` (value 3) is never a genuine failure: it means the *same*
 * advertiser callback is still registered, i.e. the stack is already advertising for us. During
 * normal operation the server must keep running; during teardown the server is already stopping,
 * so reporting it as a `server_failure` is misleading noise. It was observed as
 * `server_failure:advertising_failed_3` when a post-disconnect re-advertise (resetPeer ->
 * startAdvertising) raced with `stop()` nulling `server`, so the previous `server != null`-guarded
 * benign branch was bypassed and the code fell through to `fail(...)`.
 *
 * Every other error code is a real advertising failure that must still tear the test server down;
 * genuine failures are never suppressed and error reporting is not weakened.
 *
 * [AdvertiseCallback.ADVERTISE_FAILED_ALREADY_STARTED] is a compile-time `static final int`, so this
 * file carries no runtime Android dependency and is unit-testable on the JVM without a stack.
 */
internal fun advertiseFailureIsBenign(errorCode: Int): Boolean =
    errorCode == AdvertiseCallback.ADVERTISE_FAILED_ALREADY_STARTED
