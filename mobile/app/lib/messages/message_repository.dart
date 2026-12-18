import 'dart:async';
import 'dart:math';

import 'message.dart';
import 'message_store.dart';

/// The message persistence use cases: list, append, idempotent insert, delete, and the
/// delivery-metadata updates the application send path needs.
///
/// This class still performs **no transport submission and no acknowledgement** itself.
/// It is the single, serialized persistence point that `G2dMessageDelivery` (the send /
/// receive service) drives: persist-before-send, `markDelivery` for the sender's
/// lifecycle, and `receiveRemote` for the receiver's dedup. Keeping every write here
/// means the delivery service can never bypass encrypted storage or create a competing
/// source of truth. A returned message means "stored on this device" — never delivered.
enum G2dReceiveOutcome {
  /// A new logical message was stored for the first time.
  stored,

  /// The same logical message (same id and content) was already stored; no write, no
  /// duplicate row. The receiver still acknowledges it.
  duplicate,

  /// The id already carries *different* content; the original is left untouched and the
  /// receiver must not acknowledge.
  conflict,
}

/// How much stored activity one conversation has, for the conversation list.
///
/// It is deliberately thin: a count and the most recent stored message, or `null` when the
/// conversation has none. It carries no delivery promise — [last] is the message whatever its
/// [G2dMessage.deliveryStatus], and a caller that shows a status hint must read that field and
/// describe it honestly. A count of zero is a real answer, not an error.
class G2dConversationActivity {
  const G2dConversationActivity({
    required this.count,
    this.last,
    this.unread = 0,
  });

  /// Number of messages stored for the conversation on this device.
  final int count;

  /// The most recently created stored message, or `null` when there are none.
  final G2dMessage? last;

  /// Number of incoming messages created after the conversation's read watermark. Outgoing
  /// messages, delivery/ACK updates and pre-existing records never contribute; a duplicate
  /// inbound is a single stored row, so it is counted at most once. This is a purely local
  /// UI signal — it is not a read receipt and nothing about it leaves the device.
  final int unread;

  bool get isEmpty => count == 0 || last == null;

  bool get hasUnread => unread > 0;

  static const G2dConversationActivity none =
      G2dConversationActivity(count: 0, last: null);
}

class G2dMessageRepository {
  G2dMessageRepository({
    required this.store,
    int Function()? nowMillis,
    String Function()? newId,
  })  : _nowMillis = nowMillis ?? _systemMillis,
        _newId = newId ?? _randomId;

  final G2dMessageStore store;
  final int Function() _nowMillis;
  final String Function() _newId;

  Future<void> _tail = Future<void>.value();

  /// Whether messages survive a restart, as reported by the store.
  bool get isPersistent => store.isPersistent;

