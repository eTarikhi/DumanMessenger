package com.example.duman_messenger

/**
 * Pure, Android-free decision model for the G2-C client MTU-negotiation write gate.
 *
 * The gate exists because a first write issued while an ATT MTU change is still in flight
 * (MTU request accepted, `onMtuChanged` not yet delivered) was observed to be silently dropped
 * by the local stack: `writeCharacteristic` returned true but `onCharacteristicWrite` never
 * fired and the peer received nothing. Deferring the first write until negotiation resolves
 * removed that failure.
 *
 * [G2cGattLink] owns the real timers, GATT calls, synchronization and diagnostics; this object
 * only decides the next state and which side effect the caller must perform, so the transitions
 * are unit-testable without a Bluetooth stack. No payload, address or identity data is modelled.
 *
 * The single source of truth for "may the first write proceed?" is [MtuGateState.Ready].
 */
internal sealed class MtuGateState {
    /** No accepted negotiation is in flight and the first write has not been gated yet. */
    object Idle : MtuGateState()

    /** `requestMtu` was accepted; the `onMtuChanged` callback is awaited. Writes must be deferred. */
    object Negotiating : MtuGateState()

    /**
     * Negotiation resolved and the first write may proceed, fragmenting at [mtu].
     * [defaultFallback] is true only when the request was rejected synchronously (never dispatched,
     * so no MTU transition is in flight) and the safe ATT default is used; it is false for a real
     * successful `onMtuChanged` (including a smaller-than-requested MTU).
     */
    data class Ready(val mtu: Int, val defaultFallback: Boolean) : MtuGateState()

    /** Terminal: an accepted negotiation failed or timed out. No write may proceed. */
    data class Failed(val code: String) : MtuGateState()

    val isReady: Boolean get() = this is Ready
}

/** Events fed to [decideMtuGate]. Field types are primitives only. */
internal sealed class MtuGateEvent {
    /** `BluetoothGatt.requestMtu` return value. `accepted == false` means it was not dispatched. */
    data class RequestResult(val accepted: Boolean) : MtuGateEvent()

    /**
     * `onMtuChanged` callback. [success] is `status == GATT_SUCCESS`; [mtu] is the reported value.
     * A success below the ATT default (23) is treated as an invalid response, not a usable MTU.
     */
    data class Callback(val success: Boolean, val mtu: Int) : MtuGateEvent()

    /** The bounded negotiation deadline elapsed with no successful callback. */
    object Timeout : MtuGateEvent()
}

/** Side effects the caller must perform for a transition. The model performs none itself. */
internal sealed class MtuGateAction {
    object None : MtuGateAction()
    object ArmTimeout : MtuGateAction()

    /** A real successful negotiation: apply [mtu] and release any pending frame once. */
    data class ReleasePending(val mtu: Int) : MtuGateAction()

    /**
     * The request was rejected synchronously: no MTU transition is in flight, so fragmenting at
     * the ATT default [mtu] is safe. This is a fallback for a *never-accepted* request only.
     */
    data class ProceedDefault(val mtu: Int) : MtuGateAction()

    /**
     * Fail the link with [code]. Used when an accepted negotiation fails or times out. The caller
     * also cancels the negotiation timer on every exit from Negotiating, so this action only needs
     * to drive the terminal failure.
     */
    data class Fail(val code: String) : MtuGateAction()
}

/** Result of one [decideMtuGate] step: the next state plus the action the caller must run. */
internal class MtuGateTransition(val state: MtuGateState, val action: MtuGateAction)

/**
 * Decide the next gate state and required action for [event] given [state].
 *
 * Guarantees:
 * - A terminal state ([MtuGateState.Failed]) never transitions out; a later callback is ignored and
 *   its timeout is cancelled so it cannot fire after the link is already being torn down.
 * - Only [MtuGateState.Ready] permits the first write.
 * - A synchronous request rejection (never dispatched) falls back to [DEFAULT_MTU]; an accepted
 *   negotiation that then fails or times out NEVER falls back — it fails with a distinct code so
 *   the two conditions are never conflated and no MTU-23 write is attempted mid-transition.
 */
internal fun decideMtuGate(state: MtuGateState, event: MtuGateEvent): MtuGateTransition = when (event) {
    is MtuGateEvent.RequestResult -> when (state) {
        MtuGateState.Idle ->
            if (event.accepted) MtuGateTransition(MtuGateState.Negotiating, MtuGateAction.ArmTimeout)
            else MtuGateTransition(MtuGateState.Ready(DEFAULT_MTU, defaultFallback = true), MtuGateAction.ProceedDefault(DEFAULT_MTU))
        else -> MtuGateTransition(state, MtuGateAction.None) // duplicate / out-of-order: no effect
    }
    is MtuGateEvent.Callback -> when (state) {
        MtuGateState.Negotiating ->
            if (event.success && event.mtu >= DEFAULT_MTU) {
                val mtu = event.mtu.coerceAtMost(MAX_MTU)
                MtuGateTransition(MtuGateState.Ready(mtu, defaultFallback = false), MtuGateAction.ReleasePending(mtu))
            } else {
                MtuGateTransition(MtuGateState.Failed(MTU_NEGOTIATION_FAILED), MtuGateAction.Fail(MTU_NEGOTIATION_FAILED))
            }
        else -> MtuGateTransition(state, MtuGateAction.None) // Idle / already Ready / Failed: ignore stale callback
    }
    MtuGateEvent.Timeout -> when (state) {
        MtuGateState.Negotiating -> MtuGateTransition(MtuGateState.Failed(MTU_NEGOTIATION_TIMEOUT), MtuGateAction.Fail(MTU_NEGOTIATION_TIMEOUT))
        else -> MtuGateTransition(state, MtuGateAction.None) // success/terminal already resolved: a stale timer must not fail
    }
}

private const val DEFAULT_MTU = 23
private const val MAX_MTU = 517
private const val MTU_NEGOTIATION_TIMEOUT = "mtu_negotiation_timeout"
private const val MTU_NEGOTIATION_FAILED = "mtu_negotiation_failed"
