import 'dart:typed_data';

import 'package:duman_messenger/ble/g2c_ble_status.dart';
import 'package:duman_messenger/ble/g2c_frame_channel.dart';
import 'package:duman_messenger/link/g2d_link_session.dart';
import 'package:flutter_test/flutter_test.dart';

G2cBleStatus _status(
  G2cLinkState state, {
  String? errorCode,
  bool authenticated = false,
}) =>
    G2cBleStatus(
      state: state,
      authenticated: authenticated,
      testOnly: true,
      errorCode: errorCode,
    );

G2cLinkFrame _frame({
  int type = 1,
  int counter = 1,
  List<int> payload = const <int>[1, 2, 3],
  String role = 'client',
}) =>
    decodeG2cLinkFrame(<String, Object?>{
      'role': role,
      'type': type,
      'counter': counter,
      'payload': Uint8List.fromList(payload),
    });

final RegExp _sessionIdPattern = RegExp(r'^[0-9a-f]{32}$');

void main() {
  test('starts idle with no identifier and never claims authentication', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    expect(session.snapshot.state, G2dLinkSessionState.idle);
    expect(session.snapshot.sessionId, isNull);
    expect(session.snapshot.framesReceived, 0);
    expect(session.snapshot.framesSent, 0);
    expect(session.snapshot.authenticated, isFalse);
    expect(session.authenticated, isFalse);
  });

  test('connecting mints a 128-bit identifier and zeroes the counters', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));

    final snapshot = session.snapshot;
    expect(snapshot.state, G2dLinkSessionState.connecting);
    expect(snapshot.sessionId, isNotNull);
    expect(snapshot.sessionId, matches(_sessionIdPattern));
    expect(snapshot.sessionId!.length, 32);
    expect(snapshot.framesReceived, 0);
    expect(snapshot.framesSent, 0);
    expect(snapshot.authenticated, isFalse);
  });

  test('duplicate connection events keep the same session', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    final id = session.snapshot.sessionId;
    session.onStatus(_status(G2cLinkState.connecting));
    session.onStatus(_status(G2cLinkState.connectedUnauthenticated));

    expect(session.snapshot.sessionId, id);
    expect(session.snapshot.state, G2dLinkSessionState.linkUp);
  });

  test('the ladder advances and never regresses on a late duplicate', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    session.onStatus(_status(G2cLinkState.connectedUnauthenticated));
    expect(session.snapshot.state, G2dLinkSessionState.linkUp);

    session.onStatus(_status(G2cLinkState.serviceReady));
    expect(session.snapshot.state, G2dLinkSessionState.serviceReady);

    // A late duplicate of an earlier state must not undo the newer state.
    session.onStatus(_status(G2cLinkState.connectedUnauthenticated));
    expect(session.snapshot.state, G2dLinkSessionState.serviceReady);

    session.onFrame(_frame(counter: 1));
    expect(session.snapshot.state, G2dLinkSessionState.framesFlowing);
    session.onStatus(_status(G2cLinkState.serviceReady));
    expect(session.snapshot.state, G2dLinkSessionState.framesFlowing);
  });

  test('frames are counted without retaining payload bytes', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    session.onStatus(_status(G2cLinkState.serviceReady));
    session.onFrame(_frame(
      type: 9,
      counter: 1,
      payload: const <int>[0xde, 0xad, 0xbe, 0xef],
    ));
    session.onFrame(_frame(type: 10, counter: 2, payload: const <int>[7, 7, 7]));

    final snapshot = session.snapshot;
    expect(snapshot.framesReceived, 2);
    expect(snapshot.lastFrameType, 10);
    expect(snapshot.lastFrameCounter, 2);
    expect(snapshot.failureCode, isNull);
    // The local record keeps counters and types only.
    expect(snapshot.toString(), isNot(contains('deadbeef')));
    expect(snapshot.authenticated, isFalse);
  });

  test('out-of-order or duplicate counters fail the session', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    session.onStatus(_status(G2cLinkState.serviceReady));
    session.onFrame(_frame(counter: 1));
    session.onFrame(_frame(counter: 2));

    session.onFrame(_frame(counter: 2));

    expect(session.snapshot.state, G2dLinkSessionState.failed);
    expect(session.snapshot.failureCode, 'frame_counter_regression');
    // The rejected frame was not counted.
    expect(session.snapshot.framesReceived, 2);
    expect(session.snapshot.authenticated, isFalse);
  });

  test('disconnect closes the session exactly once', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);
    var notifications = 0;
    session.addListener(() => notifications += 1);

    session.onStatus(_status(G2cLinkState.connecting));
    session.onStatus(_status(G2cLinkState.connectedUnauthenticated));
    session.onStatus(_status(G2cLinkState.disconnected));
    final closed = session.snapshot;
    expect(closed.state, G2dLinkSessionState.closed);
    expect(closed.closeReason, 'disconnected');

    final afterFirstClose = notifications;
    session.onStatus(_status(G2cLinkState.disconnected));
    session.onLifecyclePaused();
    session.close();

    expect(session.snapshot, closed);
    expect(notifications, afterFirstClose);
  });

  test('reconnect mints a new identifier and restarts the counters', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    final firstId = session.snapshot.sessionId;
    session.onStatus(_status(G2cLinkState.serviceReady));
    session.onFrame(_frame(counter: 1));
    session.onFrame(_frame(counter: 2));
    expect(session.snapshot.framesReceived, 2);
    session.onStatus(_status(G2cLinkState.disconnected));

    session.onStatus(_status(G2cLinkState.connecting));
    final secondId = session.snapshot.sessionId;
    expect(secondId, isNotNull);
    expect(secondId, isNot(firstId));
    expect(secondId, matches(_sessionIdPattern));
    expect(session.snapshot.framesReceived, 0);
    expect(session.snapshot.framesSent, 0);
    expect(session.snapshot.lastFrameCounter, isNull);

    session.onStatus(_status(G2cLinkState.serviceReady));
    // Counter 1 is valid again: the old series was reset with the session.
    session.onFrame(_frame(counter: 1));
    expect(session.snapshot.framesReceived, 1);
    expect(session.snapshot.failureCode, isNull);
  });

  test('pause closes the session and resume never reuses it', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    final firstId = session.snapshot.sessionId;
    session.onStatus(_status(G2cLinkState.serviceReady));
    session.onFrame(_frame(counter: 1));

    session.onLifecyclePaused();
    expect(session.snapshot.state, G2dLinkSessionState.closed);
    expect(session.snapshot.closeReason, 'foreground_required');
    final closedCounters = session.snapshot.framesReceived;

    // A repeated lifecycle event is harmless.
    session.onLifecyclePaused();
    expect(session.snapshot.framesReceived, closedCounters);

    // A late duplicate of the old transport state does not reopen it.
    session.onStatus(_status(G2cLinkState.serviceReady));
    expect(session.snapshot.state, G2dLinkSessionState.closed);

    // Resume drops the closed record; a genuinely new connection then gets a new
    // identifier and fresh counters.
    session.onLifecycleResumed();
    expect(session.snapshot.state, G2dLinkSessionState.idle);
    expect(session.snapshot.sessionId, isNull);
    expect(session.snapshot.framesReceived, 0);

    session.onStatus(_status(G2cLinkState.connecting));
    expect(session.snapshot.sessionId, isNotNull);
    expect(session.snapshot.sessionId, isNot(firstId));
    expect(session.snapshot.framesReceived, 0);
    session.onStatus(_status(G2cLinkState.serviceReady));
    session.onFrame(_frame(counter: 1));
    expect(session.snapshot.framesReceived, 1);
  });

  test('a backgrounded session ignores every stale transport fact', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    final id = session.snapshot.sessionId;
    session.onStatus(_status(G2cLinkState.serviceReady));
    expect(id, isNotNull);

    session.onLifecyclePaused();
    expect(session.isBackgrounded, isTrue);
    expect(session.snapshot.state, G2dLinkSessionState.closed);
    expect(session.snapshot.closeReason, 'foreground_required');

    // Every stale fact that could otherwise open or advance a session is discarded.
    session.onStatus(_status(G2cLinkState.connecting));
    session.onStatus(_status(G2cLinkState.connectedUnauthenticated));
    session.onStatus(_status(G2cLinkState.serviceReady));
    session.onFrame(_frame(counter: 1));
    session.onFrameError(
      const G2cFrameChannelException('frame_pipe_overflow', 'overflow'),
    );
    session.noteFrameSent();

    expect(session.snapshot.state, G2dLinkSessionState.closed);
    expect(session.snapshot.sessionId, id);
    expect(session.snapshot.closeReason, 'foreground_required');
    expect(session.snapshot.framesReceived, 0);
    expect(session.snapshot.framesSent, 0);
    // The authentication invariant survives every lifecycle transition.
    expect(session.snapshot.authenticated, isFalse);
    expect(session.authenticated, isFalse);

    // No automatic reconnect: resuming only clears the record. A session needs a new
    // legitimate transport lifecycle event.
    session.onLifecycleResumed();
    expect(session.isBackgrounded, isFalse);
    expect(session.snapshot.state, G2dLinkSessionState.idle);
    expect(session.snapshot.sessionId, isNull);
    expect(session.snapshot.framesReceived, 0);

    session.onStatus(_status(G2cLinkState.connecting));
    expect(session.snapshot.state, G2dLinkSessionState.connecting);
    expect(session.snapshot.sessionId, isNotNull);
    expect(session.snapshot.sessionId, isNot(id));
    expect(session.snapshot.sessionId, matches(_sessionIdPattern));
  });

  test('a frame with no session fails closed, a frame after teardown is ignored',
      () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onFrame(_frame(counter: 1));
    expect(session.snapshot.state, G2dLinkSessionState.failed);
    expect(session.snapshot.failureCode, 'frame_without_session');
    expect(session.snapshot.framesReceived, 0);
    expect(session.snapshot.authenticated, isFalse);

    final closed = G2dLinkSession();
    addTearDown(closed.dispose);
    closed.onStatus(_status(G2cLinkState.connecting));
    closed.onStatus(_status(G2cLinkState.serviceReady));
    closed.onFrame(_frame(counter: 1));
    closed.onStatus(_status(G2cLinkState.disconnected));
    final snapshot = closed.snapshot;

    closed.onFrame(_frame(counter: 2));
    expect(closed.snapshot, snapshot);
    expect(closed.snapshot.state, G2dLinkSessionState.closed);
  });

  test('a frame-pipe failure tears the session down', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    session.onStatus(_status(G2cLinkState.serviceReady));
    session.onFrameError(const G2cFrameChannelException(
      'oversized_frame_payload',
      'Frame payload exceeds the 512-byte protocol limit.',
    ));

    expect(session.snapshot.state, G2dLinkSessionState.failed);
    expect(session.snapshot.failureCode, 'oversized_frame_payload');
    expect(session.snapshot.isActive, isFalse);
    expect(session.snapshot.authenticated, isFalse);

    final generic = G2dLinkSession();
    addTearDown(generic.dispose);
    generic.onStatus(_status(G2cLinkState.connecting));
    generic.onFrameError(StateError('unexpected'));
    expect(generic.snapshot.state, G2dLinkSessionState.failed);
    expect(generic.snapshot.failureCode, 'frame_channel_error');
  });

  test('an authentication claim from the native side is refused', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.connecting));
    session.onStatus(_status(G2cLinkState.serviceReady, authenticated: true));

    expect(session.snapshot.state, G2dLinkSessionState.failed);
    expect(session.snapshot.failureCode, 'native_authentication_claim');
    expect(session.snapshot.authenticated, isFalse);

    final authenticating = G2dLinkSession();
    addTearDown(authenticating.dispose);
    authenticating.onStatus(_status(G2cLinkState.connecting));
    authenticating.onStatus(_status(G2cLinkState.authenticating));
    expect(authenticating.snapshot.state, G2dLinkSessionState.failed);
    expect(authenticating.snapshot.failureCode, 'authentication_not_available');
    expect(authenticating.snapshot.authenticated, isFalse);
  });

  test('link failures are recorded without inventing a session', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.onStatus(_status(G2cLinkState.permissionDenied,
        errorCode: 'permission_denied'));
    expect(session.snapshot.state, G2dLinkSessionState.failed);
    expect(session.snapshot.failureCode, 'permission_denied');
    expect(session.snapshot.sessionId, isNull);
    expect(session.snapshot.authenticated, isFalse);

    session.onStatus(_status(G2cLinkState.protocolError,
        errorCode: 'service_discovery_failed'));
    expect(session.snapshot.failureCode, 'service_discovery_failed');

    // A real connection afterwards starts a clean session.
    session.onStatus(_status(G2cLinkState.connecting));
    expect(session.snapshot.state, G2dLinkSessionState.connecting);
    expect(session.snapshot.sessionId, matches(_sessionIdPattern));
    expect(session.snapshot.failureCode, isNull);
  });

  test('noteFrameSent counts local queueing only', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);

    session.noteFrameSent();
    expect(session.snapshot.framesSent, 0);
    expect(session.snapshot.state, G2dLinkSessionState.idle);

    session.onStatus(_status(G2cLinkState.connecting));
    session.noteFrameSent();
    expect(session.snapshot.framesSent, 0);

    session.onStatus(_status(G2cLinkState.serviceReady));
    session.noteFrameSent();
    expect(session.snapshot.framesSent, 1);
    expect(session.snapshot.state, G2dLinkSessionState.framesFlowing);
    expect(session.snapshot.framesReceived, 0);
    expect(session.snapshot.authenticated, isFalse);
  });

  test('no reachable state claims authentication', () {
    final session = G2dLinkSession();
    addTearDown(session.dispose);
    final seen = <G2dLinkSessionState>{session.snapshot.state};

    session.onStatus(_status(G2cLinkState.connecting));
    seen.add(session.snapshot.state);
    session.onStatus(_status(G2cLinkState.connectedUnauthenticated));
    seen.add(session.snapshot.state);
    session.onStatus(_status(G2cLinkState.serviceReady));
    seen.add(session.snapshot.state);
    session.onFrame(_frame(counter: 1));
    seen.add(session.snapshot.state);

    expect(seen, <G2dLinkSessionState>{
      G2dLinkSessionState.idle,
      G2dLinkSessionState.connecting,
      G2dLinkSessionState.linkUp,
      G2dLinkSessionState.serviceReady,
      G2dLinkSessionState.framesFlowing,
    });
    expect(session.authenticated, isFalse);
    expect(session.snapshot.authenticated, isFalse);
    expect(
      G2dLinkSessionState.values.map((state) => state.name),
      isNot(contains('authenticated')),
    );
  });
}
