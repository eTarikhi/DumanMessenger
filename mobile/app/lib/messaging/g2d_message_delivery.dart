import 'dart:async';

import 'package:flutter/foundation.dart';

import '../messages/g2d_message_envelope.dart';
import '../messages/message.dart';
import '../messages/message_repository.dart';
import '../messages/message_store.dart';
import 'g2d_message_transport.dart';

/// Application-level message send / receive / acknowledge service for one conversation.
///
/// **Unauthenticated transport only.** This class carries unencrypted envelopes over a
/// [G2dMessageTransport] and manages an application-level acknowledgement. An ack proves
/// only that a peer implementation following this protocol processed the message; it is
/// NOT authentication, encryption, integrity, replay protection, or a delivery guarantee,
/// and it resists nothing against a malicious active peer. No word here should be read as
/// "secure", "trusted", or "encrypted".
///
/// Guarantees it does provide (all app-layer, all testable):
/// * **Persist-before-send** — a message is written to [repository] (encrypted store)
///   before any transport submission; a submission failure never deletes it.
/// * **Stable identity** — a retry re-sends the SAME logical message id; it never mints a
///   new message. [G2dMessageRepository.receiveRemote] deduplicates on that id.
/// * **Persist-before-ack** — an inbound message is stored (or recognised as an already
///   stored duplicate) before an ack is emitted; a failed ack send does not cause a second
///   insert on the sender's retry.
/// * **Bounded retry** — at most [maxSendAttempts] attempts with a bounded ack deadline; no
///   indefinite retry and no automatic reconnect.
/// * **Generation isolation** — every async callback/timer is tagged with a connection
///   generation; [reset] (on disconnect) invalidates them so a stale callback can never
///   advance a newer session's message.
class G2dMessageDelivery extends ChangeNotifier {
  G2dMessageDelivery({
    required this.repository,
    required this.transport,
    required this.conversationId,
    int Function()? nowMillis,
    this.maxSendAttempts = 3,
    this.maxPending = 32,
    Duration? ackTimeout,
    Duration? retryDelay,
  })  : _nowMillis = nowMillis ?? _systemMillis,
        _ackTimeout = ackTimeout ?? const Duration(seconds: 20),
        _retryDelay = retryDelay ?? const Duration(seconds: 2);

  final G2dMessageRepository repository;
  final G2dMessageTransport transport;
  final String conversationId;
  final int maxSendAttempts;
  final int maxPending;
  final Duration _ackTimeout;
  final Duration _retryDelay;
  final int Function() _nowMillis;

  final Map<String, _PendingSend> _pending = <String, _PendingSend>{};
  StreamSubscription<Uint8List>? _inboundSub;
  int _generation = 0;
  bool _disposed = false;

  /// Number of outbound messages currently awaiting acceptance or acknowledgement.
  int get pendingCount => _pending.length;

  /// Whether [messageId] is currently owned by a live attempt/timer in THIS delivery. A persisted
  /// pendingTransport / transportAccepted message that is NOT live here has been abandoned (screen
  /// closed, link reset) and can be manually recovered; a live one is already advancing on its own
  /// and must not be retried manually, so its bounded attempt counter is never reset by a Retry
  /// press. In-memory only; adds no persisted state.
  bool isLive(String messageId) => _pending.containsKey(messageId);

  /// Begins listening for inbound envelopes. Idempotent.
  void start() {
    if (_inboundSub != null || _disposed) return;
    _inboundSub = transport.inboundEnvelopes.listen(
      _onInbound,
      onError: (Object _) {},
    );
  }

  /// Submits a new message: persist first, then attempt the transport. Returns the stored
  /// message, or throws [G2dMessageException] if persistence itself failed (nothing was
  /// submitted in that case). A body too large for one envelope is still persisted locally
  /// and marked [G2dDeliveryStatus.failed] (not submitted), never silently dropped.
  Future<G2dMessage> send(String body) async {
    final G2dMessage stored = await repository.append(
      conversationId: conversationId,
      body: body,
    );
    await _submitNew(stored);
    return stored;
  }

