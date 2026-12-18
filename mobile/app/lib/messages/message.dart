/// A message as this device can honestly describe it today.
///
/// What it carries: a local id, the conversation it belongs to, the text the user
/// typed, when it was written, and whether it is stored locally. What it
/// deliberately does **not** carry: a sender, a recipient, a delivery or read
/// state, a signature, a ciphertext, or a route. Those belong to a transport that
/// does not exist, and a field standing in for one would be a claim the app could
/// later act on.
///
/// Format version 1. Decoding is strict: unknown version, unknown status, bad id
/// shape, empty or oversized body, or a non-positive timestamp is a
/// [FormatException], never a repaired value.
library;

/// Whether the message survived a local write.
///
/// There is no "sent" state because nothing is sent. [storedLocally] means the
/// encrypted local store accepted the write; [unsaved] exists only for values that
/// are being assembled and must never be presented as saved.
enum G2dMessageLocalStatus {
  storedLocally('stored_locally'),
  unsaved('unsaved');

  const G2dMessageLocalStatus(this.wireName);

  final String wireName;

  static G2dMessageLocalStatus fromWire(Object? value) {
    for (final G2dMessageLocalStatus status in values) {
      if (status.wireName == value) {
        return status;
      }
    }
    throw FormatException('Unknown message status $value.');
  }
}

/// Application-level transport lifecycle of a message the sender has handed to a
/// transport. This is *transport reliability* bookkeeping, never a security claim.
///
/// The states are deliberately worded so none of them overstates what happened:
/// * [none] — no transport submission has been attempted (every message stored
///   before this feature, and every inbound message, is [none]).
/// * [pendingTransport] — the message is persisted locally and queued/submitted,
///   but the local transport has not yet accepted it.
/// * [transportAccepted] — the local GATT write/notification was accepted and
///   queued for transmission. This is NOT delivery: it says nothing about the peer.
/// * [receivedRemotelyUnverified] — the remote *application* returned an
///   application-level acknowledgement for this exact message id. That ack is
///   UNAUTHENTICATED in this build: it proves a peer implementation following this
///   protocol processed the message, nothing about the peer's identity, and it
///   resists nothing against a malicious active peer.
/// * [failed] — submission failed or was abandoned after a bounded retry.
enum G2dDeliveryStatus {
  none('none'),
  pendingTransport('pending_transport'),
  transportAccepted('transport_accepted'),
  receivedRemotelyUnverified('received_remotely_unverified'),
  failed('failed');

  const G2dDeliveryStatus(this.wireName);

  final String wireName;

  /// Decodes a persisted value. An absent value is [none] (backward compatible with
  /// records written before this feature). Any *present but unknown* value is rejected
  /// rather than silently repaired, matching the strict-decode rule for this model.
  static G2dDeliveryStatus fromWire(Object? value) {
    if (value == null) return none;
    for (final G2dDeliveryStatus status in values) {
      if (status.wireName == value) {
        return status;
      }
    }
    throw FormatException('Unknown message delivery status $value.');
  }
}

class G2dMessage {
  G2dMessage({
    required this.id,
    required this.conversationId,
    required this.body,
    required this.createdAtMillis,
    required this.localStatus,
    this.deliveryStatus = G2dDeliveryStatus.none,
    this.incoming = false,
  }) {
    if (id.isEmpty || id.length > maxIdLength || !_idPattern.hasMatch(id)) {
      throw const FormatException('A message id is a short lowercase identifier.');
    }
    if (conversationId.isEmpty ||
        conversationId.length > maxIdLength ||
        !_idPattern.hasMatch(conversationId)) {
      throw const FormatException(
        'A message must belong to a conversation with a valid id.',
      );
    }
    if (body.isEmpty || body.length > maxBodyLength) {
      throw const FormatException(
        'A message body must be 1..$maxBodyLength characters.',
      );
    }
    if (body != body.trim()) {
      throw const FormatException(
        'A message body must not carry leading or trailing whitespace.',
      );
    }
    if (createdAtMillis <= 0) {
      throw const FormatException('A message needs a real creation time.');
    }
  }

  static const int formatVersion = 1;
  static const int maxBodyLength = 4000;
  static const int maxIdLength = 64;

