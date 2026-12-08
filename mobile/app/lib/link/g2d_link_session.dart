import 'dart:math';

import 'package:flutter/foundation.dart';

import '../ble/g2c_ble_status.dart';
import '../ble/g2c_frame_channel.dart';

/// Lifecycle of the Dart-owned G2-D link session.
///
/// This is a *local* record of what the transport did. It never asserts
/// authentication, encryption, trust, or message delivery: a session can reach
/// [G2dLinkSessionState.framesFlowing] while remaining completely unauthenticated
/// and unencrypted.
enum G2dLinkSessionState {
  idle,
  connecting,
  linkUp,
  serviceReady,
  framesFlowing,
  closed,
  failed,
}

/// Immutable view of the session for the UI.
///
/// [sessionId] is a locally generated lifecycle identifier. It is not a secret,
/// not a credential, and never leaves the device.
@immutable
class G2dLinkSessionSnapshot {
  const G2dLinkSessionSnapshot({
    required this.state,
    this.sessionId,
    this.framesReceived = 0,
    this.framesSent = 0,
    this.lastFrameType,
    this.lastFrameCounter,
    this.failureCode,
    this.closeReason,
  });

  const G2dLinkSessionSnapshot.idle()
      : state = G2dLinkSessionState.idle,
        sessionId = null,
        framesReceived = 0,
        framesSent = 0,
        lastFrameType = null,
        lastFrameCounter = null,
        failureCode = null,
        closeReason = null;

  final G2dLinkSessionState state;
  final String? sessionId;
  final int framesReceived;
  final int framesSent;
  final int? lastFrameType;
  final int? lastFrameCounter;
  final String? failureCode;
  final String? closeReason;

  /// Permanently false in this build: no handshake, key agreement, or peer
  /// verification exists at the link layer, so no session may claim security.
  bool get authenticated => false;

  bool get isActive =>
      state == G2dLinkSessionState.connecting ||
      state == G2dLinkSessionState.linkUp ||
      state == G2dLinkSessionState.serviceReady ||
      state == G2dLinkSessionState.framesFlowing;

  @override
  bool operator ==(Object other) =>
      other is G2dLinkSessionSnapshot &&
      other.state == state &&
      other.sessionId == sessionId &&
      other.framesReceived == framesReceived &&
      other.framesSent == framesSent &&
      other.lastFrameType == lastFrameType &&
      other.lastFrameCounter == lastFrameCounter &&
      other.failureCode == failureCode &&
      other.closeReason == closeReason;

  @override
  int get hashCode => Object.hash(
        state,
        sessionId,
        framesReceived,
        framesSent,
        lastFrameType,
        lastFrameCounter,
        failureCode,
        closeReason,
      );

  @override
  String toString() => 'G2dLinkSessionSnapshot(state: ${state.name}, '
      'sessionId: ${sessionId ?? 'none'}, received: $framesReceived, '
      'sent: $framesSent, failure: ${failureCode ?? 'none'})';
}

/// Drives the link session from transport facts only.
///
/// Rules that this class deliberately enforces:
/// * a session id is minted from a CSPRNG for every connection and is never
///   reused, including after a reconnect;
/// * frame payloads are never retained — only counters, type, and counter
///   values are recorded;
/// * pause/disconnect/protocol errors tear the session down, and duplicate
///   lifecycle events are idempotent;
/// * `authenticated` is always false and no peer identity or key material is
///   read, written, or derived here.
class G2dLinkSession extends ChangeNotifier {
  G2dLinkSession({Random? random}) : _random = random ?? Random.secure();

  /// 128-bit identifiers, rendered as 32 lowercase hex characters.
  static const int sessionIdBytes = 16;

  /// Bound on re-draw attempts so a broken RNG fails closed instead of
  /// reusing an identifier.
  static const int _maxIdAttempts = 8;

  final Random _random;
  G2dLinkSessionSnapshot _snapshot = const G2dLinkSessionSnapshot.idle();
  int? _lastFrameCounter;
  bool _disposed = false;
  bool _backgrounded = false;

  G2dLinkSessionSnapshot get snapshot => _snapshot;

  /// True between [onLifecyclePaused] and [onLifecycleResumed].
  ///
  /// While the app is not in the foreground, transport facts are stale by definition:
  /// native tore the roles down on pause, so anything that still arrives describes a
  /// link that no longer exists.
  bool get isBackgrounded => _backgrounded;

