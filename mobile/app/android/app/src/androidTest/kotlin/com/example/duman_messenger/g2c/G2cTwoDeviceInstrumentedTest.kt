package com.example.duman_messenger.g2c

import android.Manifest
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.SystemClock
import android.util.Log
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.example.duman_messenger.G2cBleDiscovery
import com.example.duman_messenger.G2cFragmentation
import com.example.duman_messenger.G2cGattLink
import com.example.duman_messenger.G2cGattProtocol
import com.example.duman_messenger.G2cGattServer
import com.example.duman_messenger.G2cLinkSnapshot
import com.example.duman_messenger.G2cLinkState
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.locks.ReentrantLock
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/** G2-C frame type used by this test. Validation framing only; the value carries no meaning. */
private const val FRAME_TYPE = 1

/**
 * Application message envelope frame type (Increment 11). Mirrors the Dart `g2dAppFrameType`
 * exactly (40) so the physical run carries the SAME frame type the production Dart transport
 * bridge uses, and stays distinct from the diagnostic [FRAME_TYPE] so the existing ping-pong
 * contract is untouched. The payload is an [AppEnvelope] — an UNAUTHENTICATED, UNENCRYPTED
 * application-level protocol signal, not a security mechanism.
 */
private const val APP_FRAME_TYPE = 40

/** The protocol payload ceiling, so the reassembly round cannot fit in a single fragment. */
private const val LARGE_PAYLOAD_BYTES = 512

/**
 * Real two-device G2-C transport test. TEST-ONLY: no production code is involved, imported or
 * changed, and no identity, Keystore, binding, peer, conversation or message store is touched.
 *
 * One role per device, selected by an instrumentation argument:
 *
 * ```text
 * adb -s <peripheral-serial> shell am instrument -w -r -e g2cRole peripheral \
 *     -e class com.example.duman_messenger.g2c.G2cTwoDeviceInstrumentedTest#peripheralServesAndExchangesFrames \
 *     com.example.duman_messenger.test/androidx.test.runner.AndroidJUnitRunner
 * adb -s <central-serial> shell am instrument -w -r -e g2cRole central \
 *     -e class com.example.duman_messenger.g2c.G2cTwoDeviceInstrumentedTest#centralConnectsAndExchangesFrames \
 *     com.example.duman_messenger.test/androidx.test.runner.AndroidJUnitRunner
 * ```
 *
 * Start the peripheral first (it advertises), then the central. Without the argument both tests
 * skip, so a plain `connectedDebugAndroidTest` run can never silently execute both roles on every
 * attached device.
 *
 * The exchange is a strict ping-pong, so exactly one message is in flight at a time, and it is
 * started by the central on purpose: the peripheral publishes `SERVICE_READY` while answering the
 * CCCD write, which is *before* the central's `onDescriptorWrite` moves it to `SERVICE_READY`, and
 * the central's `onCharacteristicChanged` drops anything that arrives before that state. A
 * peripheral-first frame would therefore be a race, not a test.
 *
 * 1. central   -> peripheral  small (5 bytes)
 * 2. peripheral -> central    small (5 bytes)
 * 3. central   -> peripheral  512 bytes
 * 4. peripheral -> central    512 bytes
 * 5. central closes; the peripheral waits for that disconnect before stopping its server.
 *
 * The peripheral waits for the central's close on purpose: the central only closes after it has
 * verified the last message, so the disconnect is a deterministic end of the exchange. Stopping the
 * server any earlier would race the final notification against `cancelConnection`.
 *
 * The 5-byte warm-up fits in one fragment even at the mandatory ATT MTU of 23 (11 bytes of payload
 * per fragment), so round 1 is MTU-independent by construction. Fragmentation in rounds 3 and 4 is
 * mandatory, not optional: the largest protocol frame is [G2cGattProtocol.MAX_FRAME_BYTES] bytes,
 * the ATT value ceiling is 514 bytes (MTU 517 minus the 3-byte ATT header) and
 * [G2cFragmentation.split] reserves [G2cFragmentation.HEADER_BYTES] of that for its own fragment
 * header, so one fragment can never carry more than 505 bytes. A 512-byte payload is therefore
 * reassembled from at least two fragments at *every* supported MTU.
 *
 * Fragment counts for the 516-byte frame, from `(mtu - 3) - 9` bytes per piece:
 *
 * ```text
 * MTU  23  ->  11-byte pieces -> 47 fragments   (the mandatory ATT default, if negotiation fails)
 * MTU 247  -> 235-byte pieces ->  3 fragments   (what the client requests)
 * MTU 517  -> 505-byte pieces ->  2 fragments   (the ceiling both classes coerce to)
 * ```
 *
 * All three stay inside `G2cFragmentation.MAX_FRAGMENTS` (192) and the 15 s transport/assembly
 * timeouts, so the test does not depend on negotiation succeeding.
 *
 * What a pass proves: bytes crossed a real BLE link in both directions and were reassembled
 * exactly. What it never proves: identity, authentication, encryption, replay protection or
 * delivery guarantees. `G2cLinkSnapshot.isAuthenticated` is asserted false throughout, and no
 * marker ever contains payload bytes.
 */