  static final RegExp _idPattern = RegExp(r'^[a-z0-9]+$');

  final String id;
  final String conversationId;
  final String body;
  final int createdAtMillis;
  final G2dMessageLocalStatus localStatus;

  /// Application transport lifecycle. Mutable metadata about what the sender did with
  /// this message; it is **not** part of the logical identity, so [operator ==] and
  /// [hashCode] intentionally exclude it. Two records that differ only in delivery
  /// status are the same logical message.
  final G2dDeliveryStatus deliveryStatus;

  /// Whether this message arrived from a peer application (an inbound receive) rather
  /// than being composed on this device. It is intrinsic to the message (a received
  /// message does not become outgoing), and — like [deliveryStatus] — it is **not** part
  /// of the logical identity, so it is excluded from [operator ==] and [hashCode] and a
  /// retry/dedup that preserves id and content still matches. Absent in records written
  /// before this field existed → `false`, so pre-existing messages are treated as
  /// outgoing and never counted as unread incoming (no migration).
  final bool incoming;

  G2dMessage withStatus(G2dMessageLocalStatus status) => G2dMessage(
        id: id,
        conversationId: conversationId,
        body: body,
        createdAtMillis: createdAtMillis,
        localStatus: status,
        deliveryStatus: deliveryStatus,
        incoming: incoming,
      );

  /// Returns a copy carrying [status] as its delivery lifecycle, preserving identity.
  G2dMessage withDeliveryStatus(G2dDeliveryStatus status) => G2dMessage(
        id: id,
        conversationId: conversationId,
        body: body,
        createdAtMillis: createdAtMillis,
        localStatus: localStatus,
        deliveryStatus: status,
        incoming: incoming,
      );

  Map<String, Object?> toMap() => <String, Object?>{
        'version': formatVersion,
        'id': id,
        'conversationId': conversationId,
        'body': body,
        'createdAtMillis': createdAtMillis,
        'localStatus': localStatus.wireName,
        // Always written; read back as [G2dDeliveryStatus.none] when absent so records
        // stored before this field existed decode unchanged (no migration).
        'deliveryStatus': deliveryStatus.wireName,
        // Always written; read back as `false` when absent so records stored before this
        // field existed decode unchanged (no migration) and are treated as outgoing.
        'incoming': incoming,
      };

  factory G2dMessage.fromMap(Object? value) {
    if (value is! Map) {
      throw const FormatException('A message must be a map.');
    }
    if (value['version'] != formatVersion) {
      throw FormatException('Message version ${value['version']} is not supported.');
    }
    final Object? id = value['id'];
    final Object? conversationId = value['conversationId'];
    final Object? body = value['body'];
    final Object? created = value['createdAtMillis'];
    if (id is! String || conversationId is! String || body is! String) {
      throw const FormatException('A message needs string ids and a string body.');
    }
    if (created is! int) {
      throw const FormatException('A message needs an integer timestamp.');
    }
    return G2dMessage(
      id: id,
      conversationId: conversationId,
      body: body,
      createdAtMillis: created,
      localStatus: G2dMessageLocalStatus.fromWire(value['localStatus']),
      deliveryStatus: G2dDeliveryStatus.fromWire(value['deliveryStatus']),
      // Absent (records written before this field) → false → treated as outgoing.
      incoming: value['incoming'] == true,
    );
  }

  /// Logical identity: two messages are equal when their id, conversation, body,
  /// creation time and local status match. Delivery lifecycle is transport metadata and
  /// is deliberately excluded, so a retry that only advances [deliveryStatus] is still
  /// the *same* message for idempotent insertion and deduplication.
  @override
  bool operator ==(Object other) =>
      other is G2dMessage &&
      other.id == id &&
      other.conversationId == conversationId &&
      other.body == body &&
      other.createdAtMillis == createdAtMillis &&
      other.localStatus == localStatus;

  @override
  int get hashCode =>
      Object.hash(id, conversationId, body, createdAtMillis, localStatus);

  /// Never prints the body: message text must not reach a log line.
  @override
  String toString() => 'G2dMessage($id, conversation $conversationId)';
}