  /// Always false; kept explicit so a caller cannot imply otherwise.
  bool get authenticated => false;

  /// Applies a status fact from the native G2-C channel.
  void onStatus(G2cBleStatus status) {
    if (_disposed) return;
    // The status decoder already refuses this, but the session must fail closed
    // even if a future native change ever reports it.
    if (status.authenticated) {
      _fail('native_authentication_claim');
      return;
    }
    // Foreground-only policy: a status fact that reaches Dart while the app is
    // backgrounded describes a torn-down link. It is discarded, never allowed to
    // reopen or advance the closed record, and never triggers a reconnect.
    if (_backgrounded) return;
    switch (status.state) {
      case G2cLinkState.discovered:
        // A candidate reference is not a session event.
        return;
      case G2cLinkState.connecting:
        _beginConnection();
        return;
      case G2cLinkState.connectedUnauthenticated:
        _beginConnection();
        _advance(G2dLinkSessionState.linkUp);
        return;
      case G2cLinkState.serviceReady:
        _advance(G2dLinkSessionState.serviceReady);
        return;
      case G2cLinkState.disconnecting:
        _teardown('disconnecting');
        return;
      case G2cLinkState.disconnected:
        _teardown('disconnected');
        return;
      case G2cLinkState.authenticating:
      case G2cLinkState.authenticated:
        // Authentication does not exist at this layer; never accept the claim.
        _fail('authentication_not_available');
        return;
      case G2cLinkState.connectionFailed:
      case G2cLinkState.permissionDenied:
      case G2cLinkState.timedOut:
      case G2cLinkState.protocolError:
      case G2cLinkState.unsupported:
      case G2cLinkState.channelUnavailable:
        _fail(status.errorCode ?? 'link_failure');
        return;
    }
  }

  /// Applies one decoded inbound frame.
  ///
  /// Payload bytes are ignored beyond their length; only the type and the
  /// per-connection counter are retained.
  void onFrame(G2cLinkFrame frame) {
    if (_disposed) return;
    // A frame cannot legitimately arrive while the app is backgrounded.
    if (_backgrounded) return;
    if (!_snapshot.isActive) {
      // A closed or failed session keeps its final record: a late frame from a
      // torn-down connection must not resurrect or rewrite it.
      if (_snapshot.state == G2dLinkSessionState.closed ||
          _snapshot.state == G2dLinkSessionState.failed) {
        return;
      }
      // A frame with no session at all is anomalous: refuse it, do not drop it.
      _fail('frame_without_session');
      return;
    }
    final previous = _lastFrameCounter;
    if (previous != null && frame.counter <= previous) {
      // Duplicate or out-of-order counters would corrupt the local record.
      _fail('frame_counter_regression');
      return;
    }
    _lastFrameCounter = frame.counter;
    _publish(_snapshot.copyState(G2dLinkSessionState.framesFlowing,
      framesReceived: _snapshot.framesReceived + 1,
      lastFrameType: frame.type,
      lastFrameCounter: frame.counter,
    ));
  }

  /// Surfaces a frame-pipe failure (malformed event, oversized payload, or a
  /// missing native listener). The session tears down instead of continuing on a
  /// pipe that cannot be trusted to be complete.
  void onFrameError(Object error) {
    if (_disposed) return;
    // Same stale-event rule as [onStatus]: a paused app has no live frame pipe.
    if (_backgrounded) return;
    _fail(error is G2cFrameChannelException ? error.code : 'frame_channel_error');
  }

  /// Counts a locally queued test frame. This is not delivery evidence.
  void noteFrameSent() {
    if (_disposed) return;
    if (_backgrounded) return;
    if (!_snapshot.isActive || _snapshot.state == G2dLinkSessionState.connecting) {
      return;
    }
    _publish(_snapshot.copyState(G2dLinkSessionState.framesFlowing,
      framesSent: _snapshot.framesSent + 1,
    ));
  }

  /// Foreground-only BLE policy: leaving the foreground ends the session.
  void onLifecyclePaused() {
    if (_disposed) return;
    _backgrounded = true;
    _teardown('foreground_required');
  }

