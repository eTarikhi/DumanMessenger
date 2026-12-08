import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Native side: `G2cBleManager.FRAME_CHANNEL`.
///
/// This channel carries inbound, already reassembled G2-C test frames as typed
/// events. It is deliberately separate from the status channel so a payload never
/// travels inside the status map or a diagnostic string.
const String g2cFrameEventChannelName = 'com.dumanmessenger/g2c/frames';

/// Mirrors `G2cGattProtocol.MAX_PAYLOAD_BYTES`. Duplicated on purpose: Dart
/// validates the same hard limits itself instead of trusting native validation.
const int g2cMaxFramePayloadBytes = 512;

/// Mirrors the native frame type range (1..255).
const int g2cMinFrameType = 1;
const int g2cMaxFrameType = 255;

/// Upper bound for the native per-connection ordering counter.
const int g2cMaxFrameCounter = 0x7FFFFFFF;

/// GATT role that received the frame: `server` is the peripheral, `client` the central.
enum G2cFrameRole {
  client,
  server,
}

/// A frame event that did not satisfy the pipe contract.
///
/// The message never contains payload bytes, peer addresses, or key material:
/// only a stable machine-readable [code] and a short description.
class G2cFrameChannelException implements Exception {
  const G2cFrameChannelException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'G2cFrameChannelException($code): $message';
}

/// One decoded inbound frame.
///
/// The payload is kept private and copied on access, so a consumer cannot mutate
/// the retained bytes. Counters are ordering/diagnostics numbers only: they are
/// not replay protection and must never be treated as proof of freshness.
///
/// [toString] intentionally omits payload content.
class G2cLinkFrame {
  G2cLinkFrame._({
    required this.role,
    required this.type,
    required this.counter,
    required Uint8List payload,
  }) : _payload = payload;

  final G2cFrameRole role;
  final int type;
  final int counter;
  final Uint8List _payload;

  int get payloadLength => _payload.length;

  /// A defensive copy; safe to hand to a consumer that may mutate it.
  Uint8List payloadCopy() => Uint8List.fromList(_payload);

  /// Read-only view of the payload bytes.
  List<int> get payload => List<int>.unmodifiable(_payload);

  @override
  String toString() =>
      'G2cLinkFrame(role: ${role.name}, type: $type, counter: $counter, '
      'bytes: ${_payload.length})';
}

/// Strictly decodes one native frame event.
///
/// Throws [G2cFrameChannelException] for anything that is not a well-formed
/// event: wrong container type, unknown role, out-of-range type or counter, or a
/// payload that is not a byte sequence within the 512-byte protocol limit.
G2cLinkFrame decodeG2cLinkFrame(Object? event) {
  if (event is! Map) {
    throw const G2cFrameChannelException(
      'malformed_frame_event',
      'Inbound frame event is not a map.',
    );
  }
  return G2cLinkFrame._(
    role: _decodeRole(event['role']),
    type: _decodeType(event['type']),
    counter: _decodeCounter(event['counter']),
    payload: _decodePayload(event['payload']),
  );
}

G2cFrameRole _decodeRole(Object? value) {
  if (value is String) {
    for (final G2cFrameRole role in G2cFrameRole.values) {
      if (role.name == value) return role;
    }
  }
  throw const G2cFrameChannelException(
    'invalid_frame_role',
    'Frame role must be "client" or "server".',
  );
}

int _decodeType(Object? value) {
  if (value is! int || value < g2cMinFrameType || value > g2cMaxFrameType) {
    throw const G2cFrameChannelException(
      'invalid_frame_type',
      'Frame type must be an integer in 1..255.',
    );
  }
  return value;
}

int _decodeCounter(Object? value) {
  if (value is! int || value < 1 || value > g2cMaxFrameCounter) {
    throw const G2cFrameChannelException(
      'invalid_frame_counter',
      'Frame counter must be a positive integer within the native bound.',
    );
  }
  return value;
}

Uint8List _decodePayload(Object? value) {
  if (value is Uint8List) {
    if (value.length > g2cMaxFramePayloadBytes) {
      throw const G2cFrameChannelException(
        'oversized_frame_payload',
        'Frame payload exceeds the 512-byte protocol limit.',
      );
    }
    return Uint8List.fromList(value);
  }
  if (value is List) {
    if (value.length > g2cMaxFramePayloadBytes) {
      throw const G2cFrameChannelException(
        'oversized_frame_payload',
        'Frame payload exceeds the 512-byte protocol limit.',
      );
    }
    final bytes = Uint8List(value.length);
    for (var index = 0; index < value.length; index += 1) {
      final byte = value[index];
      if (byte is! int || byte < 0 || byte > 255) {
        throw const G2cFrameChannelException(
          'invalid_frame_payload',
          'Frame payload must be a sequence of bytes (0..255).',
        );
      }
      bytes[index] = byte;
    }
    return bytes;
  }
  throw const G2cFrameChannelException(
    'invalid_frame_payload',
    'Frame payload must be a byte sequence.',
  );
}

/// Subscribes to the native G2-C frame pipe and validates every event.
///
/// The stream is single-consumer: one [frames] listener per channel instance.
/// Malformed events are surfaced as stream errors rather than silently dropped,
/// and they never close the pipe on their own; the consumer decides the session
/// consequence. Cancelling the subscription detaches the native listener, so a
/// resumed screen must request a new channel instead of re-listening to a
/// cancelled one.
class G2cFrameChannel {
  G2cFrameChannel({EventChannel? eventChannel, bool? isAndroid})
      : _events = eventChannel ?? const EventChannel(g2cFrameEventChannelName),
        _isAndroid = isAndroid ??
            (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  final EventChannel _events;
  final bool _isAndroid;

  late final StreamController<G2cLinkFrame> _controller =
      StreamController<G2cLinkFrame>(
    onListen: _attach,
    onCancel: _detach,
  );

  StreamSubscription<Object?>? _subscription;
  bool _closed = false;

  /// Single-consumer stream of decoded frames. Never null, never broadcast.
  Stream<G2cLinkFrame> get frames => _controller.stream;

  bool get isClosed => _closed;

  void _attach() {
    if (_closed) {
      _controller.addError(const G2cFrameChannelException(
        'channel_closed',
        'This frame channel instance is already closed.',
      ));
      return;
    }
    if (!_isAndroid) {
      _controller.addError(const G2cFrameChannelException(
        'unsupported_platform',
        'The G2-C frame pipe exists only on Android.',
      ));
      return;
    }
    _subscription = _events.receiveBroadcastStream().listen(
      _handleEvent,
      onError: (Object error, StackTrace stackTrace) {
        _controller.addError(G2cFrameChannelException(
          'native_frame_stream_unavailable',
          'Native frame delivery failed: ${_safeErrorLabel(error)}',
        ));
      },
      cancelOnError: false,
    );
  }

  Future<void> _detach() async {
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
  }

  void _handleEvent(Object? event) {
    try {
      _controller.add(decodeG2cLinkFrame(event));
    } on G2cFrameChannelException catch (error) {
      // Explicit rejection, never a silent drop.
      _controller.addError(error);
    }
  }

  /// Closes the stream and releases the native listener. Idempotent.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _controller.close();
  }

  /// Reduces a platform error to a bounded, payload-free label.
  static String _safeErrorLabel(Object error) {
    if (error is PlatformException) return 'platform:${error.code}';
    if (error is G2cFrameChannelException) return error.code;
    return 'unrecognized';
  }
}
