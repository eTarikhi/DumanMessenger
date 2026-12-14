package com.example.duman_messenger

import android.Manifest
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.util.concurrent.atomic.AtomicBoolean

/**
 * G2-C TEST-ONLY client-side GATT lifecycle. Connected is explicitly unauthenticated.
 * This class does not send payloads and does not establish a cryptographic session.
 */
internal class G2cGattLink(
    context: Context,
    private val onState: (G2cLinkSnapshot) -> Unit,
    private val onMessage: (G2cGattProtocol.Frame) -> Unit = {},
    /** Bounded, privacy-safe transport diagnostics: no addresses, keys, or payloads. */
    private val onEvent: (String, String?) -> Unit = { _, _ -> },
) {
    companion object {
        private const val CONNECT_TIMEOUT_MS = 15_000L
        private const val DISCOVERY_TIMEOUT_MS = 10_000L
        private const val TRANSPORT_TIMEOUT_MS = 15_000L
        // MTU-race experiment: a bounded MTU-negotiation timeout, deliberately distinct from the
        // 15 s transport-write timeout so the two failures are never conflated.
        private const val MTU_NEGOTIATION_TIMEOUT_MS = 10_000L
    }

    private val appContext = context.applicationContext
    private val handler = Handler(Looper.getMainLooper())
    private val closed = AtomicBoolean(false)
    private var gatt: BluetoothGatt? = null
    @Volatile private var snapshot = G2cLinkSnapshot()
    private var timeout: Runnable? = null
    private var negotiatedMtu = 23
    private var outbound: List<ByteArray>? = null
    private var outboundIndex = 0
    private var nextMessageId = 1

    /**
     * Increment I-1a semantics: the message id of the **last outbound operation attempted since
     * the most recent [connect]**, or `null` before the first operation. Assigned by [sendFrame] /
     * [releasePendingForMtu] from the same id passed to fragmentation, before any event for that
     * operation; deliberately NOT cleared when the outbound queue retires (completion, failure,
     * timeout, disconnect, close), so a late `onCharacteristicWrite` on the SAME connection still
     * reports the id of the operation it belongs to.
     *
     * Increment 9: [writeOwner] records which GATT instance this id belongs to. A callback whose
     * `gatt` is not [writeOwner] belongs to a different (older) connection; because Android gives no
     * per-write operation token, its diagnostic events report `msg=stale` instead of this (possibly
     * newer) id, so a cross-reconnect callback can never be falsely attributed to the current
     * operation. `null` renders as `msg=none`.
     */
    private var outboundMessageId: Int? = null
    /** The GATT instance whose last-attempted outbound operation owns [outboundMessageId]. */
    private var writeOwner: BluetoothGatt? = null
    private var serviceDiscoveryHandled = false
    private var descriptorWritePending = false
    private var pendingWriteIndex: Int? = null
    // MTU write gate. [mtuGate] is the single source of truth for "may the first write proceed?"
    // (see [decideMtuGate]); it replaces a bare ready flag so every negotiation outcome — accepted,
    // synchronously rejected, callback success/failure, timeout — is an explicit, distinguishable
    // state. [mtuPending] holds one frame (type, payload) queued while the gate is not yet Ready.
    // [mtuTimeout] is a timer independent of [timeout] so a pending write's transport timeout can
    // never clobber the MTU-negotiation deadline (and vice versa). All three are reset on every
    // connect() so a stale pending frame or timer can never be released across a reconnect.
    private var mtuGate: MtuGateState = MtuGateState.Idle
    private var mtuPending: Pair<Int, ByteArray>? = null
    private var mtuTimeout: Runnable? = null
    private val reassembler = G2cFragmentReassembler(
        onComplete = { message ->
            try { onMessage(G2cGattProtocol.decode(message)) }
            catch (_: IllegalArgumentException) { fail("protocol_error") }
        },
        onError = { code -> fail(code) },
    )

    fun snapshot(): G2cLinkSnapshot = snapshot

    /** Device-local monotonic diagnostic detail; `t=` is milliseconds since device boot. */
    private fun diag(vararg fields: Pair<String, Any?>): String =
        G2cDiagnostics.detail(SystemClock.elapsedRealtime(), *fields)

    val isTransportBusy: Boolean get() = outbound != null

    /**
     * Increment 9: message-id attribution. The retained [outboundMessageId] is reported ONLY for a
     * callback whose `callbackGatt` is the connection instance that owns it ([writeOwner]). A
     * callback from a different/older connection reports `stale` so it is never falsely attributed
     * to the current operation; a matching owner with no id yet reports `none`. Android's
     * `onCharacteristicWrite` carries no application operation token, so per-write correlation is
     * exact only within one connection (single in-flight) — across connections we degrade to `stale`.
     */
    private fun msgField(callbackGatt: BluetoothGatt?): String {
        val owner = writeOwner
        return attributeWriteMessageId(
            callbackIsOwner = callbackGatt === owner,
            ownerPresent = owner != null,
            messageId = outboundMessageId,
        )
    }

    /**
     * Increment I-1: shared correlation fields for write-path diagnostic events. Appends
     * `queued`, `index` and `msg` (the last attempted operation's message id, or `stale`/`none` per
     * [msgField]) for the connection identified by [callbackGatt]. All values are bounded integers
     * or short literals: no payload, address, or identity data.
     */
    private fun writeDiag(callbackGatt: BluetoothGatt?, vararg fields: Pair<String, Any?>): String {
        val queued = outbound?.size
        val index = if (queued == null || outboundIndex >= queued) "none" else outboundIndex
        return diag(
            *fields,
            "queued" to (queued?.toString() ?: "none"),
            "index" to index,
            "msg" to msgField(callbackGatt),
        )
    }

    /**
     * Increment I-1b: compact rendering of the same correlation values as [writeDiag]
     * (`q=`, `idx=`, `msg=` with identical `none`/`stale` semantics) for events whose full-label
     * detail exceeded the existing caps: `client_char_write_entry` (64-char UI ring) and
     * `client_timeout_fired` (96-char instrumentation/logcat event line). Formatting only:
     * no new state, no field value or meaning changes.
     */
    private fun queueDiag(callbackGatt: BluetoothGatt?, vararg fields: Pair<String, Any?>): String {
        val queued = outbound?.size
        val index = if (queued == null || outboundIndex >= queued) "none" else outboundIndex
        return diag(
            *fields,
            "q" to (queued?.toString() ?: "none"),
            "idx" to index,
            "msg" to msgField(callbackGatt),
        )
    }

    val isClosed: Boolean get() = closed.get()

    /**
     * Clears a stale ready state when Android reports the device is no longer connected to
     * the GATT profile. Unknown profile state is left untouched rather than guessed.
     */
    @Synchronized
    fun revalidate(): G2cLinkSnapshot {
        val active = gatt ?: return snapshot
        if (closed.get()) return snapshot
        if (snapshot.state != G2cLinkState.CONNECTED_UNAUTHENTICATED &&
            snapshot.state != G2cLinkState.SERVICE_READY
        ) return snapshot
        val state = connectionState(active.device) ?: return snapshot
        if (state == BluetoothProfile.STATE_CONNECTED) return snapshot
        onEvent("client_link_lost", diag("profile_state" to state))
        disconnectFromRemote()
        return snapshot
    }

    private fun connectionState(device: BluetoothDevice): Int? = try {
        (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)
            ?.getConnectionState(device, BluetoothProfile.GATT)
    } catch (_: SecurityException) {
        null
    } catch (_: RuntimeException) {
        null
    }

    @Synchronized
    fun connect(device: BluetoothDevice): Boolean {
        if (!hasConnectPermission()) {
            fail("permission_required")
            return false
        }
        if (gatt != null || snapshot.state !in setOf(G2cLinkState.DISCONNECTED, G2cLinkState.CONNECTION_FAILED, G2cLinkState.PERMISSION_DENIED, G2cLinkState.TIMED_OUT, G2cLinkState.PROTOCOL_ERROR)) {
            fail("operation_in_progress")
            return false
        }
        closed.set(false)
        serviceDiscoveryHandled = false
        descriptorWritePending = false
        pendingWriteIndex = null
        negotiatedMtu = 23
        mtuGate = MtuGateState.Idle
        mtuPending = null
        cancelMtuTimeout()
        reassembler.clear()
        outbound = null
        outboundIndex = 0
        outboundMessageId = null
        writeOwner = null
        onEvent("client_connect_attempt", diag())
        publish(G2cLinkSnapshot(G2cLinkState.CONNECTING))
        armTimeout(CONNECT_TIMEOUT_MS, "connection_timeout")
        try {
            // This overload exists on API 27; autoConnect=false avoids background connection scans.
            gatt = device.connectGatt(appContext, false, callback, BluetoothDevice.TRANSPORT_LE)
            if (gatt == null) {
                onEvent("client_connect_failed", diag("reason" to "gatt_unavailable"))
                fail("gatt_unavailable")
            }
        } catch (_: SecurityException) {
            fail("permission_required")
        } catch (_: RuntimeException) {
            fail("connection_failed")
        }
        return gatt != null
    }

    @Synchronized
    fun close() {
        if (closed.getAndSet(true)) return
        cancelTimeout()
        cancelMtuTimeout()
        reassembler.clear()
        outbound = null
        outboundIndex = 0
        pendingWriteIndex = null
        descriptorWritePending = false
        mtuPending = null
        val active = gatt
        gatt = null
        publish(G2cLinkSnapshot(G2cLinkState.DISCONNECTING))
        if (active != null && hasConnectPermission()) {
            try { active.disconnect() } catch (_: SecurityException) { /* cleanup continues */ }
            try { active.close() } catch (_: RuntimeException) { /* cleanup continues */ }
        } else {
            try { active?.close() } catch (_: RuntimeException) { /* cleanup continues */ }
        }
        publish(G2cLinkSnapshot(G2cLinkState.DISCONNECTED))
    }

    private val callback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            // Android delivers BluetoothGattCallback methods on an un-specified background (Binder)
            // thread when connectGatt is given no Handler — verified against the AOSP contract for the
            // connectGatt(context, autoConnect, callback, transport) overload used by connect()
            // (handler==null -> "callbacks will happen on an un-specified background thread"). Binder
            // threads are a pool, so callbacks may arrive concurrently on different threads. Every
            // callback therefore takes the same monitor as the @Synchronized mutators (sendFrame,
            // writeNextFragment, applyMtuGate, releasePendingForMtu, connect, close, revalidate),
            // giving one lock for all shared GATT/MTU/outbound/gate state: mutual exclusion between
            // concurrent callbacks and against caller threads, plus happens-before visibility.
            synchronized(this@G2cGattLink) {
                if (closed.get() || this@G2cGattLink.gatt !== gatt) return
                onEvent("client_connection_callback", diag("status" to status, "state" to newState))
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    fail("gatt_connection_error_$status")
                    return
                }
                when (newState) {
                    BluetoothProfile.STATE_CONNECTED -> {
                        if (snapshot.state != G2cLinkState.CONNECTING) return
                        // Connected is transport only: the service is not ready until discovery
                        // succeeds and the notifications descriptor write is acknowledged.
                        publish(G2cLinkSnapshot(G2cLinkState.CONNECTED_UNAUTHENTICATED))
                        onEvent("client_connected", diag())
                        armTimeout(DISCOVERY_TIMEOUT_MS, "service_discovery_timeout")
                        try {
                            if (!gatt.discoverServices()) {
                                onEvent("client_service_discovery_start_failed", diag())
                                fail("service_discovery_failed")
                            } else onEvent("client_service_discovery_started", diag())
                        } catch (_: SecurityException) {
                            fail("permission_required")
                        }
                    }
                    BluetoothProfile.STATE_DISCONNECTED -> disconnectFromRemote()
                }
            }
        }

        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            synchronized(this@G2cGattLink) {
                if (closed.get() || this@G2cGattLink.gatt !== gatt ||
                    snapshot.state != G2cLinkState.CONNECTED_UNAUTHENTICATED || serviceDiscoveryHandled
                ) return
                serviceDiscoveryHandled = true
                cancelTimeout()
                onEvent("client_service_discovery_result", diag("status" to status))
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    fail("service_discovery_failed")
                    return
                }
                val service = gatt.getService(G2cGattProtocol.SERVICE_UUID)
                val characteristic = service?.getCharacteristic(G2cGattProtocol.DATA_CHARACTERISTIC_UUID)
                val required = BluetoothGattCharacteristic.PROPERTY_WRITE or
                    BluetoothGattCharacteristic.PROPERTY_NOTIFY
                if (service == null) {
                    onEvent("client_service_missing", diag())
                    fail("g2c_service_mismatch")
                    return
                }
                if (characteristic == null) {
                    onEvent("client_characteristic_missing", diag())
                    fail("g2c_service_mismatch")
                    return
                }
                if (characteristic.properties and required != required) {
                    onEvent("client_characteristic_invalid", diag("properties" to characteristic.properties))
                    fail("g2c_service_mismatch")
                    return
                }
                onEvent("client_service_found", diag())
                val descriptor = characteristic.getDescriptor(G2cGattProtocol.CLIENT_CONFIGURATION_UUID)
                if (descriptor == null) {
                    onEvent("client_cccd_missing", diag())
                    fail("notification_setup_failed")
                    return
                }
                if (!gatt.setCharacteristicNotification(characteristic, true)) {
                    onEvent("client_cccd_local_enable_failed", diag())
                    fail("notification_setup_failed")
                    return
                }
                descriptor.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                armTimeout(DISCOVERY_TIMEOUT_MS, "notification_setup_timeout")
                descriptorWritePending = true
                try {
                    if (!gatt.writeDescriptor(descriptor)) {
                        descriptorWritePending = false
                        fail("notification_setup_failed")
                    }
                } catch (_: SecurityException) {
                    fail("permission_required")
                }
            }
        }
        override fun onDescriptorWrite(
            gatt: BluetoothGatt,
            descriptor: BluetoothGattDescriptor,
            status: Int,
        ) {
            synchronized(this@G2cGattLink) {
                if (closed.get() || this@G2cGattLink.gatt !== gatt ||
                    descriptor.uuid != G2cGattProtocol.CLIENT_CONFIGURATION_UUID || !descriptorWritePending
                ) return
                descriptorWritePending = false
                onEvent("client_cccd_write_result", diag("status" to status))
                if (status != BluetoothGatt.GATT_SUCCESS) fail("notification_setup_failed")
                else {
                    cancelTimeout()
                    publish(G2cLinkSnapshot(G2cLinkState.SERVICE_READY))
                    // The call site, argument and timing are unchanged; only the result feeds the gate.
                    // requestMtu() returning true means the request was DISPATCHED, not that negotiation
                    // succeeded — success arrives only via onMtuChanged, which is what opens the gate.
                    try {
                        val mtuAccepted = gatt.requestMtu(247)
                        onEvent("client_mtu_request", diag("ret" to mtuAccepted, "mtu" to 247))
                        applyMtuGate(MtuGateEvent.RequestResult(mtuAccepted))
                    } catch (_: SecurityException) {
                        onEvent("client_mtu_request", diag("ret" to "security_exception", "mtu" to 247))
                        fail("permission_required")
                    } catch (_: RuntimeException) {
                        // A non-security throw is an exceptional stack state; fail bounded rather than
                        // infer a usable MTU or silently write at the default.
                        onEvent("client_mtu_request", diag("ret" to "error", "mtu" to 247))
                        fail("mtu_request_failed")
                    }
                }
            }
        }

        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            synchronized(this@G2cGattLink) {
                // Callback presence (even before any state guard) is itself the diagnostic: an
                // absent line means the stack never delivered the MTU result.
                onEvent("client_mtu_changed", diag("status" to status, "mtu" to mtu))
                // Stale callback from a prior connection: never touch the current connection's state.
                if (closed.get() || this@G2cGattLink.gatt !== gatt) return
                // Success opens the gate and releases the deferred frame once; a non-success status or
                // an invalid MTU is a distinct bounded failure (mtu_negotiation_failed), never a silent
                // MTU-23 write. A duplicate callback finds the gate no longer Negotiating and is ignored.
                applyMtuGate(MtuGateEvent.Callback(status == BluetoothGatt.GATT_SUCCESS, mtu))
            }
        }

        override fun onCharacteristicChanged(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
            synchronized(this@G2cGattLink) {
                if (closed.get() || this@G2cGattLink.gatt !== gatt || snapshot.state != G2cLinkState.SERVICE_READY ||
                    characteristic.uuid != G2cGattProtocol.DATA_CHARACTERISTIC_UUID) return
                val value = characteristic.value?.copyOf() ?: run { fail("protocol_error"); return }
                reassembler.accept(value, negotiatedMtu)
            }
        }

        override fun onCharacteristicWrite(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            status: Int,
        ) {
            synchronized(this@G2cGattLink) {
                // Entry is logged BEFORE any guard: callback-not-observed is now distinguishable
                // from stale callback (wrong instance/uuid/index) and from callback-with-error.
                // I-1b: compact labels (st/pen/cls + q/idx/msg) keep the full `t=` inside the
                // 64-char UI ring for realistic values; worst-case length is 63.
                onEvent(
                    "client_char_write_entry",
                    queueDiag(
                        gatt,
                        "st" to status,
                        "pen" to (pendingWriteIndex?.toString() ?: "none"),
                        "cls" to closed.get(),
                    ),
                )
                val staleReason = when {
                    closed.get() -> "closed"
                    this@G2cGattLink.gatt !== gatt -> "not_our_gatt"
                    characteristic.uuid != G2cGattProtocol.DATA_CHARACTERISTIC_UUID -> "wrong_characteristic"
                    pendingWriteIndex != outboundIndex -> "index_mismatch"
                    outbound == null -> "no_outbound"
                    else -> null
                }
                if (staleReason != null) {
                    onEvent("client_char_write_stale", writeDiag(gatt, "reason" to staleReason))
                    return
                }
                pendingWriteIndex = null
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    onEvent("client_char_write_error", writeDiag(gatt, "status" to status))
                    outbound = null; fail("gatt_write_failed"); return
                }
                outboundIndex++
                onEvent("client_char_write_ok", writeDiag(gatt, "status" to status, "next" to outboundIndex))
                if (outboundIndex < (outbound?.size ?: 0)) armTimeout(TRANSPORT_TIMEOUT_MS, "transport_write_timeout")
                writeNextFragment()
            }
        }
    }

    @Synchronized
    fun sendFrame(type: Int, payload: ByteArray): Boolean {
        if (closed.get() || snapshot.state != G2cLinkState.SERVICE_READY || outbound != null || mtuPending != null) return false
        val frame = try { G2cGattProtocol.encode(type, payload) }
        catch (_: IllegalArgumentException) { return false }
        // MTU write gate: until the gate reaches Ready (successful negotiation, or a safe default
        // fallback for a synchronously-rejected request), hold this frame as a single pending
        // operation instead of fragmenting and writing at the default MTU. This returns true (the
        // frame is accepted); the first writeCharacteristic is deferred to releasePendingForMtu()
        // and fragmented with the resolved MTU. No MTU-23 write after an accepted negotiation fails.
        if (!mtuGate.isReady) {
            mtuPending = type to payload
            onEvent("client_write_deferred_mtu", diag())
            return true
        }
        return try {
            outbound = G2cFragmentation.split(frame, negotiatedMtu, nextMessageId)
            // I-1: record the id this frame was actually fragmented under before advancing
            // the counter, so every event for this operation reports the same stable value.
            outboundMessageId = nextMessageId
            writeOwner = gatt
            nextMessageId = (nextMessageId + 1) and 0xffff
            outboundIndex = 0
            armTimeout(TRANSPORT_TIMEOUT_MS, "transport_write_timeout")
            writeNextFragment()
        } catch (_: IllegalArgumentException) { outbound = null; false }
    }

    @Synchronized
    private fun writeNextFragment(): Boolean {
        val fragments = outbound ?: return true
        if (outboundIndex >= fragments.size) {
            outbound = null
            outboundIndex = 0
            cancelTimeout()
            return true
        }
        val active = gatt ?: run {
            onEvent("client_write_prepare_failed", writeDiag(gatt, "reason" to "gatt_null"))
            return false
        }
        val characteristic = active.getService(G2cGattProtocol.SERVICE_UUID)
            ?.getCharacteristic(G2cGattProtocol.DATA_CHARACTERISTIC_UUID) ?: run {
            onEvent("client_write_prepare_failed", writeDiag(active, "reason" to "characteristic_null"))
            return false
        }
        characteristic.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        characteristic.value = fragments[outboundIndex]
        pendingWriteIndex = outboundIndex
        // I-1 (P1): explicit invocation event, logged immediately before the API call so its
        // (index, msg) pair always describes the fragment actually attempted. Bounded, non-
        // sensitive fields only: queue position, queue depth, negotiated MTU, ATT value length,
        // message id. No payload, address, or identity data.
        onEvent(
            "client_write_call",
            writeDiag(
                active,
                "mtu" to negotiatedMtu,
                "len" to fragments[outboundIndex].size,
            ),
        )
        val accepted = try {
            active.writeCharacteristic(characteristic)
        } catch (_: SecurityException) {
            onEvent("client_write_return", writeDiag(active, "ret" to "security_exception"))
            pendingWriteIndex = null; outbound = null
            fail("permission_required"); return false
        }
        onEvent("client_write_return", writeDiag(active, "ret" to accepted))
        if (!accepted) {
            pendingWriteIndex = null
            outbound = null
            fail("gatt_write_failed")
            return false
        }
        return true
    }

    private fun armTimeout(delay: Long, code: String) {
        cancelTimeout()
        // Capture the connection this deadline belongs to; a stale timeout from an earlier connection
        // reports msg=stale rather than attributing a newer operation's id.
        val owner = gatt
        timeout = Runnable {
            synchronized(this@G2cGattLink) {
                // Runs on the main-looper handler, but must still take the same monitor as the callbacks
                // and @Synchronized mutators so a timeout never observes or mutates shared state concurrently.
                // Increment 9: a timeout armed for an earlier connection must never fail a newer one.
                // connect()/fail()/disconnectFromRemote()/completion already cancel it, but a task that
                // was already dispatched is skipped here if the connection instance has since changed.
                // (owner == null covers the pre-assignment connection_timeout, which must still fire.)
                if (owner != null && this.gatt !== owner) return@synchronized
                // The pending operation identity is the `code` that armed the timeout; the
                // write-queue fields are only meaningful for transport_write_timeout.
                // I-1b: compact q/idx labels keep the full `t=` inside the 96-char logcat event
                // line (worst case 93) and, for realistic values, inside the 64-char UI ring.
                onEvent(
                    "client_timeout_fired",
                    queueDiag(
                        owner,
                        "code" to code,
                        "pen" to (pendingWriteIndex?.toString() ?: "none"),
                    ),
                )
                fail(code)
            }
        }.also { handler.postDelayed(it, delay) }
    }

    private fun cancelTimeout() {
        timeout?.let(handler::removeCallbacks)
        timeout = null
    }

    /**
     * MTU-race experiment: dedicated negotiation timer, independent of [timeout] so it is never
     * cancelled or replaced by a write's transport timeout. Its deadline is a distinct code and
     * duration ([MTU_NEGOTIATION_TIMEOUT_MS]).
     */
    private fun armMtuTimeout(delay: Long) {
        cancelMtuTimeout()
        // Capture the connection instance this deadline belongs to. If a reconnect replaced [gatt],
        // the stale timer must not fail the newer connection.
        val owner = gatt ?: return
        mtuTimeout = Runnable {
            synchronized(this@G2cGattLink) {
                if (closed.get() || this.gatt !== owner) return@synchronized
                // Feed the deadline to the gate: it only fails while still Negotiating, so a resolved
                // or terminal state ignores it and a stale timer cannot fire after success or teardown.
                // Never releases a pending frame: an accepted-but-unresolved MTU must not be written at 23.
                applyMtuGate(MtuGateEvent.Timeout)
            }
        }.also { handler.postDelayed(it, delay) }
    }

    private fun cancelMtuTimeout() {
        mtuTimeout?.let(handler::removeCallbacks)
        mtuTimeout = null
    }

    /**
     * Feed an MTU-negotiation [event] to [decideMtuGate], publish the resulting state, and run the
     * single required side effect. The negotiation deadline is cancelled whenever the gate leaves
     * [MtuGateState.Negotiating] (success, safe default fallback, or failure) — including a terminal
     * Failed reached directly by fail()/close()/disconnectFromRemote — so exactly one MTU timer is
     * live per connection and none can outlive its transition.
     */
    @Synchronized
    private fun applyMtuGate(event: MtuGateEvent) {
        val previous = mtuGate
        val transition = decideMtuGate(previous, event)
        mtuGate = transition.state
        if (previous is MtuGateState.Negotiating && transition.state !is MtuGateState.Negotiating) {
            cancelMtuTimeout()
        }
        when (val action = transition.action) {
            MtuGateAction.ArmTimeout -> armMtuTimeout(MTU_NEGOTIATION_TIMEOUT_MS)
            is MtuGateAction.ReleasePending -> mtuGateReady(action.mtu, defaultFallback = false)
            is MtuGateAction.ProceedDefault -> mtuGateReady(action.mtu, defaultFallback = true)
            is MtuGateAction.Fail -> fail(action.code)
            MtuGateAction.None -> Unit
        }
    }

    /**
     * Open the gate at the resolved [mtu] (already clamped by the decision model), emit the bounded
     * readiness diagnostic, and release any frame deferred during negotiation exactly once.
     */
    @Synchronized
    private fun mtuGateReady(mtu: Int, defaultFallback: Boolean) {
        negotiatedMtu = mtu
        onEvent("client_mtu_ready", diag("mtu" to mtu, "fallback" to defaultFallback))
        releasePendingForMtu()
    }

    /**
     * Release the single pending frame once, after successful MTU negotiation. Idempotent: it
     * clears [mtuPending] before fragmenting, so a duplicate [callback] onMtuChanged (or a race
     * with close/fail) cannot start a second operation. The first writeCharacteristic is issued
     * here, fragmented with the negotiated MTU.
     */
    @Synchronized
    private fun releasePendingForMtu() {
        if (closed.get() || !mtuGate.isReady) return
        val pending = mtuPending ?: return
        if (outbound != null) return
        if (snapshot.state != G2cLinkState.SERVICE_READY) return
        mtuPending = null
        val (type, payload) = pending
        val frame = try { G2cGattProtocol.encode(type, payload) }
        catch (_: IllegalArgumentException) { fail("protocol_error"); return }
        try {
            outbound = G2cFragmentation.split(frame, negotiatedMtu, nextMessageId)
            outboundMessageId = nextMessageId
            writeOwner = gatt
            nextMessageId = (nextMessageId + 1) and 0xffff
            outboundIndex = 0
            armTimeout(TRANSPORT_TIMEOUT_MS, "transport_write_timeout")
            writeNextFragment()
        } catch (_: IllegalArgumentException) { outbound = null }
    }

    @Synchronized
    private fun disconnectFromRemote() {
        if (closed.getAndSet(true)) return
        onEvent("client_disconnected", diag())
        cancelTimeout()
        cancelMtuTimeout()
        mtuPending = null
        reassembler.clear()
        outbound = null
        outboundIndex = 0
        negotiatedMtu = 23
        val active = gatt
        gatt = null
        try { active?.close() } catch (_: RuntimeException) { /* cleanup continues */ }
        publish(G2cLinkSnapshot(G2cLinkState.DISCONNECTED))
    }

    @Synchronized
    private fun fail(code: String) {
        if (closed.getAndSet(true)) return
        onEvent("client_failure", diag("code" to code))
        cancelTimeout()
        cancelMtuTimeout()
        mtuPending = null
        reassembler.clear()
        outbound = null
        outboundIndex = 0
        negotiatedMtu = 23
        val active = gatt
        gatt = null
        try { active?.close() } catch (_: RuntimeException) { /* fail closed */ }
        publish(G2cLinkSnapshot(failureState(code), code))
    }

    private fun failureState(code: String): G2cLinkState = when {
        code.contains("permission") -> G2cLinkState.PERMISSION_DENIED
        code.contains("timeout") -> G2cLinkState.TIMED_OUT
        code.contains("service_mismatch") || code.contains("protocol") ||
            code.contains("fragment") || code.contains("truncated") ||
            code.startsWith("invalid_") -> G2cLinkState.PROTOCOL_ERROR
        else -> G2cLinkState.CONNECTION_FAILED
    }

    private fun publish(value: G2cLinkSnapshot) {
        snapshot = value
        handler.post { onState(value) }
    }

    private fun hasConnectPermission(): Boolean = Build.VERSION.SDK_INT < 31 ||
        appContext.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
        PackageManager.PERMISSION_GRANTED
}

/** Shared G2-C GATT server schema; advertising is started only by explicit server start. */
internal fun createG2cGattService(): BluetoothGattService = BluetoothGattService(
    G2cGattProtocol.SERVICE_UUID,
    BluetoothGattService.SERVICE_TYPE_PRIMARY,
).apply {
    val data = BluetoothGattCharacteristic(
        G2cGattProtocol.DATA_CHARACTERISTIC_UUID,
        BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_NOTIFY,
        BluetoothGattCharacteristic.PERMISSION_WRITE,
    )
    data.addDescriptor(BluetoothGattDescriptor(
        G2cGattProtocol.CLIENT_CONFIGURATION_UUID,
        BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
    ))
    addCharacteristic(data)
}
