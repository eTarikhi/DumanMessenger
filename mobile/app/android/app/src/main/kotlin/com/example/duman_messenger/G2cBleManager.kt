package com.example.duman_messenger

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** G2-C TEST-ONLY bridge. Peer addresses stay native and are never returned or logged. */
internal class G2cBleManager(private val activity: Activity) : EventChannel.StreamHandler {
    companion object {
        const val METHOD_CHANNEL = "com.dumanmessenger/g2c/methods"
        const val EVENT_CHANNEL = "com.dumanmessenger/g2c/events"

        /**
         * Inbound frame pipe. Separate from [EVENT_CHANNEL] so payload bytes travel as
         * typed binary events and never inside the status map or a diagnostic string.
         */
        const val FRAME_CHANNEL = "com.dumanmessenger/g2c/frames"
        private const val PERMISSION_REQUEST_CODE = 7253

        /**
         * Status-map marker for a received frame. It is a constant: payload content is never
         * derived, encoded, truncated or retained for the status map or the diagnostics log.
         */
        private const val PREVIEW_WITHHELD = "withheld"

        /** Hard cap on frames waiting for platform-thread delivery. */
        private const val MAX_QUEUED_FRAMES = 16
        private const val MAX_DIAGNOSTICS = 24
        private const val ROLE_CLIENT = "client"
        private const val ROLE_SERVER = "server"
        private val TERMINAL_STATES = setOf(
            G2cLinkState.DISCONNECTED,
            G2cLinkState.CONNECTION_FAILED,
            G2cLinkState.PERMISSION_DENIED,
            G2cLinkState.TIMED_OUT,
            G2cLinkState.PROTOCOL_ERROR,
            G2cLinkState.UNSUPPORTED,
        )
    }

    private val appContext = activity.applicationContext
    private val permissionHistory = activity.getSharedPreferences("g2c_permission_history", Context.MODE_PRIVATE)
    private data class PendingPermission(
        val names: List<String>,
        val result: MethodChannel.Result,
        val continueOperation: () -> Unit,
    )
    private var pendingPermission: PendingPermission? = null
    private var deferredPermission: PendingPermission? = null
    private var permissionState = "not_required"
    private var permissionError: String? = null
    private var permanentlyDenied = false
    private var permissionShouldShowRationale = false
    private var lastPermissionNames: List<String> = emptyList()
    private var activityResumed = false
    @Volatile
    private var sink: EventChannel.EventSink? = null

    /** The platform thread is the only thread that may feed either EventSink. */
    private val mainHandler = Handler(Looper.getMainLooper())

    /** Guards received-frame bookkeeping, the diagnostics ring and status snapshots. */
    private val stateLock = Any()

    // Scope A: inbound frames only, delivered as typed events. BLE callback threads enqueue
    // here and the platform thread drains in order; nothing is retained past delivery.
    @Volatile
    private var frameSink: EventChannel.EventSink? = null

    // Per-connection ordering/diagnostics counter. Assigned only by the ordered drain, never
    // independently on competing callback threads. It is NOT replay protection.
    private var frameSequence = 0

    /** Strictly bounded FIFO; at most one drain task is posted at a time. */
    private val framePipe = G2cFramePipe(
        capacity = MAX_QUEUED_FRAMES,
        post = { task -> mainHandler.post(task) },
        onBatch = { batch -> deliverFrameBatch(batch) },
        onOverflow = { onFramePipeOverflow() },
    )

    /** Coalesced status publishing; every status EventSink call happens on the platform thread. */
    private val statusPublisher = G2cStatusPublisher(
        isPlatformThread = { onPlatformThread() },
        post = { task -> mainHandler.post(task) },
        publish = { publishStatusNow() },
    )