@RunWith(AndroidJUnit4::class)
class G2cTwoDeviceInstrumentedTest {

    private val context: Context by lazy { ApplicationProvider.getApplicationContext<Context>() }

    private val snapshots = CopyOnWriteArrayList<G2cLinkSnapshot>()
    private val frames = CopyOnWriteArrayList<ReceivedFrame>()
    private val events = CopyOnWriteArrayList<String>()
    private val signal = Signal()

    /** Application envelope frames (type [APP_FRAME_TYPE]) — tracked apart so the
     *  diagnostic [FRAME_TYPE] ping-pong and its `inbound=2` accounting stay intact. */
    private val appFrames = CopyOnWriteArrayList<ReceivedFrame>()

    /** Test-local application store: logical message id -> body. Proves the receiver
     *  persists a message exactly once (dedup) before acknowledging it. */
    private val persisted = java.util.concurrent.ConcurrentHashMap<String, String>()

    /** Frames that arrive after teardown began. Must stay empty. */
    private val lateFrames = AtomicInteger(0)
    private val closedFlag = AtomicBoolean(false)

    /** Index of the next inbound frame expected by the ping-pong sequence. */
    private var receivedIndex = 0

    /** Index of the next inbound application envelope expected by the app sequence. */
    private var appReceivedIndex = 0

    private var server: G2cGattServer? = null
    private var link: G2cGattLink? = null
    private var discovery: G2cBleDiscovery? = null

    @Before
    fun resetRecorders() {
        snapshots.clear()
        frames.clear()
        appFrames.clear()
        persisted.clear()
        events.clear()
        receivedIndex = 0
        appReceivedIndex = 0
        lateFrames.set(0)
        closedFlag.set(false)
    }

    @After
    fun releaseTransport() {
        closedFlag.set(true)
        link?.close()
        link = null
        server?.stop()
        server = null
        discovery?.clear()
        discovery = null
    }

    // --- roles ---------------------------------------------------------------------------

    @Test
    fun peripheralServesAndExchangesFrames() {
        runRole(Role.PERIPHERAL) { runPeripheral() }
    }

    @Test
    fun centralConnectsAndExchangesFrames() {
        runRole(Role.CENTRAL) { runCentral() }
    }

    private fun runRole(role: Role, body: () -> Unit) {
        val requested = requestedRole()
        if (requested == null) {
            marker("role=${role.arg} RESULT=INAPPLICABLE reason=no_role_argument")
            // An ordinary connectedDebugAndroidTest run must not start a half-pair.
            Assume.assumeTrue(
                "Needs -e $ROLE_ARGUMENT ${Role.PERIPHERAL.arg}|${Role.CENTRAL.arg}; " +
                    "this class is driven by two devices, not by connectedDebugAndroidTest.",
                false,
            )
            return
        }
        assertEquals("g2cRole does not match this test method", role.arg, requested)
        marker("role=${role.arg} phase=start sdk=${Build.VERSION.SDK_INT}")
        body()
    }

    private fun requestedRole(): String? =
        InstrumentationRegistry.getArguments().getString(ROLE_ARGUMENT)

    // --- peripheral ----------------------------------------------------------------------

    private fun runPeripheral() {
        requireTransportPreconditions(Role.PERIPHERAL)
        val gattServer = G2cGattServer(
            context = context,
            onState = ::onState,
            onFrame = ::onFrame,
            onEvent = ::onEvent,
        )
        server = gattServer
        marker("role=peripheral phase=server-start")
        if (!gattServer.start()) {
            val last = snapshots.lastOrNull()
            val code = last?.errorCode ?: "unknown"
            if (code == "advertiser_unavailable" || last?.state == G2cLinkState.UNSUPPORTED) {
                // A capability limit is not a transport failure; report it as its own outcome.
                marker("role=peripheral RESULT=INAPPLICABLE capability=$code")
                Assume.assumeTrue(
                    "This device cannot act as a GATT peripheral ($code). That is a hardware/stack " +
                        "capability limit, not a transport failure.",
                    false,
                )
                return
            }
            fail("peripheral GATT server did not start: state=${last?.state} error=$code; ${diagnostics()}")
        }
        awaitReady("a connected client with an enabled subscription", SUBSCRIBE_TIMEOUT_MS)
        assertTrue("server reports no connected peer", gattServer.hasConnectedPeer)
        assertTrue("server reports no enabled subscription", gattServer.isSubscriptionReady)
        assertFalse("transport reported authentication", snapshots.lastOrNull()?.isAuthenticated ?: false)
        marker("role=peripheral phase=subscribed authenticated=false")

        // Round 1: the central opens, so the peripheral replies into a definitely-ready central.
        awaitFrame("small", smallPayload(Role.CENTRAL), FRAME_TIMEOUT_MS)
        val smallOut = smallPayload(Role.PERIPHERAL)
        sendWhenIdle("small", SEND_TIMEOUT_MS) { gattServer.sendFrame(FRAME_TYPE, smallOut) }
        marker("role=peripheral frame=small direction=out bytes=${smallOut.size}")

        // Round 2: the reassembly case, still one message in flight.
        awaitFrame("large", largePayload(Role.CENTRAL), LARGE_FRAME_TIMEOUT_MS)
        val largeOut = largePayload(Role.PERIPHERAL)
        assertSingleFragmentIsImpossible(largeOut.size)
        sendWhenIdle("large", SEND_TIMEOUT_MS) { gattServer.sendFrame(FRAME_TYPE, largeOut) }
        marker(
            "role=peripheral frame=large direction=out bytes=${largeOut.size} " +
                "frame_bytes=${largeOut.size + G2cGattProtocol.HEADER_BYTES} fragmented=true",
        )
        // The peer must receive the whole message, so let the notification queue drain first.
        awaitTransportIdle("peripheral") { gattServer.isTransportBusy }

        // --- Increment 11: application message envelope + ACK over real BLE ---
        runPeripheralApplicationRounds(gattServer)

        // The central closes only after it has received and verified its copy of every round, so
        // observing its disconnect is the deterministic end of the exchange: no fragment can still
        // be in flight toward it. Tearing the server down any earlier would race that last delivery.
        awaitPeerTeardown()

        assertCleanTeardown(Role.PERIPHERAL, gattServer::stop) {
            gattServer.sendFrame(FRAME_TYPE, byteArrayOf(1))
        }
    }

