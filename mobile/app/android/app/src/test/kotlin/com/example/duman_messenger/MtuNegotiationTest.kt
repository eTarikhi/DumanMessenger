package com.example.duman_messenger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM-only tests for the pure [decideMtuGate] write-gate decision model.
 *
 * The model is the single source of truth for whether the first outbound write may proceed and
 * which side effect the caller must run. These tests pin the state transitions and actions for the
 * negotiation outcomes the production gate must distinguish; no Android class, timer, GATT handle,
 * or payload is involved. Link-layer behaviors that need a real GATT (fragment progression, timer
 * scheduling, pending-frame storage) are covered by the device instrumented test and code audit.
 */
class MtuNegotiationTest {

    // Case 1 — request accepted then a successful callback releases the deferred frame exactly once.
    @Test
    fun `accepted negotiation arms a timeout then a success releases pending once`() {
        val armed = decideMtuGate(MtuGateState.Idle, MtuGateEvent.RequestResult(accepted = true))
        assertSame(MtuGateState.Negotiating, armed.state)
        assertSame(MtuGateAction.ArmTimeout, armed.action)

        val released = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.Callback(success = true, mtu = 247))
        assertEquals(MtuGateState.Ready(247, defaultFallback = false), released.state)
        assertEquals(MtuGateAction.ReleasePending(247), released.action)
    }

    // Case 2 — a successful callback while Ready must not release a second write.
    @Test
    fun `duplicate success callback after ready does not release again`() {
        val ready = MtuGateState.Ready(247, defaultFallback = false)
        val again = decideMtuGate(ready, MtuGateEvent.Callback(success = true, mtu = 247))
        assertEquals(ready, again.state)
        assertSame(MtuGateAction.None, again.action)
    }

    // Case 3 — callback arriving before any frame is queued still opens the gate (release is a no-op).
    @Test
    fun `callback before first queue opens the gate`() {
        val t = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.Callback(success = true, mtu = 247))
        assertTrue(t.state.isReady)
        assertEquals(MtuGateAction.ReleasePending(247), t.action)
    }

    // Case 5 — a synchronously rejected request (never dispatched) falls back to the safe default MTU.
    @Test
    fun `synchronous request rejection falls back to default MTU`() {
        val t = decideMtuGate(MtuGateState.Idle, MtuGateEvent.RequestResult(accepted = false))
        assertEquals(MtuGateState.Ready(23, defaultFallback = true), t.state)
        assertEquals(MtuGateAction.ProceedDefault(23), t.action)
        assertTrue("a fallback must still permit the first write", t.state.isReady)
    }

    // Case 6 — an accepted negotiation whose callback reports failure is a distinct bounded failure.
    @Test
    fun `callback failure is a distinct non-timeout failure`() {
        val t = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.Callback(success = false, mtu = 247))
        assertEquals(MtuGateState.Failed("mtu_negotiation_failed"), t.state)
        assertEquals(MtuGateAction.Fail("mtu_negotiation_failed"), t.action)
        assertTrue("a failed gate must not permit a write", !t.state.isReady)
    }

    // Case 7 — the bounded deadline elapsing with no callback fails with the timeout code.
    @Test
    fun `negotiation timeout fails with the timeout code`() {
        val t = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.Timeout)
        assertEquals(MtuGateState.Failed("mtu_negotiation_timeout"), t.state)
        assertEquals(MtuGateAction.Fail("mtu_negotiation_timeout"), t.action)
        assertTrue(!t.state.isReady)
    }

    // Case 8 — after a terminal transition (disconnect/close/fail), a stale timer cannot re-fail.
    @Test
    fun `stale timeout after a terminal state is ignored`() {
        val failed = MtuGateState.Failed("mtu_negotiation_failed")
        val t = decideMtuGate(failed, MtuGateEvent.Timeout)
        assertEquals(failed, t.state)
        assertSame(MtuGateAction.None, t.action)
    }

    // Case 9 — a stale callback from a previous connection (gate reset to Idle on connect) is ignored.
    @Test
    fun `stale callback in idle after reconnect is ignored`() {
        val t = decideMtuGate(MtuGateState.Idle, MtuGateEvent.Callback(success = true, mtu = 247))
        assertSame(MtuGateState.Idle, t.state)
        assertSame(MtuGateAction.None, t.action)
    }

    // Case 10 — a smaller-than-requested MTU is used as-is; an oversize value is clamped to 517.
    @Test
    fun `smaller negotiated MTU is used and oversize is clamped`() {
        val smaller = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.Callback(success = true, mtu = 100))
        assertEquals(MtuGateState.Ready(100, defaultFallback = false), smaller.state)
        assertEquals(MtuGateAction.ReleasePending(100), smaller.action)

        val clamped = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.Callback(success = true, mtu = 600))
        assertEquals(MtuGateState.Ready(517, defaultFallback = false), clamped.state)
        assertEquals(MtuGateAction.ReleasePending(517), clamped.action)
    }

    // A success below the ATT default (23) is an invalid response, not a usable MTU.
    @Test
    fun `success with an invalid MTU below the default fails`() {
        val t = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.Callback(success = true, mtu = 20))
        assertEquals(MtuGateState.Failed("mtu_negotiation_failed"), t.state)
        assertEquals(MtuGateAction.Fail("mtu_negotiation_failed"), t.action)
    }

    // Case 11 (model portion) — a duplicate request while Negotiating does not arm a second timer.
    @Test
    fun `duplicate request result while negotiating does not re-arm`() {
        val t = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.RequestResult(accepted = true))
        assertSame(MtuGateState.Negotiating, t.state)
        assertSame(MtuGateAction.None, t.action)
    }

    // Case 12 (model portion) — the gate stays Ready across further callbacks (stable writability).
    @Test
    fun `ready state is stable across stale events`() {
        val ready = MtuGateState.Ready(247, defaultFallback = false)
        for (event in listOf(
            MtuGateEvent.Callback(success = true, mtu = 247),
            MtuGateEvent.Callback(success = false, mtu = 247),
            MtuGateEvent.RequestResult(accepted = true),
            MtuGateEvent.Timeout,
        )) {
            val t = decideMtuGate(ready, event)
            assertEquals(ready, t.state)
            assertSame(MtuGateAction.None, t.action)
        }
    }

    // A terminal Failed state never transitions back to a writable state.
    @Test
    fun `failed state is terminal`() {
        val failed = MtuGateState.Failed("mtu_negotiation_timeout")
        for (event in listOf(
            MtuGateEvent.Callback(success = true, mtu = 247),
            MtuGateEvent.RequestResult(accepted = true),
            MtuGateEvent.Timeout,
        )) {
            val t = decideMtuGate(failed, event)
            assertEquals(failed, t.state)
            assertSame(MtuGateAction.None, t.action)
            assertTrue(!t.state.isReady)
        }
    }

    // The fallback path and the success path are distinguishable and both permit a write.
    @Test
    fun `default fallback and successful negotiation are distinguishable but both writable`() {
        val fallback = decideMtuGate(MtuGateState.Idle, MtuGateEvent.RequestResult(accepted = false)).state as MtuGateState.Ready
        val success = decideMtuGate(MtuGateState.Negotiating, MtuGateEvent.Callback(success = true, mtu = 247)).state as MtuGateState.Ready
        assertTrue(fallback.defaultFallback)
        assertTrue(!success.defaultFallback)
        assertNotEquals(fallback, success)
    }
}