    /** Dedicated stream handler: a shared handler would overwrite the status sink. */
    private val frameHandler = object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
            frameSink = events
            // A new listener starts a fresh pipe and a fresh counter series, so a resumed
            // screen never continues the numbering of a torn-down session.
            framePipe.reset()
            frameSequence = 0
        }

        override fun onCancel(arguments: Any?) {
            frameSink = null
            framePipe.reset()
        }
    }

    val frameStreamHandler: EventChannel.StreamHandler get() = frameHandler

    private var link: G2cGattLink? = null
    private var server: G2cGattServer? = null
    private var discovery: G2cBleDiscovery? = null
    private var status = G2cLinkSnapshot()

    // TEST-ONLY transport diagnostics. Send acceptance is queued, never "delivered";
    // only an actually decoded inbound frame counts as reception evidence.
    private var transportOutcome: String? = null
    private var transportOutcomeDetail: String? = null
    private var receivedFrameCount = 0
    private var lastReceivedRole: String? = null
    private var lastReceivedType: Int? = null
    private var lastReceivedBytes: Int? = null
    private var lastReceivedPreview: String? = null

    // Bounded, privacy-safe transport event log: codes plus small numeric details only.
    private data class DiagnosticEvent(val sequence: Int, val code: String, val detail: String?)
    private val diagnostics = ArrayDeque<DiagnosticEvent>()
    private var diagnosticSequence = 0
    private var lastCandidateCount = 0
    // Each role session invalidates late callbacks from a replaced link or server object.
    private var clientSession = 0
    private var serverSession = 0

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> {
                // Never keep reporting a link or peer that Android says is no longer connected.
                link?.revalidate()
                server?.revalidate()
                refreshPermissionSnapshot()
                result.success(statusMap())
            }
            "openPermissionSettings" -> openPermissionSettings(result)
            "startDiscovery" -> withPermissions(scanPermissions(), result) {
                startDiscoveryNow(result)
            }
            "stopDiscovery" -> {
                discovery?.stop()
                recordEvent("scan_stopped", null)
                result.success(statusMap())
            }
            "startServer" -> {
                discovery?.stop()
                withPermissions(serverPermissions(), result) { startServerNow(result) }
            }
            "stopServer" -> {
                server?.stop()
                server = null
                invalidateSessions()
                framePipe.reset()
                status = G2cLinkSnapshot(G2cLinkState.DISCONNECTED)
                recordOutcome("disconnected", "server_stopped")
                recordEvent("server_stopped", null)
                result.success(statusMap())
                publishStatus()
            }
            "sendTestFrame" -> {
                val type = call.argument<Int>("type")
                val payload = call.argument<ByteArray>("payload")
                if (type == null || payload == null || type !in 1..255 ||
                    payload.size > G2cGattProtocol.MAX_PAYLOAD_BYTES
                ) {
                    recordOutcome("malformed_frame", "invalid_test_frame")
                    result.success(statusMap() + ("operationError" to "invalid_test_frame"))
                    publishStatus()
                    return
                }
                val activeLink = link
                val activeServer = server
                val busy = activeLink?.isTransportBusy == true || activeServer?.isTransportBusy == true
                val linkState = activeLink?.snapshot()?.state
                val linkSendReady = linkState == G2cLinkState.SERVICE_READY
                val linkDisconnected = linkState == G2cLinkState.DISCONNECTED ||
                    linkState == G2cLinkState.DISCONNECTING ||
                    linkState == G2cLinkState.CONNECTION_FAILED
                val blocked = when {
                    activeLink == null && activeServer == null -> "transport_unavailable"
                    busy -> "busy"
                    activeLink != null && !linkSendReady ->
                        if (linkDisconnected) "disconnected" else "transport_unavailable"
                    activeServer != null && !activeServer.isSubscriptionReady ->
                        if (activeServer.hasConnectedPeer) "transport_unavailable" else "disconnected"
                    else -> null
                }
                if (blocked != null) {
                    recordOutcome(blocked, "send_rejected")
                    recordEvent("frame_send_blocked", blocked)
                    result.success(statusMap() + ("operationError" to blocked))
                    publishStatus()
                    return
                }
                val accepted = activeLink?.sendFrame(type, payload) ?: activeServer?.sendFrame(type, payload) ?: false
                // Clear a stale queue-level error for this new attempt; acceptance is still only queued.
                if (accepted) status = G2cLinkSnapshot(status.state)
                // A local GATT write or notification acceptance is queued transport only.
                // Remote reception is reported separately from an actually decoded inbound frame.
                recordOutcome(
                    if (accepted) "queued" else "transport_failure",
                    if (accepted) "queued_for_transmission" else "write_rejected",
                )
                recordEvent(
                    if (accepted) "frame_queued" else "frame_write_rejected",
                    "type=$type,bytes=${payload.size}",
                )
                val response: Map<String, Any?> = if (accepted) {
                    statusMap()
                } else {
                    statusMap() + ("operationError" to "transport_failure")
                }
                result.success(response)
                publishStatus()
            }
            "connect" -> {
                val peerId = call.argument<String>("peerId")
                if (link != null || server != null) {
                    result.success(errorStatus("operation_in_progress")); return
                }
                if (peerId == null || discovery?.contains(peerId) != true) {
                    result.success(errorStatus("unknown_peer")); return
                }
                discovery?.stop()
                withPermissions(connectPermissions(), result) { connectNow(peerId, result) }
            }
            "disconnect" -> {
                link?.close()
                link = null
                server?.stop()
                server = null
                invalidateSessions()
                framePipe.reset()
                status = G2cLinkSnapshot(G2cLinkState.DISCONNECTED)
                recordOutcome("disconnected", "explicit_disconnect")
                recordEvent("disconnect_requested", null)
                result.success(statusMap())
                publishStatus()
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
        events.success(statusMap())
    }

    override fun onCancel(arguments: Any?) {
        (pendingPermission ?: deferredPermission)?.result?.error(
            "operation_cancelled",
            "The G2-C screen closed during a permission request.",
            null,
        )
        pendingPermission = null
        deferredPermission = null
        sink = null
        framePipe.reset()
        // Activity/UI disposal must not leave a foreground GATT connection behind.
        invalidateSessions()
        link?.close()
        link = null
        server?.stop()
        server = null
        discovery?.clear()
        discovery = null
        status = G2cLinkSnapshot(G2cLinkState.DISCONNECTED)
    }

    fun onActivityResumed() {
        activityResumed = true
        // Resume is also a state revalidation point; never trust a stale ready state.
        link?.revalidate()
        server?.revalidate()
        val deferred = deferredPermission
        if (deferred != null) {
            deferredPermission = null
            deferred.continueOperation()
        }
    }

    fun onActivityPaused() {
        activityResumed = false
        if (pendingPermission != null) return
        discovery?.stop("foreground_required")
        recordEvent("foreground_teardown", null)
        // Backgrounding invalidates every callback still in flight, so a late transport
        // status cannot reopen the session while the app is paused.
        invalidateSessions()
        link?.close()
        link = null
        server?.stop()
        server = null
        // Both roles are closed, so no frame can arrive. Pending frames and the counter
        // series are invalidated; the next connection starts from zero.
        framePipe.reset()
        status = G2cLinkSnapshot(G2cLinkState.DISCONNECTED, "foreground_required")
        recordOutcome("disconnected", "foreground_required")
        publishStatus()
    }

    fun onDestroy() {
        (pendingPermission ?: deferredPermission)?.result?.error(
            "activity_unavailable",
            "The Android activity ended during a G2-C permission request.",
            null,
        )
        pendingPermission = null
        deferredPermission = null
        invalidateSessions()
        link?.close()
        link = null
        server?.onDestroy()
        server = null
        discovery?.clear()
        discovery = null
        sink = null
        // Frame delivery stops with the engine: pending work is invalidated, the pipe is
        // closed and the sink released.
        framePipe.reset()
        frameSink?.endOfStream()
        frameSink = null
        status = G2cLinkSnapshot()
    }

    private fun requireForeground(result: MethodChannel.Result): Boolean {
        if (activityResumed && !activity.isFinishing && !activity.isDestroyed) return true
        result.success(errorStatus("foreground_required"))
        return false
    }

    private fun startDiscoveryNow(result: MethodChannel.Result) {
        if (!requireForeground(result)) return
        if (link != null || server != null) {
            result.success(errorStatus("operation_in_progress")); return
        }
        status = G2cLinkSnapshot(G2cLinkState.DISCONNECTED)
        synchronized(stateLock) { lastCandidateCount = 0 }
        recordEvent("scan_requested", null)
        val scanner = discovery ?: G2cBleDiscovery(appContext) { onDiscoveryChanged() }
            .also { discovery = it }
        scanner.start()
        if (scanner.errorCode != null) {
            status = G2cLinkSnapshot(
                when (scanner.state) {
                    "permission_denied" -> G2cLinkState.PERMISSION_DENIED
                    "unsupported" -> G2cLinkState.UNSUPPORTED
                    "timed_out" -> G2cLinkState.TIMED_OUT
                    else -> G2cLinkState.CONNECTION_FAILED
                }, scanner.errorCode,
            )
        }
        result.success(statusMap())
    }

    private fun startServerNow(result: MethodChannel.Result) {
        if (!requireForeground(result)) return
        if (link != null || server != null) {
            result.success(errorStatus("operation_in_progress")); return
        }
        discovery?.stop()
        status = G2cLinkSnapshot(G2cLinkState.DISCONNECTED)
        resetReceiveDiagnostics()
        recordEvent("server_start_requested", null)
        val session = ++serverSession
        val g2cServer = G2cGattServer(
            appContext,
            onState = { next -> if (session == serverSession) publishSnapshot(ROLE_SERVER, next) },
            // Inbound frames feed the frame pipe: diagnostics AND the Increment 11 application
            // message transport (frame type 40). Unauthenticated — a received frame is not
            // delivery, identity, or trust, and the pipe forwards every valid type without judgment.
            onFrame = { frame ->
                if (session == serverSession) recordReceivedFrame(ROLE_SERVER, frame)
            },
            onEvent = { code, detail -> if (session == serverSession) recordEvent(code, detail) },
        )
        server = g2cServer
        val started = g2cServer.start()
        if (!started && status.state == G2cLinkState.DISCONNECTED) {
            status = G2cLinkSnapshot(G2cLinkState.CONNECTION_FAILED, "server_start_failed")
        }
        result.success(statusMap())
    }

    private fun connectNow(peerId: String, result: MethodChannel.Result) {
        if (!requireForeground(result)) return
        if (link != null || server != null) {
            result.success(errorStatus("operation_in_progress")); return
        }
        if (!capabilityReady()) { result.success(errorStatus("ble_unavailable")); return }
        val device = discovery?.take(peerId)
        if (device == null) { result.success(errorStatus("unknown_peer")); return }
        try {
            val adapter = (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
            if (adapter == null || !adapter.isEnabled) {
                result.success(errorStatus("bluetooth_unavailable")); return
            }
            resetReceiveDiagnostics()
            recordEvent("connect_requested", null)
            val session = ++clientSession
            val newLink = G2cGattLink(
                appContext,
                onState = { next -> if (session == clientSession) publishSnapshot(ROLE_CLIENT, next) },
                // Inbound frames feed the frame pipe: diagnostics AND the Increment 11 application
                // message transport (frame type 40). Unauthenticated — a received frame is not
                // delivery, identity, or trust, and the pipe forwards every valid type without judgment.
                onMessage = { frame ->
                    if (session == clientSession) recordReceivedFrame(ROLE_CLIENT, frame)
                },
                onEvent = { code, detail -> if (session == clientSession) recordEvent(code, detail) },
            )
            link = newLink
            if (!newLink.connect(device)) recordEvent("connect_attempt_rejected", null)
            status = newLink.snapshot()
            result.success(statusMap())
        } catch (_: SecurityException) {
            result.success(errorStatus("permission_required"))
        } catch (_: IllegalArgumentException) {
            result.success(errorStatus("invalid_peer_reference"))
        } catch (_: RuntimeException) {
            result.success(errorStatus("connection_failed"))
        }
    }

    private fun publishSnapshot(role: String, next: G2cLinkSnapshot) {
        if (!onPlatformThread()) {
            // Status state is owned by the platform thread; a BLE callback hands the fact
            // over instead of mutating and publishing it off-thread. The session token is
            // re-checked when the posted work runs, so a teardown in between drops it.
            val session = sessionFor(role)
            mainHandler.post {
                if (session == sessionFor(role)) publishSnapshot(role, next)
            }
            return
        }
        status = next
        if (next.state == G2cLinkState.CONNECTED_UNAUTHENTICATED) {
            // Per-connection counter series: a new connection never continues the numbering
            // of a previous one, and frames queued for the old connection are dropped.
            framePipe.reset()
        }
        outcomeForError(next.errorCode)?.let { recordOutcome(it, next.errorCode) }
        recordEvent(
            "${role}_state",
            next.state.name.lowercase() + (next.errorCode?.let { ":$it" } ?: ""),
        )
        if (next.state in TERMINAL_STATES) {
            // Release a finished role object so a fresh session can be started. A later
            // callback from the same session may still report its final error state, while
            // a replaced object is ignored by the session guards.
            if (role == ROLE_CLIENT && link?.isClosed == true) {
                link = null
                recordEvent("client_released", null)
            }
            if (role == ROLE_SERVER && server?.isRunning != true) {
                server = null
                recordEvent("server_released", null)
            }
        }
        publishStatus()
    }

    /**
     * Invalidates every callback still in flight for both roles. Teardown paths bump this
     * first, so a status or frame arriving after foreground loss is ignored instead of
     * resurrecting a closed session.
     */
    private fun invalidateSessions() {
        clientSession += 1
        serverSession += 1
    }

    private fun sessionFor(role: String): Int = if (role == ROLE_SERVER) serverSession else clientSession

    private fun recordEvent(code: String, detail: String?) {
        synchronized(stateLock) {
            diagnosticSequence += 1
            if (diagnostics.size >= MAX_DIAGNOSTICS) diagnostics.removeFirst()
            diagnostics.addLast(
                DiagnosticEvent(
                    sequence = diagnosticSequence,
                    code = code.take(48),
                    detail = detail?.take(64),
                ),
            )
        }
    }

    private fun onDiscoveryChanged() {
        val count = discovery?.results()?.size ?: 0
        var changed = false
        synchronized(stateLock) {
            if (count != lastCandidateCount) {
                lastCandidateCount = count
                changed = true
            }
        }
        if (changed) recordEvent("scan_candidates", "count=$count")
        publishStatus()
    }

    private fun recordOutcome(outcome: String, detail: String?) {
        synchronized(stateLock) {
            transportOutcome = outcome
            transportOutcomeDetail = detail
        }
    }

    /**
     * Records an inbound TEST-ONLY frame on the BLE callback thread. Only metadata is
     * retained: payload content never reaches the status map, the diagnostics ring or the
     * log. A private copy is queued for the platform thread and the original is zeroed
     * before this returns, so no callback thread ever touches an EventSink.
     */
    private fun recordReceivedFrame(role: String, frame: G2cGattProtocol.Frame) {
        val size = frame.payload.size
        val valid = frame.type in 1..255 && size <= G2cGattProtocol.MAX_PAYLOAD_BYTES
        if (!valid) {
            frame.payload.fill(0)
            recordOutcome("malformed_frame", "invalid_test_frame")
            recordEvent("frame_rejected", "role=$role")
            publishStatus()
            return
        }
        synchronized(stateLock) {
            lastReceivedRole = role
            lastReceivedType = frame.type
            lastReceivedBytes = size
            // Constant marker: payload content is never derived, encoded or truncated here.
            lastReceivedPreview = PREVIEW_WITHHELD
            receivedFrameCount = (receivedFrameCount + 1).coerceAtMost(Int.MAX_VALUE - 1)
        }
        val copy = frame.payload.copyOf()
        frame.payload.fill(0)
        framePipe.enqueue(role, frame.type, size, copy)
        recordOutcome("received", null)
        recordEvent("frame_received", "role=$role,type=${frame.type},bytes=$size")
        publishStatus()
    }

    /**
     * Drains one ordered batch on the platform thread. Counters are assigned here and only
     * for frames that were actually written, so the numbering Dart observes is contiguous,
     * monotonic and matches enqueue order regardless of which callback thread produced it.
     */
    private fun deliverFrameBatch(batch: List<G2cQueuedFrame>) {
        for (queued in batch) {
            val events = frameSink
            if (events == null) {
                // No listener: the frame is released, never buffered.
                queued.discard()
                continue
            }
            val counter = if (frameSequence >= Int.MAX_VALUE - 1) 1 else frameSequence + 1
            try {
                events.success(
                    mapOf(
                        "role" to queued.role,
                        "type" to queued.type,
                        "counter" to counter,
                        "payload" to queued.payload,
                    ),
                )
            } catch (error: RuntimeException) {
                // Not a silent swallow: the sink is released, the loss becomes a diagnostic
                // without payload content, and the session is failed closed so Dart cannot
                // keep a half-delivered frame stream.
                queued.discard()
                recordEvent(
                    "frame_delivery_failed",
                    "role=${queued.role},error=${error.javaClass.simpleName}",
                )
                frameSink = null
                frameSequence = 0
                failFrameDelivery("frame_delivery_failed")
                return
            }
            frameSequence = counter
            queued.discard()
        }
    }

    /**
     * A refused frame means Dart cannot trust that it saw every frame. The stream reports an
     * explicit error and the session is failed closed instead of dropping frames silently.
     */
    private fun onFramePipeOverflow() {
        val events = frameSink
        frameSink = null
        frameSequence = 0
        if (events != null) {
            try {
                events.error(
                    "frame_pipe_overflow",
                    "The bounded frame queue overflowed; the frame stream is closed.",
                    null,
                )
            } catch (error: RuntimeException) {
                recordEvent(
                    "frame_error_failed",
                    "error=${error.javaClass.simpleName}",
                )
            }
        }
        failFrameDelivery("frame_pipe_overflow")
    }

    /**
     * Fails the current session closed after an unrecoverable delivery problem: queued work
     * is invalidated, both roles are released and the reason is visible in the status.
     */
    private fun failFrameDelivery(reason: String) {
        framePipe.reset()
        invalidateSessions()
        link?.close()
        link = null
        server?.stop()
        server = null
        status = G2cLinkSnapshot(G2cLinkState.DISCONNECTED, reason)
        recordOutcome("transport_failure", reason)
        recordEvent("frame_pipe_failed", reason)
        publishStatus()
    }

    /** Requests a status publication; the sink is touched only on the platform thread. */
    private fun publishStatus() {
        if (sink == null) return
        statusPublisher.request()
    }

    private fun publishStatusNow() {
        val events = sink ?: return
        events.success(statusMap())
    }

    private fun onPlatformThread(): Boolean = Looper.myLooper() === Looper.getMainLooper()

    private fun resetReceiveDiagnostics() {
        synchronized(stateLock) {
            transportOutcome = null
            transportOutcomeDetail = null
            receivedFrameCount = 0
            lastReceivedRole = null
            lastReceivedType = null
            lastReceivedBytes = null
            lastReceivedPreview = null
            frameSequence = 0
        }
        framePipe.reset()
    }

    private fun outcomeForError(code: String?): String? = when {
        code == null -> null
        code.contains("permission") -> "permission_denied"
        code.contains("fragment") || code.contains("truncated") ||
            code.contains("protocol") || code.startsWith("invalid_") -> "malformed_frame"
        code.contains("timeout") -> "timed_out"
        else -> "transport_failure"
    }

    private fun refreshPermissionSnapshot() {
        if (lastPermissionNames.isEmpty()) return
        val missing = lastPermissionNames.filterNot(::isGranted)
        if (missing.isEmpty()) {
            permissionState = "granted"
            permissionError = null
            permanentlyDenied = false
            permissionShouldShowRationale = false
            return
        }
        // Re-read grants on resume/getStatus so revocation in system settings is not
        // represented by a stale "granted" permission state.
        permissionShouldShowRationale = missing.any(activity::shouldShowRequestPermissionRationale)
        permanentlyDenied = missing.any { permission ->
            permissionHistory.getBoolean("requested:$permission", false) &&
                !activity.shouldShowRequestPermissionRationale(permission)
        }
        permissionState = if (permanentlyDenied) "permanently_denied" else "requestable"
        permissionError = if (permanentlyDenied) "permission_settings_required" else "permission_denied"
    }

    private fun scanPermissions(): List<String> = when {
        Build.VERSION.SDK_INT >= 31 -> listOf(Manifest.permission.BLUETOOTH_SCAN)
        Build.VERSION.SDK_INT >= 23 -> listOf(Manifest.permission.ACCESS_FINE_LOCATION)
        else -> emptyList()
    }

    private fun connectPermissions(): List<String> = if (Build.VERSION.SDK_INT >= 31)
        listOf(Manifest.permission.BLUETOOTH_CONNECT) else emptyList()

    private fun serverPermissions(): List<String> = if (Build.VERSION.SDK_INT >= 31)
        listOf(Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_ADVERTISE)
        else emptyList()

    private fun isGranted(permission: String): Boolean = Build.VERSION.SDK_INT < 23 ||
        activity.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun withPermissions(
        requested: List<String>,
        result: MethodChannel.Result,
        continueOperation: () -> Unit,
    ) {
        if (pendingPermission != null) {
            result.success(errorStatus("permission_request_in_progress")); return
        }
        lastPermissionNames = requested.distinct()
        val missing = requested.distinct().filterNot(::isGranted)
        if (missing.isEmpty()) {
            permissionState = if (requested.isEmpty()) "not_required" else "granted"
            permissionError = null
            permanentlyDenied = false
            permissionShouldShowRationale = false
            continueOperation()
            return
        }
        permissionShouldShowRationale = missing.any(activity::shouldShowRequestPermissionRationale)
        permanentlyDenied = missing.any { permission ->
            permissionHistory.getBoolean("requested:$permission", false) &&
                !activity.shouldShowRequestPermissionRationale(permission)
        }
        if (permanentlyDenied) {
            permissionState = "permanently_denied"
            permissionError = "permission_settings_required"
            status = G2cLinkSnapshot(G2cLinkState.PERMISSION_DENIED, permissionError)
            result.success(statusMap())
            publishStatus()
            return
        }
        pendingPermission = PendingPermission(missing, result, continueOperation)
        permissionState = "requesting"
        permissionError = null
        publishStatus()
        try {
            activity.requestPermissions(missing.toTypedArray(), PERMISSION_REQUEST_CODE)
        } catch (_: RuntimeException) {
            pendingPermission = null
            permissionState = "requestable"
            permissionError = "permission_request_failed"
            result.success(errorStatus(permissionError!!))
        }
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST_CODE) return false
        val pending = pendingPermission ?: return true
        pendingPermission = null
        pending.names.forEach { permissionHistory.edit().putBoolean("requested:$it", true).apply() }
        val denied = pending.names.filterNot(::isGranted)
        if (denied.isNotEmpty()) {
            permissionShouldShowRationale = denied.any(activity::shouldShowRequestPermissionRationale)
            permanentlyDenied = denied.any { !activity.shouldShowRequestPermissionRationale(it) }
            permissionState = if (permanentlyDenied) "permanently_denied" else "requestable"
            permissionError = if (permanentlyDenied) "permission_settings_required" else "permission_denied"
            status = G2cLinkSnapshot(G2cLinkState.PERMISSION_DENIED, permissionError)
            pending.result.success(statusMap())
            publishStatus()
            return true
        }
        permissionState = "granted"
        permissionError = null
        permanentlyDenied = false
        permissionShouldShowRationale = false
        if (activityResumed) pending.continueOperation() else deferredPermission = pending
        return true
    }

    private fun openPermissionSettings(result: MethodChannel.Result) {
        try {
            val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = Uri.fromParts("package", activity.packageName, null)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            activity.startActivity(intent)
            result.success(statusMap())
        } catch (_: RuntimeException) {
            result.success(errorStatus("settings_unavailable"))
        }
    }

    /** null means the platform withheld role capability (for example, a missing permission). */
    private fun roleAvailable(probe: (android.bluetooth.BluetoothAdapter) -> Boolean): Boolean? {
        if (!capabilityReady()) return false
        return try {
            val adapter =
                (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
            if (adapter == null) false else probe(adapter)
        } catch (_: SecurityException) {
            null
        } catch (_: RuntimeException) {
            null
        }
    }

    private fun capabilityReady(): Boolean =
        appContext.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE) &&
            (appContext.getSystemService(Context.BLUETOOTH_SERVICE) is BluetoothManager)

    /** null means Android withholds adapter state until CONNECT is granted. */
    private fun bluetoothEnabledSnapshot(): Boolean? {
        if (!capabilityReady()) return false
        if (Build.VERSION.SDK_INT >= 31 && !hasConnectPermission()) return null
        return try {
            (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)
                ?.adapter?.isEnabled
        } catch (_: SecurityException) {
            null
        } catch (_: RuntimeException) {
            null
        }
    }

    private fun hasConnectPermission(): Boolean = Build.VERSION.SDK_INT < 31 ||
        appContext.checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) ==
        PackageManager.PERMISSION_GRANTED

    private fun hasScanPermission(): Boolean = Build.VERSION.SDK_INT < 23 ||
        appContext.checkSelfPermission(
            if (Build.VERSION.SDK_INT >= 31) android.Manifest.permission.BLUETOOTH_SCAN
            else android.Manifest.permission.ACCESS_FINE_LOCATION,
        ) == PackageManager.PERMISSION_GRANTED

    private fun hasAdvertisePermission(): Boolean = Build.VERSION.SDK_INT < 31 ||
        appContext.checkSelfPermission(android.Manifest.permission.BLUETOOTH_ADVERTISE) ==
        PackageManager.PERMISSION_GRANTED

    private fun errorStatus(code: String): Map<String, Any?> {
        val state = when {
            code.contains("permission") -> G2cLinkState.PERMISSION_DENIED
            code.contains("unsupported") || code == "ble_unavailable" ||
                code == "scanner_unavailable" || code == "advertiser_unavailable" ||
                code == "gatt_server_unavailable" -> G2cLinkState.UNSUPPORTED
            code.contains("timeout") -> G2cLinkState.TIMED_OUT
            code.contains("protocol") -> G2cLinkState.PROTOCOL_ERROR
            else -> G2cLinkState.CONNECTION_FAILED
        }
        status = G2cLinkSnapshot(state, code)
        publishStatus()
        return statusMap()
    }

    private fun statusMap(): Map<String, Any?> = synchronized(stateLock) {
        mapOf(
        "testOnly" to true,
        "state" to status.state.name.lowercase(),
        "authenticated" to status.isAuthenticated,
        "errorCode" to status.errorCode,
        "apiLevel" to Build.VERSION.SDK_INT,
        "bleHardwareSupported" to appContext.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE),
        "bluetoothEnabled" to bluetoothEnabledSnapshot(),
        "connectPermissionGranted" to hasConnectPermission(),
        "scanPermissionGranted" to hasScanPermission(),
        "advertisePermissionGranted" to hasAdvertisePermission(),
        "permissionState" to permissionState,
        "permissionErrorCode" to permissionError,
        "permissionNames" to lastPermissionNames,
        "permissionPermanentlyDenied" to permanentlyDenied,
        "permissionShouldShowRationale" to permissionShouldShowRationale,
        "serverRunning" to (server?.isRunning == true),
        "advertiserAvailable" to roleAvailable { it.bluetoothLeAdvertiser != null },
        "scannerAvailable" to roleAvailable { it.bluetoothLeScanner != null },
        "activeRole" to when {
            link != null -> "client"
            server?.isRunning == true -> "server"
            else -> null
        },
        "serverClientConnected" to (server?.hasConnectedPeer == true),
        "serverSubscriptionReady" to (server?.isSubscriptionReady == true),
        "transportOutcome" to transportOutcome,
        "transportOutcomeDetail" to transportOutcomeDetail,
        "receivedFrameCount" to receivedFrameCount,
        "lastReceivedFrameRole" to lastReceivedRole,
        "lastReceivedFrameType" to lastReceivedType,
        "lastReceivedFrameBytes" to lastReceivedBytes,
        "lastReceivedFramePreview" to lastReceivedPreview,
        // Bounded event history. Codes and small numeric details only; no addresses,
        // keys, payload bytes, or scan identifiers are ever included.
        "diagnostics" to diagnostics.map {
            mapOf("sequence" to it.sequence, "code" to it.code, "detail" to it.detail)
        },
        "discoveryState" to (discovery?.state ?: "idle"),
        "discoveryErrorCode" to discovery?.errorCode,
        "discoveredPeerIds" to (discovery?.results() ?: emptyList<String>()),
        )
    }
}
