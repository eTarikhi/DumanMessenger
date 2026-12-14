package com.example.duman_messenger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM-only tests for the pure [ServerBleDecisions] helpers backing the G2-C server hardening.
 *
 * These lock the stale-generation rejection rule, the peer-admission ordering, and the
 * notification-completion dispatch that the server callbacks rely on. No Android class, Handler,
 * GATT handle, advertiser, or payload is involved. The concurrency/threading guarantees themselves
 * are structural (a single monitor over all shared state) and are exercised by the physical
 * two-device run, not by these unit tests — the server cannot be instantiated on the JVM because its
 * constructor builds a main-looper Handler.
 */
class ServerBleDecisionsTest {

    // Generation staleness (lifecycle: stop/close/reset/reconnect; late/stale callbacks).
    @Test
    fun `callback generation matches only the current generation`() {
        assertTrue(isCurrentGeneration(3L, 3L))
        assertFalse("a callback from an older generation is stale", isCurrentGeneration(2L, 3L))
        assertFalse("a callback from a newer generation is not ours", isCurrentGeneration(4L, 3L))
        assertFalse(isCurrentGeneration(0L, 1L))
    }

    @Test
    fun `generation equality is the sole staleness criterion`() {
        for (gen in 0L..6L) assertTrue(isCurrentGeneration(gen, gen))
    }

    // Peer admission (disconnect/reconnect, duplicate connected callbacks, stale references).
    @Test
    fun `duplicate connected callback for the accepted peer is ignored`() {
        assertSame(PeerAdmission.IgnoreDuplicate, decidePeerAdmission(sameAsExisting = true, hasExisting = true, existingConnected = true))
        assertSame(PeerAdmission.IgnoreDuplicate, decidePeerAdmission(sameAsExisting = true, hasExisting = true, existingConnected = null))
    }

    @Test
    fun `new peer is rejected while the existing peer is connected or unknown`() {
        assertSame(PeerAdmission.RejectNewPeer, decidePeerAdmission(sameAsExisting = false, hasExisting = true, existingConnected = true))
        assertSame(PeerAdmission.RejectNewPeer, decidePeerAdmission(sameAsExisting = false, hasExisting = true, existingConnected = null))
    }

    @Test
    fun `confirmed-gone existing peer is cleared then the new peer accepted`() {
        assertSame(PeerAdmission.ClearStaleAndAccept, decidePeerAdmission(sameAsExisting = false, hasExisting = true, existingConnected = false))
    }

    @Test
    fun `first peer with no existing record is accepted`() {
        assertSame(PeerAdmission.Accept, decidePeerAdmission(sameAsExisting = false, hasExisting = false, existingConnected = null))
    }

    // Notification dispatch ordering (item 11) and stale/duplicate handling (item 9).
    @Test
    fun `in-order successful notification completion continues the queue`() {
        // pending 0, index advanced to 1, success.
        assertSame(
            NotificationDispatch.Continue,
            decideNotificationDispatch(peerMatches = true, outboundActive = true, pending = 0, index = 1, success = true),
        )
    }

    @Test
    fun `in-order completion with failure status is an error`() {
        assertSame(
            NotificationDispatch.Error,
            decideNotificationDispatch(peerMatches = true, outboundActive = true, pending = 2, index = 3, success = false),
        )
    }

    @Test
    fun `peer mismatch is stale regardless of queue state`() {
        assertEquals(
            NotificationDispatch.Stale("peer_mismatch"),
            decideNotificationDispatch(peerMatches = false, outboundActive = true, pending = 0, index = 1, success = true),
        )
    }

    @Test
    fun `no outbound queue is stale`() {
        assertEquals(
            NotificationDispatch.Stale("no_outbound"),
            decideNotificationDispatch(peerMatches = true, outboundActive = false, pending = null, index = 0, success = true),
        )
    }

    @Test
    fun `missing pending index is stale`() {
        assertEquals(
            NotificationDispatch.Stale("no_pending"),
            decideNotificationDispatch(peerMatches = true, outboundActive = true, pending = null, index = 1, success = true),
        )
    }

    @Test
    fun `out-of-order completion index is stale`() {
        // A duplicate/late completion whose pending index is not the one before the current index.
        assertEquals(
            NotificationDispatch.Stale("index_mismatch"),
            decideNotificationDispatch(peerMatches = true, outboundActive = true, pending = 0, index = 2, success = true),
        )
        assertEquals(
            NotificationDispatch.Stale("index_mismatch"),
            decideNotificationDispatch(peerMatches = true, outboundActive = true, pending = 1, index = 1, success = true),
        )
    }

    @Test
    fun `stale ladder precedence is peer then outbound then pending then index`() {
        // peer mismatch wins over every other stale condition.
        assertEquals(
            NotificationDispatch.Stale("peer_mismatch"),
            decideNotificationDispatch(peerMatches = false, outboundActive = false, pending = null, index = 9, success = false),
        )
        // with a matching peer, no-outbound wins over no-pending / index mismatch.
        assertEquals(
            NotificationDispatch.Stale("no_outbound"),
            decideNotificationDispatch(peerMatches = true, outboundActive = false, pending = 5, index = 5, success = true),
        )
        // with an active queue, no-pending wins over index mismatch.
        assertEquals(
            NotificationDispatch.Stale("no_pending"),
            decideNotificationDispatch(peerMatches = true, outboundActive = true, pending = null, index = 5, success = true),
        )
    }
}