    /**
     * The peripheral is the application-message RECEIVER. For each inbound envelope it persists
     * the message exactly once into a test-local store (keyed on the stable id), and only then
     * returns an application-level acknowledgement. The duplicate round must not create a second
     * stored copy yet must still be acknowledged. This proves persist-before-ack and application
     * deduplication over a real link; it is NOT authentication, encryption or delivery proof.
     */
    private fun runPeripheralApplicationRounds(gattServer: G2cGattServer) {
        handleAppMessage(gattServer, APP_SMALL_ID, "small")
        handleAppMessage(gattServer, APP_SMALL_ID, "duplicate")
        handleAppMessage(gattServer, APP_LARGE_ID, "large")
        // After the three rounds the receiver application must hold exactly two distinct
        // messages (the duplicate re-sent the first id), never three.
        assertEquals(
            "the receiver must not store the duplicate id twice",
            2,
            persisted.size,
        )
    }

    private fun handleAppMessage(gattServer: G2cGattServer, expectedId: String, what: String) {
        val arrived = signal.await(LARGE_FRAME_TIMEOUT_MS) { appFrames.size > appReceivedIndex }
        if (!arrived) {
            fail("no inbound $what application message within ${LARGE_FRAME_TIMEOUT_MS}ms; ${diagnostics()}")
        }
        val frame = appFrames[appReceivedIndex]
        appReceivedIndex += 1
        assertEquals("$what frame version", G2cGattProtocol.VERSION, frame.version)
        assertEquals("$what frame type", APP_FRAME_TYPE, frame.type)
        val env = AppEnvelope.decode(frame.payload)
        assertEquals("$what envelope must be a message", AppEnvelope.KIND_MESSAGE, env.kind)
        assertEquals("$what message id", expectedId, env.messageId)
        assertEquals("$what conversation id", APP_CONVERSATION_ID, env.conversationId)
        // Persist exactly once, keyed on the stable id, BEFORE acknowledging.
        val prior = persisted.putIfAbsent(env.messageId, env.body!!)
        val duplicate = prior != null
        if (duplicate) {
            assertEquals("$what duplicate must carry identical content", env.body, prior)
        }
        val ack = AppEnvelope.encodeAck(env.messageId, env.conversationId)
        sendWhenIdle("app-$what-ack", SEND_TIMEOUT_MS) { gattServer.sendFrame(APP_FRAME_TYPE, ack) }
        marker(
            "role=peripheral app=$what direction=in kind=message msg=${env.messageId} " +
                "persisted=${!duplicate} dedup=$duplicate bytes=${frame.payload.size} authenticated=false",
        )
    }

    // --- central -------------------------------------------------------------------------

    private fun runCentral() {
        requireTransportPreconditions(Role.CENTRAL)
        val device = discoverPeripheral()
        val gattLink = G2cGattLink(
            context = context,
            onState = ::onState,
            onMessage = ::onFrame,
            onEvent = ::onEvent,
        )
        link = gattLink
        marker("role=central phase=connect")
        assertTrue("GATT connect was refused; ${diagnostics()}", gattLink.connect(device))
        awaitReady("service ready (service discovery and notification setup)", READY_TIMEOUT_MS)
        assertEquals(
            "client reported a state other than SERVICE_READY",
            G2cLinkState.SERVICE_READY,
            gattLink.snapshot().state,
        )
        assertFalse("transport reported authentication", gattLink.snapshot().isAuthenticated)
        marker("role=central phase=service-ready authenticated=false")

        // Round 1: MTU-independent by construction (5-byte payload, one fragment at MTU 23).
        val smallOut = smallPayload(Role.CENTRAL)
        sendWhenIdle("small", SEND_TIMEOUT_MS) { gattLink.sendFrame(FRAME_TYPE, smallOut) }
        marker("role=central frame=small direction=out bytes=${smallOut.size}")
        awaitFrame("small", smallPayload(Role.PERIPHERAL), FRAME_TIMEOUT_MS)

        // Round 2: 512-byte payload, reassembled from at least two fragments.
        val largeOut = largePayload(Role.CENTRAL)
        assertSingleFragmentIsImpossible(largeOut.size)
        sendWhenIdle("large", SEND_TIMEOUT_MS) { gattLink.sendFrame(FRAME_TYPE, largeOut) }
        marker(
            "role=central frame=large direction=out bytes=${largeOut.size} " +
                "frame_bytes=${largeOut.size + G2cGattProtocol.HEADER_BYTES} fragmented=true",
        )
        awaitFrame("large", largePayload(Role.PERIPHERAL), LARGE_FRAME_TIMEOUT_MS)
        // Closing before the outbound queue drains would truncate our own last frame.
        awaitTransportIdle("central") { gattLink.isTransportBusy }

        // --- Increment 11: application message envelope + ACK over real BLE ---
        runCentralApplicationRounds(gattLink)

        assertCleanTeardown(Role.CENTRAL, gattLink::close) {
            gattLink.sendFrame(FRAME_TYPE, byteArrayOf(1))
        }
    }