  Future<void> _submitNew(G2dMessage stored) async {
    final int generation = _generation;
    // Whether this delivery still owns the operation. A disposal (or a reset() generation bump)
    // while an await is in flight means the outbound submission is abandoned before it can reach
    // the transport.
    bool alive() => !_disposed && generation == _generation;

    final Uint8List envelope;
    try {
      envelope = G2dMessageEnvelopeCodec.encodeMessage(
        messageId: stored.id,
        conversationId: stored.conversationId,
        body: stored.body,
      );
    } on FormatException {
      // Too large / not encodable for one frame: keep the local copy, mark not-submitted.
      await _safeMark(stored.id, G2dDeliveryStatus.failed);
      _notify();
      return;
    }
    if (_pending.length >= maxPending) {
      await _safeMark(stored.id, G2dDeliveryStatus.failed);
      _notify();
      return;
    }
    // Disposed while the persistence/encode above was in flight: the send is abandoned before it
    // ever reaches the transport. Record the existing `failed` status (documented to cover
    // abandoned submissions, and retry-eligible) rather than stranding a pendingTransport row.
    if (!alive()) {
      await _safeMark(stored.id, G2dDeliveryStatus.failed);
      _notify();
      return;
    }
    await _safeMark(stored.id, G2dDeliveryStatus.pendingTransport);
    // The pendingTransport write is asynchronous. If the delivery was disposed while it was in
    // flight, classify the abandoned send as `failed` — issued AFTER the pendingTransport write, so
    // the repository's serialized writes make `failed` the FINAL persisted state (it cannot regress
    // to pendingTransport) — and do NOT insert a _PendingSend into the disposed delivery.
    if (!alive()) {
      await _safeMark(stored.id, G2dDeliveryStatus.failed);
      _notify();
      return;
    }
    final _PendingSend record = _PendingSend(
      id: stored.id,
      envelope: envelope,
      generation: generation,
    );
    _pending[stored.id] = record;
    _notify();
    await _attempt(record);
  }

  /// Drops any in-flight outbound tracking for [messageId] so a local deletion is never
  /// resubmitted by a background retry, and a later acknowledgement cannot act on it. This
  /// touches only in-memory pending state: it does not change the protocol, ACK semantics,
  /// generation handling, or any persisted record.
  void cancel(String messageId) {
    final _PendingSend? record = _pending.remove(messageId);
    record?.timer?.cancel();
  }

  /// Re-sends an already-persisted message under its original id (bounded attempts reset).
  Future<void> retry(String messageId) async {
    final _PendingSend? existing = _pending[messageId];
    if (existing != null) {
      existing.attempts = 0;
      _schedule(existing, Duration.zero);
      return;
    }
    final List<G2dMessage> all = await repository.listFor(conversationId);
    final G2dMessage? message =
        all.where((G2dMessage m) => m.id == messageId).firstOrNull;
    if (message == null) return;
    await _submitNew(message);
  }

  Future<void> _attempt(_PendingSend record) async {
    if (_disposed || record.generation != _generation) return;
    if (!transport.isReady) {
      _scheduleNext(record, 'not-ready');
      return;
    }
    // Mark the record submitted with NO await between this assignment and the send invocation, so a
    // concurrent dispose() can never mistake an already-handed transport operation for a
    // never-submitted one. The assignment and transport.send(...) form one synchronous sequence.
    record.submitted = true;
    final G2dSendResult result = await transport.send(record.envelope);
    if (_disposed || record.generation != _generation) return;
    switch (result) {
      case G2dSendResult.accepted:
        record.attempts += 1;
        await _safeMark(record.id, G2dDeliveryStatus.transportAccepted);
        _notify();
        _startAckTimer(record);
        break;
      case G2dSendResult.busy:
      case G2dSendResult.unavailable:
      case G2dSendResult.disconnected:
      case G2dSendResult.failed:
        _scheduleNext(record, result.name);
        break;
    }
  }

  void _scheduleNext(_PendingSend record, String reason) {
    record.attempts += 1;
    if (record.attempts >= maxSendAttempts) {
      _pending.remove(record.id);
      unawaited(_safeMark(record.id, G2dDeliveryStatus.failed).then((_) => _notify()));
      return;
    }
    _schedule(record, _retryDelay);
  }

  void _schedule(_PendingSend record, Duration delay) {
    record.timer?.cancel();
    final int generation = record.generation;
    record.timer = Timer(delay, () {
      if (_disposed || generation != _generation) return;
      unawaited(_attempt(record));
    });
  }

  void _startAckTimer(_PendingSend record) {
    record.timer?.cancel();
    final int generation = record.generation;
    record.timer = Timer(_ackTimeout, () {
      if (_disposed || generation != _generation) return;
      // No acknowledgement within the deadline: bounded retry under the same id, which the
      // receiver deduplicates. Exhausting attempts marks the message failed (not delivered).
      _scheduleNext(record, 'ack-timeout');
    });
  }