  /// Returning to the foreground opens a fresh observation window: the previous
  /// session record is dropped so a ready link cannot resurrect its identifier or
  /// its counters. Failures are kept visible until a new connection starts.
  ///
  /// No connection is attempted here. A new session requires a new legitimate
  /// transport lifecycle event, so resuming never reconnects on its own.
  void onLifecycleResumed() {
    if (_disposed) return;
    _backgrounded = false;
    if (_snapshot.state != G2dLinkSessionState.closed) return;
    _lastFrameCounter = null;
    _publish(const G2dLinkSessionSnapshot.idle());
  }

  /// Explicit local teardown; idempotent.
  void close({String reason = 'closed_by_ui'}) {
    if (_disposed) return;
    _teardown(reason);
  }

  void _beginConnection() {
    if (_snapshot.isActive) {
      // Duplicate or repeated events for the session already in progress.
      return;
    }
    final sessionId = _newSessionId();
    if (sessionId == null) {
      _fail('session_id_generation_failed');
      return;
    }
    _lastFrameCounter = null;
    _publish(G2dLinkSessionSnapshot(
      state: G2dLinkSessionState.connecting,
      sessionId: sessionId,
    ));
  }

  /// Moves forward along the state ladder without ever regressing, so a late
  /// duplicate event cannot undo a newer state within the same session.
  void _advance(G2dLinkSessionState next) {
    if (!_snapshot.isActive) {
      // A closed session is final: a late duplicate of an old transport state
      // must never reopen it. For an observed ready transport with no local
      // record (for example the first status after a resume) start one.
      if (_snapshot.state == G2dLinkSessionState.closed) return;
      if (next != G2dLinkSessionState.linkUp &&
          next != G2dLinkSessionState.serviceReady) {
        return;
      }
      final sessionId = _newSessionId();
      if (sessionId == null) {
        _fail('session_id_generation_failed');
        return;
      }
      _lastFrameCounter = null;
      _publish(G2dLinkSessionSnapshot(state: next, sessionId: sessionId));
      return;
    }
    final current = _stateRank(_snapshot.state);
    if (_stateRank(next) <= current) return;
    _publish(_snapshot.copyState(next));
  }

  void _teardown(String reason) {
    if (!_snapshot.isActive) return;
    _publish(_snapshot.copyState(
      G2dLinkSessionState.closed,
      closeReason: reason,
    ));
  }

  void _fail(String code) {
    if (!_snapshot.isActive &&
        _snapshot.state == G2dLinkSessionState.failed &&
        _snapshot.failureCode == code) {
      return;
    }
    _publish(_snapshot.copyState(
      G2dLinkSessionState.failed,
      failureCode: code,
    ));
  }

  void _publish(G2dLinkSessionSnapshot next) {
    if (_disposed || next == _snapshot) return;
    _snapshot = next;
    notifyListeners();
  }

  String? _newSessionId() {
    final previous = _snapshot.sessionId;
    for (var attempt = 0; attempt < _maxIdAttempts; attempt += 1) {
      final bytes = Uint8List(sessionIdBytes);
      for (var index = 0; index < bytes.length; index += 1) {
        bytes[index] = _random.nextInt(256);
      }
      final id = bytes
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      if (id != previous && id != _snapshot.sessionId) return id;
    }
    return null;
  }

  static int _stateRank(G2dLinkSessionState state) => switch (state) {
        G2dLinkSessionState.idle => 0,
        G2dLinkSessionState.connecting => 1,
        G2dLinkSessionState.linkUp => 2,
        G2dLinkSessionState.serviceReady => 3,
        G2dLinkSessionState.framesFlowing => 4,
        G2dLinkSessionState.closed => 5,
        G2dLinkSessionState.failed => 5,
      };

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

extension on G2dLinkSessionSnapshot {
  G2dLinkSessionSnapshot copyState(
    G2dLinkSessionState next, {
    int? framesReceived,
    int? framesSent,
    int? lastFrameType,
    int? lastFrameCounter,
    String? failureCode,
    String? closeReason,
  }) =>
      G2dLinkSessionSnapshot(
        state: next,
        sessionId: sessionId,
        framesReceived: framesReceived ?? this.framesReceived,
        framesSent: framesSent ?? this.framesSent,
        lastFrameType: lastFrameType ?? this.lastFrameType,
        lastFrameCounter: lastFrameCounter ?? this.lastFrameCounter,
        // A live state clears stale failure/close reasons.
        failureCode: next == G2dLinkSessionState.failed
            ? (failureCode ?? this.failureCode)
            : null,
        closeReason: next == G2dLinkSessionState.closed
            ? (closeReason ?? this.closeReason)
            : null,
      );
}