    /**
     * The central is the application-message SENDER. For each round it submits one
     * application envelope (frame type [APP_FRAME_TYPE]) and waits for the receiver's
     * application-level acknowledgement. A received ack means only that the peer
     * application processed the message per this protocol — it is UNAUTHENTICATED and
     * proves nothing about the peer's identity. The duplicate round re-sends the same id
     * and content, which the receiver must not store twice yet must still acknowledge.
     */
    private fun runCentralApplicationRounds(gattLink: G2cGattLink) {
        val smallMsg = AppEnvelope.encodeMessage(APP_SMALL_ID, APP_CONVERSATION_ID, "hello peer")
        sendWhenIdle("app-small", SEND_TIMEOUT_MS) { gattLink.sendFrame(APP_FRAME_TYPE, smallMsg) }
        marker("role=central app=small direction=out kind=message bytes=${smallMsg.size} msg=$APP_SMALL_ID")
        awaitAppAck(APP_SMALL_ID, "small")

        sendWhenIdle("app-dup", SEND_TIMEOUT_MS) { gattLink.sendFrame(APP_FRAME_TYPE, smallMsg) }
        marker("role=central app=duplicate direction=out kind=message msg=$APP_SMALL_ID")
        awaitAppAck(APP_SMALL_ID, "duplicate")

        val largeMsg = AppEnvelope.encodeMessage(APP_LARGE_ID, APP_CONVERSATION_ID, "a".repeat(APP_LARGE_BODY_BYTES))
        assertTrue(
            "the large application envelope must exceed one fragment at every supported MTU",
            largeMsg.size > MAX_SINGLE_FRAGMENT_PAYLOAD,
        )
        assertTrue(
            "the large application envelope must stay within the documented frame bound",
            largeMsg.size <= AppEnvelope.MAX_BYTES,
        )
        sendWhenIdle("app-large", SEND_TIMEOUT_MS) { gattLink.sendFrame(APP_FRAME_TYPE, largeMsg) }
        marker(
            "role=central app=large direction=out kind=message bytes=${largeMsg.size} " +
                "msg=$APP_LARGE_ID fragmented=true",
        )
        awaitAppAck(APP_LARGE_ID, "large")

        awaitTransportIdle("central") { gattLink.isTransportBusy }
    }

    private fun awaitAppAck(messageId: String, what: String) {
        val arrived = signal.await(FRAME_TIMEOUT_MS) { appFrames.size > appReceivedIndex }
        if (!arrived) {
            fail("no inbound application ack for $what within ${FRAME_TIMEOUT_MS}ms; ${diagnostics()}")
        }
        val frame = appFrames[appReceivedIndex]
        appReceivedIndex += 1
        assertEquals("$what ack frame version", G2cGattProtocol.VERSION, frame.version)
        assertEquals("$what ack frame type", APP_FRAME_TYPE, frame.type)
        val env = AppEnvelope.decode(frame.payload)
        assertEquals("$what envelope must be an ack", AppEnvelope.KIND_ACK, env.kind)
        assertEquals("$what ack message id", messageId, env.messageId)
        assertEquals("$what ack conversation id", APP_CONVERSATION_ID, env.conversationId)
        marker("role=central app=$what direction=in kind=ack msg=$messageId state=receivedRemotelyUnverified authenticated=false")
    }