  /// Oldest first, as a conversation reads.
  Future<List<G2dMessage>> listFor(String conversationId) async {
    final List<G2dMessage> all = await store.load();
    final List<G2dMessage> matching = all
        .where((G2dMessage message) => message.conversationId == conversationId)
        .toList();
    matching.sort((G2dMessage a, G2dMessage b) {
      final int byTime = a.createdAtMillis.compareTo(b.createdAtMillis);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
    return List<G2dMessage>.unmodifiable(matching);
  }

  /// Per-conversation stored activity for the conversation list.
  ///
  /// The store is read **once** and summarised for every requested id, so a list of many
  /// conversations costs one document load rather than one per row. Every requested id is
  /// present in the returned map — with [G2dConversationActivity.none] when it has no stored
  /// messages — so the caller never has to guess whether a missing key means "empty" or
  /// "not asked". [last] is the message with the greatest creation time (ties broken by id),
  /// which is what the list shows as the preview. This is a read: it writes nothing and makes
  /// no claim about any message leaving the device.
  Future<Map<String, G2dConversationActivity>> activityFor(
    Iterable<String> conversationIds, {
    Map<String, int> lastReadMillis = const <String, int>{},
  }) async {
    final Set<String> requested = conversationIds.toSet();
    final Map<String, G2dConversationActivity> result =
        <String, G2dConversationActivity>{
      for (final String id in requested) id: G2dConversationActivity.none,
    };
    if (requested.isEmpty) {
      return result;
    }
    final List<G2dMessage> all = await store.load();
    for (final G2dMessage message in all) {
      if (!requested.contains(message.conversationId)) {
        continue;
      }
      final G2dConversationActivity current =
          result[message.conversationId]!;
      final int watermark = lastReadMillis[message.conversationId] ?? 0;
      final bool unreadNow =
          message.incoming && message.createdAtMillis > watermark;
      result[message.conversationId] = G2dConversationActivity(
        count: current.count + 1,
        last: _moreRecent(message, current.last),
        unread: current.unread + (unreadNow ? 1 : 0),
      );
    }
    return result;
  }

  /// The later of two messages by creation time, ties broken by id; `null` loses to any
  /// message so the first one seen becomes [G2dConversationActivity.last].
  static G2dMessage _moreRecent(G2dMessage candidate, G2dMessage? current) {
    if (current == null) {
      return candidate;
    }
    final int byTime =
        candidate.createdAtMillis.compareTo(current.createdAtMillis);
    if (byTime != 0) {
      return byTime > 0 ? candidate : current;
    }
    return candidate.id.compareTo(current.id) >= 0 ? candidate : current;
  }

  /// Conversation ids on this device that have at least one stored message whose body
  /// contains [query], case-insensitively.
  ///
  /// The store is read **once** and scanned, so a search costs one document load rather
  /// than one per conversation. The query is trimmed; an empty or whitespace-only query
  /// matches nothing (returns an empty set) rather than everything, so callers only invoke
  /// it for a real search term. This is a read: it writes nothing and makes no claim about
  /// any message leaving the device.
  Future<Set<String>> conversationIdsMatching(String query) async {
    final String needle = query.trim().toLowerCase();
    if (needle.isEmpty) {
      return const <String>{};
    }
    final List<G2dMessage> all = await store.load();
    final Set<String> ids = <String>{};
    for (final G2dMessage message in all) {
      if (message.body.toLowerCase().contains(needle)) {
        ids.add(message.conversationId);
      }
    }
    return ids;
  }

  /// Stores [body] locally in [conversationId] under a freshly generated id.
  ///
  /// Throws [G2dMessageException] for an unusable body, and rethrows whatever the
  /// store throws — a failed write is never reported as saved, and nothing is
  /// returned in that case.
  Future<G2dMessage> append({
    required String conversationId,
    required String body,
  }) async {
    final String trimmed = body.trim();
    if (trimmed.isEmpty) {
      throw const G2dMessageException('A message needs some text.');
    }
    if (trimmed.length > G2dMessage.maxBodyLength) {
      throw G2dMessageException(
        'A message must be at most ${G2dMessage.maxBodyLength} characters.',
      );
    }
    // Build the message with a fresh stable id, then route it through the single
    // idempotent write path so append and insert share one serialized insertion.
    return insert(
      G2dMessage(
        id: _newId(),
        conversationId: conversationId,
        body: trimmed,
        createdAtMillis: _nowMillis(),
        // The write below is what makes this true; if it throws, this value never
        // reaches the caller.
        localStatus: G2dMessageLocalStatus.storedLocally,
      ),
    );
  }

  /// Persists an already-formed [message], preserving its id. This is the idempotent
  /// insertion primitive a future send/retry path would use so that resubmitting the
  /// same logical message never creates a duplicate row.
  ///
  /// - No message with this id yet → the message is stored and returned.
  /// - An identical message (same id and every field) already exists → no-op: the
  ///   existing message is returned and nothing is rewritten.
  /// - A *different* message already carries this id → rejected with
  ///   [G2dMessageException]; an id is never silently reassigned to new content.
  ///
  /// A returned message means "stored on this device" only — never delivered. This
  /// method performs no transport submission and no acknowledgement.
  Future<G2dMessage> insert(G2dMessage message) {
    return _serialize(() async {
      final List<G2dMessage> all = List<G2dMessage>.of(await store.load());
      final int existingIndex = all.indexWhere(
        (G2dMessage m) => m.id == message.id,
      );
      if (existingIndex != -1) {
        final G2dMessage existing = all[existingIndex];
        if (existing == message) {
          return existing; // idempotent: the identical logical message is already stored
        }
        throw const G2dMessageException(
          'A different message already uses this identifier.',
        );
      }
      all.add(message);
      await store.save(all);
      return message;
    });
  }

  /// Updates only the delivery lifecycle of the stored message with [messageId], leaving
  /// its id, conversation, body, timestamp and local status untouched. This is how the
  /// send path advances `pendingTransport → transportAccepted → receivedRemotelyUnverified`
  /// (or `failed`) without ever creating a second logical row.
  ///
  /// Throws [G2dMessageException] when the id is unknown (for example the message was
  /// deleted while a transport callback was in flight) — a status update never resurrects
  /// or rewrites a message that is gone.
  Future<G2dMessage> markDelivery(
    String messageId,
    G2dDeliveryStatus status,
  ) {
    return _serialize(() async {
      final List<G2dMessage> all = List<G2dMessage>.of(await store.load());
      final int index = all.indexWhere((G2dMessage m) => m.id == messageId);
      if (index == -1) {
        throw const G2dMessageException(
          'No message with that identifier exists.',
        );
      }
      final G2dMessage updated = all[index].withDeliveryStatus(status);
      all[index] = updated;
      await store.save(all);
      return updated;
    });
  }

  /// Persists one inbound remote message exactly once, keyed on its stable id.
  ///
  /// * Unknown id → stored as a new message → [G2dReceiveOutcome.stored].
  /// * Same id with the same conversation and body → no write → [G2dReceiveOutcome.duplicate]
  ///   (the receiver still acknowledges, so a lost ACK can be recovered on retry).
  /// * Same id with different content → [G2dReceiveOutcome.conflict]; the original is never
  ///   overwritten and the receiver must not acknowledge.
  ///
  /// The caller supplies the already-decoded message (id/conversation/body from the
  /// envelope, plus this device's arrival time). No transport action happens here.
  Future<G2dReceiveOutcome> receiveRemote(G2dMessage message) {
    return _serialize(() async {
      final List<G2dMessage> all = List<G2dMessage>.of(await store.load());
      final int index = all.indexWhere((G2dMessage m) => m.id == message.id);
      if (index != -1) {
        final G2dMessage existing = all[index];
        final bool sameLogicalContent =
            existing.conversationId == message.conversationId &&
                existing.body == message.body;
        return sameLogicalContent
            ? G2dReceiveOutcome.duplicate
            : G2dReceiveOutcome.conflict;
      }
      all.add(message);
      await store.save(all);
      return G2dReceiveOutcome.stored;
    });
  }

  /// Removes one stored message by id.
  ///
  /// Throws [G2dMessageException] when the id is unknown, so a repeated tap cannot
  /// report success for a message that was already gone.
  Future<void> delete(String messageId) {
    return _serialize(() async {
      final List<G2dMessage> all = List<G2dMessage>.of(await store.load());
      final int before = all.length;
      all.removeWhere((G2dMessage message) => message.id == messageId);
      if (all.length == before) {
        throw const G2dMessageException(
          'No message with that identifier exists.',
        );
      }
      await store.save(all);
    });
  }

  /// Removes every stored message belonging to [conversationId].
  ///
  /// Used when a conversation is deleted. Absent conversations are not an error:
  /// there is simply nothing to remove.
  Future<void> deleteFor(String conversationId) {
    return _serialize(() async {
      final List<G2dMessage> all = List<G2dMessage>.of(await store.load());
      final int before = all.length;
      all.removeWhere(
        (G2dMessage message) => message.conversationId == conversationId,
      );
      if (all.length == before) {
        return;
      }
      await store.save(all);
    });
  }

  Future<T> _serialize<T>(Future<T> Function() action) async {
    final Future<void> previous = _tail;
    final Completer<void> gate = Completer<void>();
    _tail = gate.future;
    await previous;
    try {
      return await action();
    } finally {
      gate.complete();
    }
  }

  static int _systemMillis() => DateTime.now().millisecondsSinceEpoch;

  static String _randomId() {
    final Random random = Random.secure();
    final StringBuffer buffer = StringBuffer();
    for (var index = 0; index < 16; index += 1) {
      buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }
}
