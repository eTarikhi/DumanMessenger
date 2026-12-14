package com.example.duman_messenger

/**
 * Pure, Android-free decision helpers for the G2-C test server role.
 *
 * [G2cGattServer] owns the real GATT/advertiser handles, timers, synchronization and diagnostics.
 * These functions isolate the non-trivial *decisions* the server callbacks make so they are unit-
 * testable on the JVM without a Bluetooth stack, a Handler, or physical devices. They model no
 * payload, address, or identity data.
 *
 * They back the thread-safety hardening: [isCurrentGeneration] rejects callbacks and timers that
 * belong to an earlier server/advertiser generation (the server has no per-callback instance token
 * the way the client compares `gatt` identity), while [decidePeerAdmission] and
 * [decideNotificationDispatch] capture the connection and notification-completion ordering rules.
 */

/**
 * True only when a callback/timer captured [callbackGeneration] equal to the server's
 * [currentGeneration]. A server/advertiser callback registered under an earlier generation is stale
 * after [G2cGattServer.start] or [G2cGattServer.stop] bumps the generation and must not mutate the
 * current connection's state.
 */
internal fun isCurrentGeneration(callbackGeneration: Long, currentGeneration: Long): Boolean =
    callbackGeneration == currentGeneration

/** Decision for a connected-state callback on the G2-C test server (one accepted peer at a time). */
internal sealed class PeerAdmission {
    /** The connecting device is the already-accepted peer: ignore the duplicate callback. */
    object IgnoreDuplicate : PeerAdmission()

    /** Another peer is still connected (or its state is unknown/withheld): reject the newcomer. */
    object RejectNewPeer : PeerAdmission()

    /** A stale reference to a previous peer remains but it is really gone: clear it, then accept. */
    object ClearStaleAndAccept : PeerAdmission()

    /** No peer is recorded: accept the connecting device. */
    object Accept : PeerAdmission()
}

/**
 * Decide how to handle a connected callback.
 *
 * @param sameAsExisting the connecting device equals the currently recorded peer.
 * @param hasExisting a different peer is already recorded.
 * @param existingConnected the recorded peer's live profile state: `true` connected, `false` gone,
 *        `null` unknown/withheld. A non-`false` (connected or unknown) existing peer blocks a new
 *        connection; only a confirmed-gone (`false`) stale reference is cleared and replaced.
 */
internal fun decidePeerAdmission(
    sameAsExisting: Boolean,
    hasExisting: Boolean,
    existingConnected: Boolean?,
): PeerAdmission = when {
    sameAsExisting -> PeerAdmission.IgnoreDuplicate
    hasExisting -> if (existingConnected != false) PeerAdmission.RejectNewPeer
        else PeerAdmission.ClearStaleAndAccept
    else -> PeerAdmission.Accept
}

/** Disposition of an `onNotificationSent` completion for the current outbound fragment queue. */
internal sealed class NotificationDispatch {
    /** The completion does not match the in-flight fragment; report [reason] and take no action. */
    data class Stale(val reason: String) : NotificationDispatch()

    /** The completion is for the current fragment but reports a non-success status. */
    object Error : NotificationDispatch()

    /** The completion advanced the current fragment successfully; continue the queue. */
    object Continue : NotificationDispatch()
}

/**
 * Decide the notification-completion disposition.
 *
 * @param peerMatches the completing device equals the accepted peer.
 * @param outboundActive an outbound fragment queue is live.
 * @param pending the fragment index whose notification is outstanding, or `null` if none.
 * @param index the next fragment index (already advanced past [pending] by the sender).
 * @param success the notification status was `GATT_SUCCESS`.
 *
 * The stale ladder is evaluated in order, exactly as the server callback does: peer mismatch, then
 * no outbound queue, then no pending index, then a pending/index mismatch. Only a matching,
 * in-order completion is classified [Continue] (success) or [Error] (non-success).
 */
internal fun decideNotificationDispatch(
    peerMatches: Boolean,
    outboundActive: Boolean,
    pending: Int?,
    index: Int,
    success: Boolean,
): NotificationDispatch {
    val staleReason = when {
        !peerMatches -> "peer_mismatch"
        !outboundActive -> "no_outbound"
        pending == null -> "no_pending"
        pending != index - 1 -> "index_mismatch"
        else -> null
    }
    if (staleReason != null) return NotificationDispatch.Stale(staleReason)
    return if (success) NotificationDispatch.Continue else NotificationDispatch.Error
}