    private fun discoverPeripheral(): BluetoothDevice {
        val scanner = G2cBleDiscovery(context = context, onChanged = { signal.notifyChange() })
        discovery = scanner
        for (attempt in 1..DISCOVERY_ATTEMPTS) {
            if (!scanner.start()) {
                val code = scanner.errorCode ?: "unknown"
                if (code == "adapter_unavailable" || scanner.state == "unsupported") {
                    marker("role=central RESULT=INAPPLICABLE capability=$code")
                    Assume.assumeTrue("This device cannot scan for the G2-C service ($code).", false)
                    fail("unreachable: assumption should have skipped this test")
                }
                fail(
                    "discovery did not start: state=${scanner.state} error=$code; ${diagnostics()} " +
                        permissionHint(Role.CENTRAL),
                )
            }
            marker("role=central phase=scan attempt=$attempt")
            val found = signal.await(DISCOVERY_ATTEMPT_TIMEOUT_MS) { scanner.results().isNotEmpty() }
            val token = scanner.results().firstOrNull()
            if (found && token != null) {
                val device = scanner.take(token)
                assertNotNull("the discovery token expired before it could be used", device)
                marker("role=central phase=candidate-found attempt=$attempt")
                return device!!
            }
            scanner.stop("scan_timeout")
            marker("role=central phase=scan-empty attempt=$attempt")
        }
        // JUnit's `fail(String)` is declared `void`, so Kotlin sees it as returning Unit and cannot
        // know that it never returns. A function that must produce a value therefore has to end in
        // a throwing expression; `Assert.fail` throws exactly this type, so the failure is reported
        // identically.
        throw AssertionError(
            "no G2-C advertiser was discovered after $DISCOVERY_ATTEMPTS attempts. Start the peripheral " +
                "role first and keep both devices within about a metre. On API 23..30 scanning also " +
                "needs Location granted AND Location services enabled. ${diagnostics()} " +
                permissionHint(Role.CENTRAL),
        )
    }

    // --- teardown ------------------------------------------------------------------------

    private fun assertCleanTeardown(role: Role, close: () -> Unit, sendAfterClose: () -> Boolean) {
        assertFalse(
            "transport must never report authentication; G2-C has no authenticated state",
            snapshots.lastOrNull()?.isAuthenticated ?: false,
        )
        closedFlag.set(true)
        close()
        // Proving the *absence* of late frames needs an observation window. Every other wait in
        // this test is woken by a real callback or latch; this one is bounded and short.
        SystemClock.sleep(QUIET_WINDOW_MS)
        assertEquals("frames were delivered after teardown", 0, lateFrames.get())
        assertFalse("sendFrame must refuse after teardown", sendAfterClose())
        marker("role=${role.arg} phase=teardown late_frames=0 send_refused=true")
        marker("role=${role.arg} RESULT=PASS inbound=${receivedIndex} authenticated=false")
    }

    // --- transport plumbing ----------------------------------------------------------------

    private fun onState(snapshot: G2cLinkSnapshot) {
        snapshots.add(snapshot)
        signal.notifyChange()
    }

    private fun onFrame(frame: G2cGattProtocol.Frame) {
        if (closedFlag.get()) {
            lateFrames.incrementAndGet()
            return
        }
        val received = ReceivedFrame(frame.version, frame.type, frame.payload.copyOf())
        if (frame.type == APP_FRAME_TYPE) {
            // Application envelope: kept apart from the diagnostic frames so the
            // existing `inbound=2` ping-pong accounting is never disturbed.
            appFrames.add(received)
        } else {
            frames.add(received)
        }
        signal.notifyChange()
    }

    private fun onEvent(code: String, detail: String?) {
        val line = if (detail.isNullOrEmpty()) code else "$code:$detail"
        // Increment 7B-3 diagnostics: mirror every transport event into the per-device logcat
        // capture (the runner reads it with -s G2cTwoDevice:I). Values are bounded by
        // construction (statuses, indices, sizes, counts; never payload bytes); the line is
        // capped. `t=` in the detail is device-local monotonic milliseconds — only same-device
        // ordering is meaningful, cross-device correlation needs the logcat wall-clock prefix.
        Log.i(TAG, "event ${line.take(MAX_EVENT_CHARS)}".take(MAX_MARKER_CHARS))
        if (events.size < MAX_RECORDED_EVENTS) {
            events.add(line.take(MAX_EVENT_CHARS))
        }
        signal.notifyChange()
    }

    private fun awaitReady(what: String, timeoutMs: Long) {
        val settled = signal.await(timeoutMs) {
            val last = snapshots.lastOrNull()
            last != null && (
                last.state == G2cLinkState.SERVICE_READY ||
                    isTerminalFailure(last.state) ||
                    droppedAfterReady()
                )
        }
        if (snapshots.lastOrNull()?.state?.let(::isTerminalFailure) == true) {
            fail("$what failed before becoming ready: ${diagnostics()}")
        }
        if (droppedAfterReady()) {
            fail("$what was lost after a transport state was reached: ${diagnostics()}")
        }
        if (!settled) fail("timed out after ${timeoutMs}ms waiting for $what; ${diagnostics()}")
        assertEquals("$what did not end at SERVICE_READY", G2cLinkState.SERVICE_READY, snapshots.lastOrNull()?.state)
    }

    private fun awaitFrame(what: String, expected: ByteArray, timeoutMs: Long) {
        val arrived = signal.await(timeoutMs) { frames.size > receivedIndex }
        if (!arrived) {
            fail(
                "no inbound $what frame within ${timeoutMs}ms; expected payload ${expected.size} bytes; " +
                    diagnostics(),
            )
        }
        val frame = frames[receivedIndex]
        receivedIndex += 1
        assertEquals("$what frame version", G2cGattProtocol.VERSION, frame.version)
        assertEquals("$what frame type", FRAME_TYPE, frame.type)
        assertEquals("$what frame payload length", expected.size, frame.payload.size)
        assertArrayEquals("$what frame payload bytes", expected, frame.payload)
        marker("frame=$what direction=in bytes=${frame.payload.size} match=true")
    }