  // --- inbound ------------------------------------------------------------

  Future<void> _onInbound(Uint8List bytes) async {
    if (_disposed) return;
    final int generation = _generation;
    final G2dMessageEnvelope envelope;
    try {
      envelope = G2dMessageEnvelopeCodec.decode(bytes);
    } on FormatException {
      // Malformed / unsupported / oversized: reject, never acknowledge, never insert.
      return;
    }
    if (envelope.isAck) {
      _handleAck(envelope.messageId, envelope.conversationId);
      return;
    }
    // Message: persist-before-ack, keyed on the stable id.
    final G2dMessage inbound = G2dMessage(
      id: envelope.messageId,
      conversationId: envelope.conversationId,
      body: envelope.body!,
      createdAtMillis: _nowMillis(),
      localStatus: G2dMessageLocalStatus.storedLocally,
      // Inbound from a peer application: the only messages that can be "unread".
      incoming: true,
    );
    final G2dReceiveOutcome outcome;
    try {
      outcome = await repository.receiveRemote(inbound);
    } on G2dMessageException {
      return; // storage failure: do not acknowledge a message we could not persist.
    }
    if (_disposed || generation != _generation) return;
    if (outcome == G2dReceiveOutcome.conflict) {
      // Same id, different content: leave the original untouched and do not ack.
      return;
    }
    // stored or duplicate → acknowledge (a lost ack is recovered on the sender's retry).
    final Uint8List ack = G2dMessageEnvelopeCodec.encodeAck(
      messageId: envelope.messageId,
      conversationId: envelope.conversationId,
    );
    await transport.send(ack); // A failed ack send is harmless: the retry dedups to duplicate.
    _notify();
  }

  void _handleAck(String messageId, String ackConversationId) {
    final _PendingSend? record = _pending[messageId];
    if (record == null) return; // unrelated / already resolved / stale ack: ignore.
    if (record.generation != _generation) return;
    record.timer?.cancel();
    _pending.remove(messageId);
    unawaited(_safeMark(messageId, G2dDeliveryStatus.receivedRemotelyUnverified)
        .then((_) => _notify()));
  }

  // --- lifecycle ----------------------------------------------------------

  /// Invalidates every in-flight attempt/timer and clears the pending set. Called when the
  /// transport link goes down; locally persisted messages keep their last honest status and
  /// can be retried manually once a link exists. No reconnect is attempted.
  void reset() {
    _generation += 1;
    for (final _PendingSend record in _pending.values) {
      record.timer?.cancel();
    }
    _pending.clear();
    _notify();
  }

  Future<void> _safeMark(String id, G2dDeliveryStatus status) async {
    try {
      await repository.markDelivery(id, status);
    } on G2dMessageException {
      // The message was deleted or is otherwise gone: nothing to update. Never recreate it.
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final _PendingSend record in _pending.values) {
      record.timer?.cancel();
      // A record never handed to transport.send() has no in-flight operation to preserve, so
      // abandoning its scheduled retry is a truthful failure. Persist the existing `failed` status
      // so the message becomes retry-eligible instead of stranded at pendingTransport. This write is
      // enqueued AFTER the earlier pendingTransport write (which _submitNew awaits before inserting
      // the record), and markDelivery is serialized, so `failed` is the final persisted state.
      // Records already handed to the transport (submitted) keep their in-flight/accepted behavior
      // untouched; this delivery is dead, so the write cannot clobber a later fresh-retry transition.
      if (!record.submitted) {
        unawaited(_safeMark(record.id, G2dDeliveryStatus.failed));
      }
    }
    _pending.clear();
    unawaited(_inboundSub?.cancel());
    _inboundSub = null;
    super.dispose();
  }

  static int _systemMillis() => DateTime.now().millisecondsSinceEpoch;
}

class _PendingSend {
  _PendingSend({
    required this.id,
    required this.envelope,
    required this.generation,
  });

  final String id;
  final Uint8List envelope;
  final int generation;
  int attempts = 0;
  Timer? timer;

  /// Whether this record has ever been handed to `transport.send()`. Set synchronously in
  /// [_attempt] immediately before the send invocation. In-memory only: it is never persisted and
  /// adds no wire/schema state. [dispose] uses it to tell a never-submitted scheduled retry (safe to
  /// mark `failed`) apart from an already-handed transport operation (must keep in-flight behavior).
  bool submitted = false;
}
