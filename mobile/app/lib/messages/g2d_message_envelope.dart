import 'dart:convert';
import 'dart:typed_data';

/// Application-level message envelope carried inside one G2-C frame payload.
///
/// **Unauthenticated transport only.** An envelope proves nothing about the sender's
/// identity and resists nothing against a malicious, active peer. It is an
/// application-level protocol signal — not a security mechanism — and no field may be
/// treated as authentic. It carries no key, fingerprint, device address, or identity
/// secret by construction (ids are opaque lowercase tokens, body is user text).
///
/// The framing is deterministic and strict, sized to fit exactly one G2-C frame
/// payload (<= [G2dMessageEnvelopeCodec.maxEnvelopeBytes] = 512, mirroring
/// `G2cGattProtocol.MAX_PAYLOAD_BYTES`). A logical message id is carried unchanged so a
/// retry re-sends the SAME id; this codec never mints an id.
///
/// Layout (big-endian):
/// ```text
/// byte 0        version (= 1)
/// byte 1        kind    (= 1 message, 2 ack)
/// byte 2        messageId length L (1..64)
/// next L bytes  messageId (UTF-8, must match ^[a-z0-9]+$)
/// byte          conversationId length M (1..64)
/// next M bytes  conversationId (UTF-8, must match ^[a-z0-9]+$)
/// [message only] 2 bytes body byte-length B (big-endian, 1..maxBodyBytes)
/// [message only] B bytes UTF-8 body (no leading/trailing whitespace)
/// ```
/// An ack ends after the conversation id (no trailing bytes).
class G2dMessageEnvelopeCodec {
  const G2dMessageEnvelopeCodec._();

  static const int version = 1;

  /// Envelope kinds. These are *application* kinds, distinct from the G2-C frame
  /// `type` byte that carries them; the transport chooses the frame type.
  static const int kindMessage = 1;
  static const int kindAck = 2;

  /// Mirrors `G2cGattProtocol.MAX_PAYLOAD_BYTES`. The whole envelope must fit one frame.
  static const int maxEnvelopeBytes = 512;

  /// Mirrors `G2dMessage.maxIdLength`.
  static const int maxIdLength = 64;

  static final RegExp _idPattern = RegExp(r'^[a-z0-9]+$');

  // version(1) + kind(1) + messageIdLen(1) + conversationIdLen(1) + bodyLen(2) = 6.
  static const int _fixedOverhead = 6;

  /// Largest body (UTF-8 bytes) that still fits with the two maximum-length ids.
  /// 512 - 6 - 2*64 = 378.
  static const int maxBodyBytes = maxEnvelopeBytes - _fixedOverhead - 2 * maxIdLength;

  static Uint8List encodeMessage({
    required String messageId,
    required String conversationId,
    required String body,
  }) {
    _validateId(messageId);
    _validateId(conversationId);
    if (body.isEmpty) {
      throw const FormatException('An envelope message body must not be empty.');
    }
    if (body != body.trim()) {
      throw const FormatException('An envelope body must not carry surrounding whitespace.');
    }
    final List<int> bodyBytes = utf8.encode(body);
    if (bodyBytes.length > maxBodyBytes) {
      throw FormatException(
        'An envelope body must be at most $maxBodyBytes UTF-8 bytes for one frame.',
      );
    }
    final BytesBuilder out = BytesBuilder(copy: false)
      ..addByte(version)
      ..addByte(kindMessage)
      ..addByte(messageId.length)
      ..add(utf8.encode(messageId))
      ..addByte(conversationId.length)
      ..add(utf8.encode(conversationId))
      ..addByte((bodyBytes.length >> 8) & 0xff)
      ..addByte(bodyBytes.length & 0xff)
      ..add(bodyBytes);
    return _finish(out);
  }

  static Uint8List encodeAck({
    required String messageId,
    required String conversationId,
  }) {
    _validateId(messageId);
    _validateId(conversationId);
    final BytesBuilder out = BytesBuilder(copy: false)
      ..addByte(version)
      ..addByte(kindAck)
      ..addByte(messageId.length)
      ..add(utf8.encode(messageId))
      ..addByte(conversationId.length)
      ..add(utf8.encode(conversationId));
    return _finish(out);
  }