    /**
     * The pair is only a result when both halves run: a peripheral that is still waiting for the
     * central to close must say so instead of passing on a one-sided run.
     */
    private fun awaitPeerTeardown() {
        val closed = signal.await(PEER_TEARDOWN_TIMEOUT_MS) { droppedAfterReady() }
        if (!closed) {
            fail(
                "the central did not close within ${PEER_TEARDOWN_TIMEOUT_MS}ms. Both roles must run " +
                    "concurrently on two devices; a one-sided run is not a two-device result. " +
                    diagnostics(),
            )
        }
        marker("phase=peer-closed")
    }

    private fun awaitTransportIdle(role: String, busy: () -> Boolean) {
        val idle = signal.await(DRAIN_TIMEOUT_MS) { !busy() }
        if (!idle) fail("$role outbound frame did not drain within ${DRAIN_TIMEOUT_MS}ms; ${diagnostics()}")
    }

    /** A busy queue is retried; a session that has failed stops the retry with the real state. */
    private fun sendWhenIdle(what: String, timeoutMs: Long, send: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + timeoutMs
        while (SystemClock.elapsedRealtime() < deadline) {
            if (send()) return
            if (snapshots.lastOrNull()?.state?.let(::isTerminalFailure) == true) break
            SystemClock.sleep(RETRY_INTERVAL_MS)
        }
        fail("could not queue the $what frame within ${timeoutMs}ms; ${diagnostics()}")
    }

    private fun assertSingleFragmentIsImpossible(payloadBytes: Int) {
        assertEquals(
            "the reassembly round must use the full protocol payload",
            G2cGattProtocol.MAX_PAYLOAD_BYTES,
            payloadBytes,
        )
        val frameBytes = payloadBytes + G2cGattProtocol.HEADER_BYTES
        assertEquals("protocol frame size", G2cGattProtocol.MAX_FRAME_BYTES, frameBytes)
        // 517 is the coercion ceiling in both G2cGattLink.onMtuChanged and
        // G2cGattServer.onMtuChanged, so the largest ATT value is 514 bytes and the fragment
        // header takes nine of those.
        val largestPiece = (MAX_NEGOTIATED_MTU - ATT_HEADER_BYTES) - G2cFragmentation.HEADER_BYTES
        assertTrue(
            "a $frameBytes-byte frame must fragment at every supported MTU; the largest possible " +
                "single piece is $largestPiece bytes",
            frameBytes > largestPiece,
        )
    }

    // --- preconditions ----------------------------------------------------------------------

    private fun requireTransportPreconditions(role: Role) {
        assertTrue(
            "this device reports no BLE feature; the G2-C test transport needs android.hardware.bluetooth_le",
            context.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE),
        )
        val missing = requiredPermissions(role).filter { permission ->
            Build.VERSION.SDK_INT >= 23 &&
                context.checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED
        }
        assertTrue(
            "missing runtime permission(s) ${missing.joinToString(",")}. Grant them without changing " +
                "app code, then re-run: " + missing.joinToString(" ; ") {
                    "adb shell pm grant ${context.packageName} $it"
                },
            missing.isEmpty(),
        )
        val adapter = try {
            (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
        } catch (_: RuntimeException) {
            null
        }
        assertNotNull("this device exposes no Bluetooth adapter", adapter)
        val enabled = try {
            adapter!!.isEnabled
        } catch (_: SecurityException) {
            null
        }
        assertTrue(
            "Bluetooth is off or its state is not readable; enable Bluetooth on this device",
            enabled == true,
        )
    }

    /**
     * Mirrors the operation-scoped mapping in `G2cBleManager`: API 23..30 keeps the legacy
     * install-time permissions and needs foreground Location only for scanning; API 31+ needs the
     * three runtime Bluetooth permissions. The test never grants anything and never changes the
     * production permission logic, so a mismatch still surfaces as `permission_required`.
     */
    private fun requiredPermissions(role: Role): List<String> {
        if (Build.VERSION.SDK_INT < 23) return emptyList()
        if (Build.VERSION.SDK_INT >= 31) {
            return when (role) {
                Role.PERIPHERAL -> listOf(
                    Manifest.permission.BLUETOOTH_CONNECT,
                    Manifest.permission.BLUETOOTH_ADVERTISE,
                )
                Role.CENTRAL -> listOf(
                    Manifest.permission.BLUETOOTH_SCAN,
                    Manifest.permission.BLUETOOTH_CONNECT,
                )
            }
        }
        return if (role == Role.CENTRAL) listOf(Manifest.permission.ACCESS_FINE_LOCATION) else emptyList()
    }

    private fun permissionHint(role: Role): String =
        requiredPermissions(role).joinToString(" ; ") {
            "adb shell pm grant ${context.packageName} $it"
        }.ifEmpty { "no runtime permission is required at this API level" }

    // --- reporting --------------------------------------------------------------------------

    private fun marker(line: String) = Log.i(TAG, line.take(MAX_MARKER_CHARS))

