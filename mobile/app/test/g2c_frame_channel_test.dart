import 'dart:typed_data';

import 'package:duman_messenger/ble/g2c_ble_bridge.dart';
import 'package:duman_messenger/ble/g2c_frame_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _eventChannel = EventChannel(g2cFrameEventChannelName);

const Object _absent = Object();

/// Captures the native side of the mocked frame pipe.
class _NativePipe {
  dynamic sink;
  bool cancelled = false;
  int listenCount = 0;

  void push(Object? event) => sink.success(event);

  void pushRaw({
    Object? role = 'client',
    Object? type = 7,
    Object? counter = 1,
    Object? payload = _absent,
  }) =>
      push(_frame(role: role, type: type, counter: counter, payload: payload));
}

Map<String, Object?> _frame({
  Object? role = 'client',
  Object? type = 7,
  Object? counter = 1,
  Object? payload = _absent,
}) =>
    <String, Object?>{
      'role': role,
      'type': type,
      'counter': counter,
      'payload': payload == _absent
          ? Uint8List.fromList(<int>[0, 1, 2, 255])
          : payload,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _NativePipe pipe;

  setUp(() {
    pipe = _NativePipe();
    messenger.setMockStreamHandler(
      _eventChannel,
      MockStreamHandler.inline(
        onListen: (_, events) {
          pipe.listenCount += 1;
          pipe.sink = events;
        },
        onCancel: (_) {
          pipe.cancelled = true;
          pipe.sink = null;
        },
      ),
    );
  });

  tearDown(() {
    messenger.setMockStreamHandler(_eventChannel, null);
  });

  test('a valid binary frame is delivered with its bytes intact', () async {
    final channel = G2cFrameChannel(eventChannel: _eventChannel, isAndroid: true);
    addTearDown(channel.close);
    final frames = <G2cLinkFrame>[];
    final errors = <Object>[];
    final subscription = channel.frames.listen(frames.add, onError: errors.add);
    await pumpEventQueue();

    pipe.pushRaw(payload: Uint8List.fromList(<int>[0, 1, 2, 255]));
    await pumpEventQueue();

    expect(errors, isEmpty);
    expect(frames, hasLength(1));
    final frame = frames.single;
    expect(frame.role, G2cFrameRole.client);
    expect(frame.type, 7);
    expect(frame.counter, 1);
    expect(frame.payloadLength, 4);
    expect(frame.payloadCopy(), <int>[0, 1, 2, 255]);
    expect(frame.payload, <int>[0, 1, 2, 255]);
    // Rejection/immutability guard: the retained bytes cannot be mutated.
    expect(() => frame.payload[0] = 9, throwsUnsupportedError);
    // Diagnostics never echo payload content.
    expect(frame.toString(), contains('bytes: 4'));
    expect(frame.toString(), isNot(contains('255')));

    await subscription.cancel();
  });

  test('the server role and a 512-byte payload are accepted', () async {
    final channel = G2cFrameChannel(eventChannel: _eventChannel, isAndroid: true);
    addTearDown(channel.close);
    final frames = <G2cLinkFrame>[];
    final subscription = channel.frames.listen(frames.add);
    await pumpEventQueue();

    pipe.push(_frame(
      role: 'server',
      type: 255,
      counter: 2,
      payload: Uint8List(g2cMaxFramePayloadBytes),
    ));
    await pumpEventQueue();

    expect(frames, hasLength(1));
    expect(frames.single.role, G2cFrameRole.server);
    expect(frames.single.type, 255);
    expect(frames.single.payloadLength, 512);
    await subscription.cancel();
  });

  test('malformed events are surfaced as errors, never silently dropped',
      () async {
    final channel = G2cFrameChannel(eventChannel: _eventChannel, isAndroid: true);
    addTearDown(channel.close);
    final frames = <G2cLinkFrame>[];
    final errors = <G2cFrameChannelException>[];
    final subscription = channel.frames.listen(
      frames.add,
      onError: (Object error) => errors.add(error as G2cFrameChannelException),
    );
    await pumpEventQueue();

    pipe.push('not-a-map');
    pipe.push(<String, Object?>{'role': 'client'});
    await pumpEventQueue();

    expect(frames, isEmpty);
    expect(errors.map((error) => error.code), <String>[
      'malformed_frame_event',
      'invalid_frame_type',
    ]);

    // A rejected event does not close the pipe.
    pipe.pushRaw();
    await pumpEventQueue();
    expect(frames, hasLength(1));
    await subscription.cancel();
  });

  test('unknown roles, types, and counters are rejected', () async {
    final channel = G2cFrameChannel(eventChannel: _eventChannel, isAndroid: true);
    addTearDown(channel.close);
    final frames = <G2cLinkFrame>[];
    final errors = <String>[];
    final subscription = channel.frames.listen(
      frames.add,
      onError: (Object error) => errors.add((error as G2cFrameChannelException).code),
    );
    await pumpEventQueue();

    pipe.pushRaw(role: 'peripheral');
    pipe.pushRaw(role: null);
    pipe.pushRaw(type: 0);
    pipe.pushRaw(type: 256);
    pipe.pushRaw(type: '7');
    pipe.pushRaw(counter: 0);
    pipe.pushRaw(counter: -1);
    pipe.pushRaw(counter: 1.5);
    pipe.pushRaw(counter: g2cMaxFrameCounter + 1);
    await pumpEventQueue();

    expect(errors, <String>[
      'invalid_frame_role',
      'invalid_frame_role',
      'invalid_frame_type',
      'invalid_frame_type',
      'invalid_frame_type',
      'invalid_frame_counter',
      'invalid_frame_counter',
      'invalid_frame_counter',
      'invalid_frame_counter',
    ]);
    expect(frames, isEmpty);
    await subscription.cancel();
  });

  test('non-byte payloads and oversized payloads are rejected', () async {
    final channel = G2cFrameChannel(eventChannel: _eventChannel, isAndroid: true);
    addTearDown(channel.close);
    final frames = <G2cLinkFrame>[];
    final errors = <String>[];
    final subscription = channel.frames.listen(
      frames.add,
      onError: (Object error) => errors.add((error as G2cFrameChannelException).code),
    );
    await pumpEventQueue();

    pipe.pushRaw(payload: 'text');
    pipe.pushRaw(payload: null);
    pipe.pushRaw(payload: <int>[0, 256]);
    pipe.pushRaw(payload: <int>[0, -1]);
    pipe.pushRaw(payload: <Object?>[0, 'x']);
    pipe.pushRaw(payload: Uint8List(g2cMaxFramePayloadBytes + 1));
    pipe.pushRaw(payload: List<int>.filled(g2cMaxFramePayloadBytes + 1, 0));
    await pumpEventQueue();

    expect(errors, <String>[
      'invalid_frame_payload',
      'invalid_frame_payload',
      'invalid_frame_payload',
      'invalid_frame_payload',
      'invalid_frame_payload',
      'oversized_frame_payload',
      'oversized_frame_payload',
    ]);
    expect(frames, isEmpty);
    await subscription.cancel();
  });

  test('the stream is single-consumer', () async {
    final channel = G2cFrameChannel(eventChannel: _eventChannel, isAndroid: true);
    addTearDown(channel.close);
    final subscription = channel.frames.listen((_) {});
    await pumpEventQueue();

    expect(() => channel.frames.listen((_) {}), throwsStateError);
    await subscription.cancel();
  });

  test('cancelling the subscription detaches the native listener', () async {
    final channel = G2cFrameChannel(eventChannel: _eventChannel, isAndroid: true);
    addTearDown(channel.close);
    final subscription = channel.frames.listen((_) {});
    await pumpEventQueue();
    expect(pipe.listenCount, 1);

    await subscription.cancel();
    await pumpEventQueue();
    expect(pipe.cancelled, isTrue);

    await channel.close();
    expect(channel.isClosed, isTrue);
  });

  test('a non-Android platform fails explicitly instead of silently', () async {
    final channel = G2cFrameChannel(eventChannel: _eventChannel, isAndroid: false);
    addTearDown(channel.close);
    final errors = <String>[];
    channel.frames.listen(
      (_) {},
      onError: (Object error) => errors.add((error as G2cFrameChannelException).code),
    );
    await pumpEventQueue();

    expect(errors, <String>['unsupported_platform']);
    expect(pipe.listenCount, 0);
  });

  test('the bridge exposes the frame pipe and never pretends on other platforms',
      () async {
    final bridge = G2cBleBridge(isAndroid: false);
    Object? captured;
    await bridge.watchFrames().first.then<void>(
      (_) {},
      onError: (Object error) {
        captured = error;
      },
    );
    expect(captured, isA<G2cFrameChannelException>());
    expect((captured! as G2cFrameChannelException).code, 'unsupported_platform');
  });
}