  static G2dMessageEnvelope decode(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > maxEnvelopeBytes) {
      throw const FormatException('Envelope size out of range.');
    }
    int offset = 0;
    int readByte() {
      if (offset >= bytes.length) {
        throw const FormatException('Envelope is truncated.');
      }
      return bytes[offset++];
    }

    final int versionByte = readByte();
    if (versionByte != version) {
      throw FormatException('Unsupported envelope version $versionByte.');
    }
    final int kind = readByte();
    if (kind != kindMessage && kind != kindAck) {
      throw FormatException('Unknown envelope kind $kind.');
    }

    final String messageId = _readId(readByte, readByte);
    final String conversationId = _readId(readByte, readByte);

    if (kind == kindAck) {
      if (offset != bytes.length) {
        throw const FormatException('Unexpected trailing bytes after an ack.');
      }
      return G2dMessageEnvelope.ack(
        messageId: messageId,
        conversationId: conversationId,
      );
    }

    final int hi = readByte();
    final int lo = readByte();
    final int bodyLength = (hi << 8) | lo;
    if (bodyLength < 1 || bodyLength > maxBodyBytes || offset + bodyLength > bytes.length) {
      throw const FormatException('Invalid envelope body length.');
    }
    final List<int> bodyBytes = bytes.sublist(offset, offset + bodyLength);
    offset += bodyLength;
    if (offset != bytes.length) {
      throw const FormatException('Unexpected trailing bytes after a message.');
    }
    // Strict UTF-8: malformed sequences throw rather than produce replacement chars.
    final String body = utf8.decode(bodyBytes, allowMalformed: false);
    if (body.isEmpty || body != body.trim()) {
      throw const FormatException('An envelope body must be non-empty and untrimmed-safe.');
    }
    return G2dMessageEnvelope.message(
      messageId: messageId,
      conversationId: conversationId,
      body: body,
    );
  }

  static String _readId(int Function() readLength, int Function() readBytes) {
    final int length = readLength();
    if (length < 1 || length > maxIdLength) {
      throw const FormatException('An envelope id length is out of range.');
    }
    final List<int> raw = <int>[];
    for (var i = 0; i < length; i += 1) {
      raw.add(readBytes());
    }
    final String value = utf8.decode(Uint8List.fromList(raw), allowMalformed: false);
    _validateId(value);
    return value;
  }

  static Uint8List _finish(BytesBuilder out) {
    final Uint8List bytes = out.toBytes();
    if (bytes.length > maxEnvelopeBytes) {
      throw const FormatException('Encoded envelope exceeds the frame payload bound.');
    }
    return bytes;
  }

  static void _validateId(String id) {
    if (id.isEmpty || id.length > maxIdLength || !_idPattern.hasMatch(id)) {
      throw const FormatException('An envelope id is a short lowercase identifier.');
    }
  }
}

/// A decoded envelope: either a logical message or an application ack.
///
/// [toString] never prints the body.
class G2dMessageEnvelope {
  G2dMessageEnvelope._({
    required this.kind,
    required this.messageId,
    required this.conversationId,
    this.body,
  });

  factory G2dMessageEnvelope.message({
    required String messageId,
    required String conversationId,
    required String body,
  }) =>
      G2dMessageEnvelope._(
        kind: G2dMessageEnvelopeCodec.kindMessage,
        messageId: messageId,
        conversationId: conversationId,
        body: body,
      );

  factory G2dMessageEnvelope.ack({
    required String messageId,
    required String conversationId,
  }) =>
      G2dMessageEnvelope._(
        kind: G2dMessageEnvelopeCodec.kindAck,
        messageId: messageId,
        conversationId: conversationId,
      );

  final int kind;
  final String messageId;
  final String conversationId;

  /// Non-null only for [G2dMessageEnvelopeCodec.kindMessage].
  final String? body;

  bool get isMessage => kind == G2dMessageEnvelopeCodec.kindMessage;
  bool get isAck => kind == G2dMessageEnvelopeCodec.kindAck;

  @override
  String toString() =>
      'G2dMessageEnvelope(kind: $kind, message: $messageId, conversation: $conversationId)';
}