    private fun diagnostics(): String {
        val last = snapshots.lastOrNull()
        val observed = frames.joinToString(",") { "${it.type}:${it.payload.size}" }.ifEmpty { "none" }
        val tail = events.takeLast(MAX_REPORTED_EVENTS).joinToString("|").ifEmpty { "none" }
        return "state=${last?.state ?: "none"} error=${last?.errorCode ?: "none"} " +
            "frames=[$observed] events=[$tail]"
    }

    private fun isTerminalFailure(state: G2cLinkState): Boolean =
        state == G2cLinkState.CONNECTION_FAILED ||
            state == G2cLinkState.PERMISSION_DENIED ||
            state == G2cLinkState.UNSUPPORTED ||
            state == G2cLinkState.TIMED_OUT ||
            state == G2cLinkState.PROTOCOL_ERROR

    /** A disconnect that follows a real transport state is a failure; the initial one is not. */
    private fun droppedAfterReady(): Boolean {
        var reached = false
        for (snapshot in snapshots) {
            when (snapshot.state) {
                G2cLinkState.CONNECTED_UNAUTHENTICATED, G2cLinkState.SERVICE_READY -> reached = true
                G2cLinkState.DISCONNECTED -> if (reached) return true
                else -> Unit
            }
        }
        return false
    }

    private class ReceivedFrame(val version: Int, val type: Int, val payload: ByteArray)

    private companion object {
        /** Twelve characters: inside the 23-character tag limit that older releases enforce. */
        const val TAG = "G2cTwoDevice"
        const val ROLE_ARGUMENT = "g2cRole"
        const val MAX_NEGOTIATED_MTU = 517
        const val ATT_HEADER_BYTES = 3

        // Increment 11 application-envelope scenario identifiers.
        const val APP_CONVERSATION_ID = "c1"
        const val APP_SMALL_ID = "appsmall"
        const val APP_LARGE_ID = "applarge"
        // 506-byte envelope (6 fixed + 8 id + 2 conv + 490 body): exceeds the largest single
        // fragment payload at every supported MTU, so the large app message must fragment.
        const val APP_LARGE_BODY_BYTES = 490
        const val MAX_SINGLE_FRAGMENT_PAYLOAD = 505

        const val SUBSCRIBE_TIMEOUT_MS = 90_000L
        const val READY_TIMEOUT_MS = 45_000L
        const val FRAME_TIMEOUT_MS = 30_000L
        const val LARGE_FRAME_TIMEOUT_MS = 45_000L
        const val SEND_TIMEOUT_MS = 30_000L
        const val DRAIN_TIMEOUT_MS = 30_000L
        const val DISCOVERY_ATTEMPT_TIMEOUT_MS = 25_000L
        const val DISCOVERY_ATTEMPTS = 3
        const val QUIET_WINDOW_MS = 1_500L
        const val PEER_TEARDOWN_TIMEOUT_MS = 20_000L
        const val RETRY_INTERVAL_MS = 20L

        const val MAX_RECORDED_EVENTS = 64
        /** Failure output carries the MTU/write/timeout events that explain a transport deadline; 6 was too few. */
        const val MAX_REPORTED_EVENTS = 24
        const val MAX_EVENT_CHARS = 96
        const val MAX_MARKER_CHARS = 200
    }
}

/** Explicit roles: one per device, selected by the `g2cRole` instrumentation argument. */
private enum class Role(val arg: String) {
    PERIPHERAL("peripheral"),
    CENTRAL("central"),
}

/**
 * Five bytes, so the frame is nine bytes and fits in a single fragment even at MTU 23, where one
 * fragment carries at most `(23 - 3) - 9 = 11` payload bytes. Round one is therefore independent
 * of whether MTU negotiation has settled on either side.
 */
private fun smallPayload(role: Role): ByteArray = "g2c-${role.arg.first()}".toByteArray(Charsets.UTF_8)

/** Deterministic, role-distinct bytes; 512 is the protocol payload ceiling. */
private fun largePayload(role: Role): ByteArray {
    val seed = if (role == Role.PERIPHERAL) 31 else 17
    val offset = if (role == Role.PERIPHERAL) 7 else 3
    return ByteArray(LARGE_PAYLOAD_BYTES) { index -> ((index * seed + offset) and 0xFF).toByte() }
}

/**
 * Kotlin mirror of the Dart `G2dMessageEnvelopeCodec` byte layout, used ONLY by this test so the
 * physical run carries the exact application envelope the production Dart transport bridge uses
 * (frame type 40). It is deliberately a faithful copy — same field order, same big-endian lengths,
 * same strict validation — so a passing round-trip here means both implementations agree on the
 * wire. An envelope is an UNAUTHENTICATED, UNENCRYPTED application protocol signal; nothing in it
 * identifies or authenticates a peer, and no field may be trusted.
 *
 * ```text
 * byte 0        version (= 1)
 * byte 1        kind    (= 1 message, 2 ack)
 * byte 2        messageId length L (1..64)
 * next L bytes  messageId (UTF-8, ^[a-z0-9]+$)
 * byte          conversationId length M (1..64)
 * next M bytes  conversationId (UTF-8, ^[a-z0-9]+$)
 * [message only] 2 bytes body byte-length B (big-endian, >=1)
 * [message only] B bytes UTF-8 body
 * ```
 */
