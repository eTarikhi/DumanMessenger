import 'dart:async';
import 'dart:typed_data';

import '../ble/g2c_ble_bridge.dart';
import '../ble/g2c_ble_status.dart';
import '../ble/g2c_frame_channel.dart';

/// G2-C frame type reserved for the application message envelope.
///
/// The existing diagnostic/test exchange uses type `1` (`FRAME_TYPE` in the
/// instrumented test and the G2-C screen). This application type is deliberately
/// distinct so the diagnostic contract is never affected: the transport fragments and
/// reassembles any payload up to the 512-byte frame bound regardless of type, and the
/// envelope's own kind byte distinguishes a message from an ack. No wire format,
/// MTU, fragmentation or generation behaviour is changed by carrying this type.
const int g2dAppFrameType = 40;

/// Outcome of handing one encoded envelope to the transport. This is *local transport*
/// acceptance only; none of these values mean the peer received anything.
enum G2dSendResult {
  /// The local GATT write/notification was accepted and queued for transmission.
  accepted,

  /// A frame is already in flight (single-in-flight); the caller may retry shortly.
  busy,

  /// No usable link/role right now; nothing was submitted.
  unavailable,

  /// The link is down; nothing was submitted.
  disconnected,

  /// The transport rejected or failed the submission.
  failed,
}

/// The minimal transport contract the delivery service needs. Keeping it abstract lets
/// the whole send / receive / ack / dedup / retry protocol be tested deterministically
/// without a device, and prevents the diagnostic screen from becoming the production
/// architecture by accident.
abstract interface class G2dMessageTransport {
  /// Whether a submission can be attempted right now (ready role + subscribed peer).
  bool get isReady;

  /// Submits one already-encoded envelope. Completes once the local transport has
  /// accepted, rejected, or reported the queue state — never waits for the peer.
  Future<G2dSendResult> send(Uint8List envelope);

  /// Inbound envelope bytes for the application frame type. Malformed or non-application
  /// frames are filtered out by the implementation; the delivery service decodes strictly.
  Stream<Uint8List> get inboundEnvelopes;

  /// Readiness *transitions* (`true` when the link becomes usable, `false` when it drops).
  /// A delivery subscribes to invalidate in-flight attempts and timers on a drop, so a
  /// stale attempt can never advance a message across a link boundary. Not a delivery signal.
  Stream<bool> get linkUp;
}

/// Bridges [G2dMessageTransport] onto the Android G2-C transport.
///
/// It owns exactly one inbound frame subscription and reads the current readiness from
/// the status stream. It is unauthenticated and unencrypted: a ready transport proves a
/// local GATT link only.
class G2cBleMessageTransport implements G2dMessageTransport {
  G2cBleMessageTransport(this._api);

  final G2cBleApi _api;

  G2cBleStatus _latest = const G2cBleStatus(
    state: G2cLinkState.disconnected,
    authenticated: false,
    testOnly: true,
  );
  bool _wasReady = false;
  StreamSubscription<G2cBleStatus>? _statusSub;
  StreamSubscription<G2cLinkFrame>? _frameSub;
  final StreamController<Uint8List> _inbound =
      StreamController<Uint8List>.broadcast();
  // Emits only on a readiness *transition*, so a delivery can invalidate in-flight
  // attempts/timers when the link actually drops (and re-arm on recovery). Bounded and
  // broadcast: each open conversation subscribes to the same app-level link state.
  final StreamController<bool> _linkUp = StreamController<bool>.broadcast();

  void start() {
    _statusSub ??= _api.watchStatus().listen(
      (G2cBleStatus status) {
        _latest = status;
        final bool ready = isReady;
        if (ready != _wasReady) {
          _wasReady = ready;
          _linkUp.add(ready);
        }
      },
      onError: (Object _) {},
    );
    _frameSub ??= _api.watchFrames().listen(
      (G2cLinkFrame frame) {
        if (frame.type != g2dAppFrameType) return; // diagnostic / other types: ignored.
        _inbound.add(frame.payloadCopy());
      },
      onError: (Object _) {},
    );
  }

  Future<void> dispose() async {
    await _statusSub?.cancel();
    _statusSub = null;
    await _frameSub?.cancel();
    _frameSub = null;
    await _inbound.close();
    await _linkUp.close();
  }

  @override
  bool get isReady {
    // Central role: service ready. Server role: a subscribed peer is present.
    if (_latest.state == G2cLinkState.serviceReady) return true;
    return _latest.serverRunning &&
        _latest.serverClientConnected &&
        _latest.serverSubscriptionReady;
  }

  @override
  Future<G2dSendResult> send(Uint8List envelope) async {
    final G2cBleStatus result = await _api.sendTestFrame(g2dAppFrameType, envelope);
    if (result.operationError == null && result.errorCode == null &&
        result.transportOutcome == G2cTransportOutcome.queued) {
      return G2dSendResult.accepted;
    }
    return switch (result.operationError) {
      'busy' => G2dSendResult.busy,
      'disconnected' => G2dSendResult.disconnected,
      'transport_unavailable' => G2dSendResult.unavailable,
      null => result.transportOutcome == G2cTransportOutcome.queued
          ? G2dSendResult.accepted
          : G2dSendResult.failed,
      _ => G2dSendResult.failed,
    };
  }

  @override
  Stream<Uint8List> get inboundEnvelopes => _inbound.stream;

  @override
  Stream<bool> get linkUp => _linkUp.stream;
}