private object AppEnvelope {
    const val VERSION = 1
    const val KIND_MESSAGE = 1
    const val KIND_ACK = 2
    const val MAX_BYTES = 512
    const val MAX_ID = 64
    private val idPattern = Regex("^[a-z0-9]+$")

    data class Decoded(val kind: Int, val messageId: String, val conversationId: String, val body: String?)

    fun encodeMessage(messageId: String, conversationId: String, body: String): ByteArray {
        val mi = validateId(messageId)
        val ci = validateId(conversationId)
        val mb = body.toByteArray(Charsets.UTF_8)
        require(mb.isNotEmpty()) { "message body must not be empty" }
        val out = java.io.ByteArrayOutputStream()
        out.write(VERSION)
        out.write(KIND_MESSAGE)
        out.write(mi.size); out.write(mi)
        out.write(ci.size); out.write(ci)
        out.write((mb.size shr 8) and 0xFF)
        out.write(mb.size and 0xFF)
        out.write(mb)
        return finish(out)
    }

    fun encodeAck(messageId: String, conversationId: String): ByteArray {
        val mi = validateId(messageId)
        val ci = validateId(conversationId)
        val out = java.io.ByteArrayOutputStream()
        out.write(VERSION)
        out.write(KIND_ACK)
        out.write(mi.size); out.write(mi)
        out.write(ci.size); out.write(ci)
        return finish(out)
    }

    fun decode(bytes: ByteArray): Decoded {
        if (bytes.isEmpty() || bytes.size > MAX_BYTES) throw IllegalArgumentException("envelope size out of range")
        var offset = 0
        fun readByte(): Int {
            if (offset >= bytes.size) throw IllegalArgumentException("envelope truncated")
            return bytes[offset++].toInt() and 0xFF
        }
        val version = readByte()
        if (version != VERSION) throw IllegalArgumentException("unsupported envelope version $version")
        val kind = readByte()
        if (kind != KIND_MESSAGE && kind != KIND_ACK) throw IllegalArgumentException("unknown envelope kind $kind")
        val messageId = readId(::readByte, ::readByte)
        val conversationId = readId(::readByte, ::readByte)
        if (kind == KIND_ACK) {
            if (offset != bytes.size) throw IllegalArgumentException("trailing bytes after ack")
            return Decoded(kind, messageId, conversationId, null)
        }
        val hi = readByte()
        val lo = readByte()
        val bodyLength = (hi shl 8) or lo
        if (bodyLength < 1 || offset + bodyLength > bytes.size) throw IllegalArgumentException("invalid body length")
        val bodyBytes = bytes.copyOfRange(offset, offset + bodyLength)
        offset += bodyLength
        if (offset != bytes.size) throw IllegalArgumentException("trailing bytes after message")
        val body = String(bodyBytes, Charsets.UTF_8)
        if (body.isEmpty()) throw IllegalArgumentException("empty body")
        return Decoded(kind, messageId, conversationId, body)
    }

    private fun readId(readLength: () -> Int, readBytes: () -> Int): String {
        val length = readLength()
        if (length < 1 || length > MAX_ID) throw IllegalArgumentException("id length out of range")
        val raw = ByteArray(length) { readBytes().toByte() }
        val value = String(raw, Charsets.UTF_8)
        if (!idPattern.matches(value)) throw IllegalArgumentException("malformed id")
        return value
    }

    private fun validateId(id: String): ByteArray {
        if (id.isEmpty() || id.length > MAX_ID || !idPattern.matches(id)) {
            throw IllegalArgumentException("an envelope id is a short lowercase identifier")
        }
        return id.toByteArray(Charsets.UTF_8)
    }

    private fun finish(out: java.io.ByteArrayOutputStream): ByteArray {
        val bytes = out.toByteArray()
        if (bytes.size > MAX_BYTES) throw IllegalArgumentException("encoded envelope exceeds the frame bound")
        return bytes
    }
}

/**
 * Condition wait used by every assertion in this file.
 *
 * Wakes on a real transport callback, and re-evaluates at most every 50 ms so conditions that flip
 * without a callback (the outbound-drain flags) are still observed within a bounded time.
 */
private class Signal {
    private val lock = ReentrantLock()
    private val changed = lock.newCondition()

    fun notifyChange() {
        lock.lock()
        try {
            changed.signalAll()
        } finally {
            lock.unlock()
        }
    }

    fun await(timeoutMs: Long, condition: () -> Boolean): Boolean {
        val deadline = SystemClock.elapsedRealtime() + timeoutMs
        lock.lock()
        try {
            while (!condition()) {
                val remaining = deadline - SystemClock.elapsedRealtime()
                if (remaining <= 0L) return false
                try {
                    changed.await(minOf(remaining, SLICE_MS), TimeUnit.MILLISECONDS)
                } catch (interrupted: InterruptedException) {
                    Thread.currentThread().interrupt()
                    throw AssertionError("interrupted while waiting for a transport event")
                }
            }
            return true
        } finally {
            lock.unlock()
        }
    }

    private companion object {
        const val SLICE_MS = 50L
    }
}
