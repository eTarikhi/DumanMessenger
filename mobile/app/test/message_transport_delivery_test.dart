import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:duman_messenger/ble/g2c_ble_bridge.dart';
import 'package:duman_messenger/ble/g2c_ble_status.dart';
import 'package:duman_messenger/ble/g2c_frame_channel.dart';
import 'package:duman_messenger/messages/g2d_message_envelope.dart';
import 'package:duman_messenger/messages/message.dart';
import 'package:duman_messenger/messages/message_repository.dart';
import 'package:duman_messenger/messages/message_store.dart';
import 'package:duman_messenger/messaging/g2d_message_delivery.dart';
import 'package:duman_messenger/messaging/g2d_message_transport.dart';

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------

/// A deterministic in-process [G2dMessageTransport]. It records every submitted
/// envelope, lets the test drive readiness, and can inject a per-send result.
class _FakeTransport implements G2dMessageTransport {
  _FakeTransport();

  bool ready = true;
  G2dSendResult nextResult = G2dSendResult.accepted;
  final List<Uint8List> sent = <Uint8List>[];
  final StreamController<Uint8List> _inbound =
      StreamController<Uint8List>.broadcast();
  final StreamController<bool> _link = StreamController<bool>.broadcast();

  @override
  bool get isReady => ready;

  @override
  Future<G2dSendResult> send(Uint8List envelope) async {
    if (!ready) return G2dSendResult.unavailable;
    sent.add(envelope);
    return nextResult;
  }

  @override
  Stream<Uint8List> get inboundEnvelopes => _inbound.stream;

  @override
  Stream<bool> get linkUp => _link.stream;

  /// Simulates an inbound application frame arriving from a peer.
  void deliver(Uint8List bytes) => _inbound.add(bytes);

  /// Flips readiness and notifies link listeners (a real transition).
  void setLink(bool up) {
    ready = up;
    _link.add(up);
  }

  List<G2dMessageEnvelope> decodedSent() =>
      sent.map(G2dMessageEnvelopeCodec.decode).toList(growable: false);

  List<G2dMessageEnvelope> acksSent() =>
      decodedSent().where((e) => e.isAck).toList(growable: false);

  Future<void> shutDown() async {
    await _inbound.close();
    await _link.close();
  }
}

/// A [G2dMessageTransport] whose send() returns a future held open by a [Completer],
/// so a test can dispose the delivery while the transport submission is still in flight
/// and then complete it — exercising the late-completion-after-disposal path.
class _GatedSendTransport implements G2dMessageTransport {
  _GatedSendTransport();

  bool ready = true;
  final List<Uint8List> sent = <Uint8List>[];
  final List<Completer<G2dSendResult>> _gates = <Completer<G2dSendResult>>[];
  final StreamController<Uint8List> _inbound =
      StreamController<Uint8List>.broadcast();
  final StreamController<bool> _link = StreamController<bool>.broadcast();

  @override
  bool get isReady => ready;

  @override
  Future<G2dSendResult> send(Uint8List envelope) {
    sent.add(envelope);
    final Completer<G2dSendResult> c = Completer<G2dSendResult>();
    _gates.add(c);
    return c.future;
  }

  /// Completes the oldest outstanding send with [result].
  void completeNext([G2dSendResult result = G2dSendResult.accepted]) =>
      _gates.removeAt(0).complete(result);

  @override
  Stream<Uint8List> get inboundEnvelopes => _inbound.stream;

  @override
  Stream<bool> get linkUp => _link.stream;

  Future<void> shutDown() async {
    for (final Completer<G2dSendResult> c in _gates) {
      if (!c.isCompleted) c.complete(G2dSendResult.failed);
    }
    _gates.clear();
    await _inbound.close();
    await _link.close();
  }
}

/// A [G2dMessageStore] that can be made to fail, to exercise persist-before-ack
/// and storage-failure paths without a device.
class _FlakyStore implements G2dMessageStore {
  _FlakyStore();
  List<G2dMessage> backing = <G2dMessage>[];
  bool failSave = false;

  @override
  String get storeKind => 'flaky';
  @override
  bool get isPersistent => false;
  @override
  Future<List<G2dMessage>> load() async => List<G2dMessage>.of(backing);
  @override
  Future<void> save(List<G2dMessage> messages) async {
    if (failSave) {
      throw const G2dMessageException('simulated storage failure');
    }
    backing = List<G2dMessage>.of(messages);
  }
}

/// A [G2dMessageStore] whose [save] can be held pending via [gate], so an inbound
/// persistence can be observed straddling a delivery disposal (STEP 87).
class _GatedSaveStore implements G2dMessageStore {
  _GatedSaveStore();
  List<G2dMessage> backing = <G2dMessage>[];
  Completer<void>? gate;

  @override
  String get storeKind => 'gated';
  @override
  bool get isPersistent => false;
  @override
  Future<List<G2dMessage>> load() async => List<G2dMessage>.of(backing);
  @override
  Future<void> save(List<G2dMessage> messages) async {
    final Completer<void>? g = gate;
    if (g != null) {
      await g.future;
    }
    backing = List<G2dMessage>.of(messages);
  }
}

/// A [G2dMessageStore] that holds a [save] pending only when the saved content contains a message
/// in [gateOn] status, so a test can straddle a disposal across a SPECIFIC status write (e.g. the
/// pendingTransport write) while earlier saves (e.g. the initial append at status none) proceed.
class _GatedStatusStore implements G2dMessageStore {
  _GatedStatusStore();
  List<G2dMessage> backing = <G2dMessage>[];
  Completer<void>? gate;
  G2dDeliveryStatus? gateOn;

  @override
  String get storeKind => 'gatedstatus';
  @override
  bool get isPersistent => false;
  @override
  Future<List<G2dMessage>> load() async => List<G2dMessage>.of(backing);
  @override
  Future<void> save(List<G2dMessage> messages) async {
    final Completer<void>? g = gate;
    final G2dDeliveryStatus? on = gateOn;
    if (g != null && on != null && messages.any((m) => m.deliveryStatus == on)) {
      await g.future;
    }
    backing = List<G2dMessage>.of(messages);
  }
}

/// Minimal controllable [G2cBleApi] for exercising the production bridge.
class _FakeBleApi implements G2cBleApi {
  _FakeBleApi();
  final StreamController<G2cBleStatus> status =
      StreamController<G2cBleStatus>.broadcast();
  G2cBleStatus? nextSendStatus;
  int? lastSendType;
  List<int>? lastSendPayload;

  @override
  Stream<G2cBleStatus> watchStatus() => status.stream;

  @override
  Stream<G2cLinkFrame> watchFrames() => const Stream<G2cLinkFrame>.empty();

  @override
  Future<G2cBleStatus> sendTestFrame(int type, List<int> payload) async {
    lastSendType = type;
    lastSendPayload = payload;
    return nextSendStatus ??
        const G2cBleStatus(
          state: G2cLinkState.serviceReady,
          authenticated: false,
          testOnly: true,
          transportOutcome: G2cTransportOutcome.queued,
        );
  }

  @override
  Future<G2cBleStatus> refresh() async => const G2cBleStatus(
      state: G2cLinkState.disconnected, authenticated: false, testOnly: true);
  @override
  Future<G2cBleStatus> startDiscovery() async => refresh();
  @override
  Future<G2cBleStatus> stopDiscovery() async => refresh();
  @override
  Future<G2cBleStatus> connect(String peerId) async => refresh();
  @override
  Future<G2cBleStatus> disconnect() async => refresh();
  @override
  Future<G2cBleStatus> startServer() async => refresh();
  @override
  Future<G2cBleStatus> stopServer() async => refresh();
  @override
  Future<G2cBleStatus> openPermissionSettings() async => refresh();

  Future<void> shutDown() async => status.close();
}

// ---------------------------------------------------------------------------
// Envelope codec
// ---------------------------------------------------------------------------

void main() {
  group('envelope codec', () {
    test('round-trips a message', () {
      final bytes = G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'abc123',
        conversationId: 'conv9',
        body: 'hello world',
      );
      final env = G2dMessageEnvelopeCodec.decode(bytes);
      expect(env.isMessage, isTrue);
      expect(env.messageId, 'abc123');
      expect(env.conversationId, 'conv9');
      expect(env.body, 'hello world');
    });

    test('round-trips an ack with no body', () {
      final bytes = G2dMessageEnvelopeCodec.encodeAck(
        messageId: 'abc123',
        conversationId: 'conv9',
      );
      final env = G2dMessageEnvelopeCodec.decode(bytes);
      expect(env.isAck, isTrue);
      expect(env.body, isNull);
    });

    test('encodes deterministically (same input → same bytes)', () {
      final a = G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'm1',
        conversationId: 'c1',
        body: 'x',
      );
      final b = G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'm1',
        conversationId: 'c1',
        body: 'x',
      );
      expect(a, b);
    });

    test('rejects an unsupported version', () {
      final bytes = Uint8List.fromList(<int>[
        99, // version
        1,
        2,
        ...'m1'.codeUnits,
        2,
        ...'c1'.codeUnits,
        0,
        1,
        ...'x'.codeUnits,
      ]);
      expect(
        () => G2dMessageEnvelopeCodec.decode(bytes),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects an unknown kind', () {
      final bytes = Uint8List.fromList(<int>[
        1,
        7, // unknown kind
        2,
        ...'m1'.codeUnits,
        2,
        ...'c1'.codeUnits,
      ]);
      expect(
        () => G2dMessageEnvelopeCodec.decode(bytes),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects a truncated envelope', () {
      final bytes = G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'm1',
        conversationId: 'c1',
        body: 'hello',
      );
      expect(
        () => G2dMessageEnvelopeCodec.decode(
          Uint8List.fromList(bytes.sublist(0, bytes.length - 2)),
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects trailing bytes after an ack', () {
      final bytes = Uint8List.fromList(<int>[
        ...G2dMessageEnvelopeCodec.encodeAck(
            messageId: 'm1', conversationId: 'c1'),
        0x00,
      ]);
      expect(
        () => G2dMessageEnvelopeCodec.decode(bytes),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects an empty body', () {
      expect(
        () => G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'm1',
          conversationId: 'c1',
          body: '',
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects surrounding whitespace in a body', () {
      expect(
        () => G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'm1',
          conversationId: 'c1',
          body: ' padded ',
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects a malformed id (uppercase / symbols)', () {
      expect(
        () => G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'Bad-Id',
          conversationId: 'c1',
          body: 'x',
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects a body that exceeds the single-frame bound', () {
      final tooBig = 'a'.times(G2dMessageEnvelopeCodec.maxBodyBytes + 1);
      expect(
        () => G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'm1',
          conversationId: 'c1',
          body: tooBig,
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('accepts a body exactly at the bound and fits one frame', () {
      final maxBody = 'a'.times(G2dMessageEnvelopeCodec.maxBodyBytes);
      final bytes = G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'm' * 64,
        conversationId: 'c' * 64,
        body: maxBody,
      );
      expect(bytes.length, lessThanOrEqualTo(G2dMessageEnvelopeCodec.maxEnvelopeBytes));
      final env = G2dMessageEnvelopeCodec.decode(bytes);
      expect(env.body, maxBody);
    });

    test('rejects a non-UTF-8 body on decode', () {
      // Hand-build a message envelope whose body bytes are invalid UTF-8.
      final body = <int>[0xC3, 0x28]; // classic invalid 2-byte sequence
      final bytes = Uint8List.fromList(<int>[
        1,
        1,
        2,
        ...'m1'.codeUnits,
        2,
        ...'c1'.codeUnits,
        (body.length >> 8) & 0xff,
        body.length & 0xff,
        ...body,
      ]);
      expect(
        () => G2dMessageEnvelopeCodec.decode(bytes),
        throwsA(isA<FormatException>()),
      );
    });

    test('toString never leaks the body', () {
      final env = G2dMessageEnvelopeCodec.decode(
        G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'm1',
          conversationId: 'c1',
          body: 'secret-body',
        ),
      );
      expect(env.toString(), isNot(contains('secret-body')));
    });
  });

  // -------------------------------------------------------------------------
  // Sender (delivery service)
  // -------------------------------------------------------------------------

  group('sender delivery', () {
    late G2dMessageRepository repo;
    late _FakeTransport transport;
    late G2dMessageDelivery delivery;

    setUp(() {
      repo = G2dMessageRepository(store: G2dInMemoryMessageStore());
      transport = _FakeTransport();
      delivery = G2dMessageDelivery(
        repository: repo,
        transport: transport,
        conversationId: 'c1',
        ackTimeout: const Duration(seconds: 10),
        retryDelay: const Duration(milliseconds: 15),
      )..start();
    });

    tearDown(() async {
      delivery.dispose();
      await transport.shutDown();
    });

    test('persists before submitting, and records the stable id', () async {
      final stored = await delivery.send('first message');
      // The message is in the store under its own id.
      final all = await repo.listFor('c1');
      expect(all.map((m) => m.id), contains(stored.id));
      // The transport received exactly one envelope carrying that same id.
      expect(transport.sent.length, 1);
      final env = G2dMessageEnvelopeCodec.decode(transport.sent.single);
      expect(env.isMessage, isTrue);
      expect(env.messageId, stored.id);
    });

    test('transport acceptance is distinct from a remote ack', () async {
      final stored = await delivery.send('hi');
      // After acceptance (no ack yet) the honest state is transportAccepted.
      var m = (await repo.listFor('c1')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.transportAccepted);

      // Deliver the ack → state advances to receivedRemotelyUnverified.
      transport.deliver(
        G2dMessageEnvelopeCodec.encodeAck(
          messageId: stored.id,
          conversationId: 'c1',
        ),
      );
      await _drain();
      m = (await repo.listFor('c1')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.receivedRemotelyUnverified);
    });

    test('with no connection the message stays local and is marked failed', () async {
      transport.ready = false; // no usable link at submit time
      final stored = await delivery.send('offline');
      // Bounded attempts (not-ready) then a failed state; the message is never dropped.
      await _settle(() async => (await repo.listFor('c1'))
              .firstWhere((m) => m.id == stored.id)
              .deliveryStatus ==
          G2dDeliveryStatus.failed);
      final m = (await repo.listFor('c1')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.failed);
      expect(m.body, 'offline');
      expect(transport.sent, isEmpty); // nothing was ever submitted
    });

    test('a transport failure never deletes the local message', () async {
      transport.nextResult = G2dSendResult.failed;
      final stored = await delivery.send('keep me');
      // Bounded retries then failure; the message survives.
      await _settle(() async => (await repo.listFor('c1'))
          .firstWhere((m) => m.id == stored.id)
          .deliveryStatus ==
          G2dDeliveryStatus.failed);
      final m = (await repo.listFor('c1')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.failed);
      expect(m.body, 'keep me');
    });

    test('retry re-sends the SAME id and creates no second message', () async {
      final stored = await delivery.send('retry me');
      final before = (await repo.listFor('c1')).length;
      await delivery.retry(stored.id);
      await _drain();
      final after = await repo.listFor('c1');
      expect(after.length, before); // no duplicate row
      expect(after.where((m) => m.id == stored.id).length, 1);
      // At least two envelopes went out for the same id.
      expect(transport.sent.length, greaterThanOrEqualTo(2));
      for (final e in transport.decodedSent().where((e) => e.isMessage)) {
        expect(e.messageId, stored.id);
      }
    });

    test('an unrelated ack is ignored', () async {
      final stored = await delivery.send('mine');
      transport.deliver(
        G2dMessageEnvelopeCodec.encodeAck(
          messageId: 'someoneelse',
          conversationId: 'c1',
        ),
      );
      await _drain();
      final m = (await repo.listFor('c1')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.transportAccepted);
    });

    test('a duplicate ack does not corrupt state', () async {
      final stored = await delivery.send('dup ack');
      final ack = G2dMessageEnvelopeCodec.encodeAck(
        messageId: stored.id,
        conversationId: 'c1',
      );
      transport.deliver(ack);
      await _drain();
      transport.deliver(ack); // second, identical ack
      await _drain();
      final m = (await repo.listFor('c1')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.receivedRemotelyUnverified);
    });

    test('reset (link down) invalidates a pending attempt; a stale ack is ignored',
        () async {
      final stored = await delivery.send('in flight');
      delivery.reset(); // simulates the owning link dropping
      await _drain();
      // The pending record is gone; delivering its ack must not resurrect it.
      transport.deliver(
        G2dMessageEnvelopeCodec.encodeAck(
          messageId: stored.id,
          conversationId: 'c1',
        ),
      );
      await _drain();
      final m = (await repo.listFor('c1')).firstWhere((x) => x.id == stored.id);
      // Status stays at transportAccepted (the last honest state before reset),
      // NOT advanced by a stale ack.
      expect(m.deliveryStatus, G2dDeliveryStatus.transportAccepted);
    });

    test('a body too large for one frame is kept locally and marked failed',
        () async {
      final big = 'a'.times(G2dMessageEnvelopeCodec.maxBodyBytes + 1);
      final stored = await delivery.send(big);
      await _drain();
      final m = (await repo.listFor('c1')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.failed);
      expect(transport.sent, isEmpty); // nothing was submitted
    });

    test('outbound envelope is attributed to the delivery conversation', () async {
      // STEP 89: the "records the stable id" test above asserts the outbound envelope's
      // messageId but never its conversationId. Pin the attribution source: the envelope must
      // carry the delivery's route-derived, final conversationId — not a mutable UI value.
      final stored = await delivery.send('route attribution');
      expect(transport.sent.length, 1);
      final env = G2dMessageEnvelopeCodec.decode(transport.sent.single);
      expect(env.isMessage, isTrue);
      expect(env.conversationId, 'c1');
      expect(env.messageId, stored.id);
    });

    test('two scopes attribute outbound envelopes to their own conversation, not each other',
        () async {
      // STEP 89 isolation: opening conversation B must not reuse A's route attribution or
      // pending message identity. Each delivery carries its own final conversationId and its
      // own pending map, so each outbound envelope is attributed to its owning scope.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final tA = _FakeTransport();
      final tB = _FakeTransport();
      final dA =
          G2dMessageDelivery(repository: r, transport: tA, conversationId: 'a')..start();
      final dB =
          G2dMessageDelivery(repository: r, transport: tB, conversationId: 'b')..start();
      addTearDown(() async {
        dA.dispose();
        dB.dispose();
        await tA.shutDown();
        await tB.shutDown();
      });
      final fromA = await dA.send('belongs to A');
      final fromB = await dB.send('belongs to B');
      expect(tA.decodedSent().single.conversationId, 'a');
      expect(tB.decodedSent().single.conversationId, 'b');
      // Distinct ids: B did not reuse A's pending message identity.
      expect(fromA.id == fromB.id, isFalse);
      // Each message stored only in its own conversation.
      expect((await r.listFor('a')).map((m) => m.id), contains(fromA.id));
      expect((await r.listFor('a')).map((m) => m.id), isNot(contains(fromB.id)));
      expect((await r.listFor('b')).map((m) => m.id), contains(fromB.id));
      expect((await r.listFor('b')).map((m) => m.id), isNot(contains(fromA.id)));
    });

    test('retry re-sends the original conversation attribution and id', () async {
      // STEP 89: retry must preserve the original conversation on the re-sent envelope. The
      // pending record stores the pre-encoded envelope, so a retry emits the same
      // conversationId (and same id) — never a different conversation.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _FakeTransport();
      final d =
          G2dMessageDelivery(repository: r, transport: t, conversationId: 'a')..start();
      addTearDown(() async {
        d.dispose();
        await t.shutDown();
      });
      final stored = await d.send('retry me');
      await d.retry(stored.id);
      await _drain();
      final msgs = t.decodedSent().where((e) => e.isMessage).toList();
      expect(msgs.length, greaterThanOrEqualTo(2)); // original + retry
      expect(msgs.every((e) => e.conversationId == 'a'), isTrue);
      expect(msgs.every((e) => e.messageId == stored.id), isTrue);
    });

    test('a disposed delivery submits no new outbound frame and never loses the message',
        () async {
      // STEP 90 lifecycle: once disposed, _attempt's _disposed guard must prevent any new
      // transport submission. The message is still persisted locally (never silently dropped).
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _FakeTransport();
      final d =
          G2dMessageDelivery(repository: r, transport: t, conversationId: 'a')..start();
      addTearDown(() async {
        // The body disposes the delivery (that is the scenario under test); tear down only the
        // transport here to avoid a double-dispose assertion.
        await t.shutDown();
      });
      d.dispose();
      final stored = await d.send('after disposal'); // must not throw
      await _drain();
      expect(t.sent, isEmpty); // disposed delivery cannot submit a new outbound frame
      expect((await r.listFor('a')).any((m) => m.id == stored.id), isTrue); // persisted, not lost
    });

    test('dispose during an in-flight send: late completion does not advance status or leak',
        () async {
      // STEP 90 lifecycle: the transport future is held open, the delivery is disposed while
      // the send is in flight, then the transport completes. The late completion must NOT mutate
      // disposed-delivery state — status stays pendingTransport (never advanced to
      // transportAccepted), no ack timer is started, and the frame is not double-submitted.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _GatedSendTransport();
      final d = G2dMessageDelivery(
        repository: r,
        transport: t,
        conversationId: 'a',
        ackTimeout: const Duration(seconds: 10),
      )..start();
      addTearDown(() async {
        // The body disposes the delivery mid-flight; tear down only the transport here.
        await t.shutDown();
      });
      final future = d.send('in flight');
      await _drain();
      expect(t.sent.length, 1); // frame handed to the transport, send future still pending
      d.dispose(); // dispose while the transport submission is in flight
      t.completeNext(); // transport completes AFTER disposal
      final stored = await future; // send() resolves without throwing
      await _drain();
      final m = (await r.listFor('a')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.pendingTransport); // not advanced post-dispose
      expect(t.sent.length, 1); // no duplicate submission
    });

    test('disposal while append is pending: abandoned send lands on failed, never submits, no pending re-insert', () async {
      // STEP 90 follow-up (defect) + STEP 92 (fix): dispose() happens while repository.append() is
      // still awaiting. With the disposal/generation-aware _submitNew, the abandoned send is now
      // recorded with the existing `failed` status (documented to cover abandoned submissions, and
      // retry-eligible) instead of stranding a pendingTransport row; no _PendingSend is re-inserted
      // into the disposed delivery, and no transport frame is submitted.
      final store = _GatedSaveStore()..gate = Completer<void>();
      final r = G2dMessageRepository(store: store);
      final t = _FakeTransport();
      final d = G2dMessageDelivery(repository: r, transport: t, conversationId: 'a')..start();
      var disposed = false;
      addTearDown(() async {
        if (!disposed) d.dispose();
        await t.shutDown();
      });
      final f = d.send('held append'); // append -> load + save (gated)
      await _drain();
      d.dispose(); // dispose while append is still pending
      disposed = true;
      store.gate!.complete(); // append resolves AFTER disposal
      final stored = await f; // send() resolves without throwing
      await _drain();
      final persisted = await r.listFor('a');
      expect(persisted.map((m) => m.id), contains(stored.id)); // never lost
      expect(
        persisted.firstWhere((m) => m.id == stored.id).deliveryStatus,
        G2dDeliveryStatus.failed, // abandoned-before-submission -> failed (STEP 92 fix)
      );
      expect(t.sent, isEmpty); // no transport submission
      expect(d.pendingCount, 0); // no _PendingSend re-inserted after dispose
    });

    test('dispose during the pendingTransport status write: abandoned send lands on failed', () async {
      // STEP 92 second race window: dispose() happens while the pendingTransport write is in
      // flight. The write completes, then _submitNew's post-write disposal check records `failed`
      // (issued after the pendingTransport write, so the repository's serialized writes make
      // `failed` the FINAL state — it cannot regress to pendingTransport). No transport frame and
      // no _PendingSend record result.
      final store = _GatedStatusStore()
        ..gate = Completer<void>()
        ..gateOn = G2dDeliveryStatus.pendingTransport;
      final r = G2dMessageRepository(store: store);
      final t = _FakeTransport();
      final d = G2dMessageDelivery(repository: r, transport: t, conversationId: 'a')..start();
      var disposed = false;
      addTearDown(() async {
        if (!disposed) d.dispose();
        await t.shutDown();
      });
      final f = d.send('held status write'); // append persists (status none, not gated)
      await _drain();
      d.dispose(); // dispose while the pendingTransport write is in flight
      disposed = true;
      store.gate!.complete(); // pendingTransport write resolves AFTER disposal
      final stored = await f; // send() resolves without throwing
      await _drain();
      final m = (await r.listFor('a')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.failed); // final = failed, not pendingTransport
      expect(t.sent, isEmpty); // no transport submission
      expect(d.pendingCount, 0); // no _PendingSend inserted into the disposed delivery
    });

    test('a send abandoned by disposal is retry-eligible and a fresh delivery re-sends the same id/conversation', () async {
      // STEP 92 recoverability: after a send is abandoned (failed) by disposal, a NEW delivery over
      // the same repository can retry it, preserving the original message id and conversation.
      final store = _GatedSaveStore()..gate = Completer<void>();
      final r = G2dMessageRepository(store: store);
      final t1 = _FakeTransport();
      final d1 = G2dMessageDelivery(repository: r, transport: t1, conversationId: 'a')..start();
      var disposed = false;
      addTearDown(() async {
        if (!disposed) d1.dispose();
        await t1.shutDown();
      });
      final f = d1.send('abandoned');
      await _drain();
      d1.dispose();
      disposed = true;
      store.gate!.complete();
      final stored = await f;
      await _drain();
      final m1 = (await r.listFor('a')).firstWhere((x) => x.id == stored.id);
      expect(m1.deliveryStatus, G2dDeliveryStatus.failed); // abandoned -> retry-eligible failed
      final t2 = _FakeTransport();
      final d2 =
          G2dMessageDelivery(repository: r, transport: t2, conversationId: 'a')..start();
      addTearDown(() async {
        d2.dispose();
        await t2.shutDown();
      });
      await d2.retry(stored.id);
      await _drain();
      final envs = t2.decodedSent().where((e) => e.isMessage).toList();
      expect(envs.length, 1);
      expect(envs.single.messageId, stored.id); // same id
      expect(envs.single.conversationId, 'a'); // same conversation
    });

    test('STEP 95: dispose abandons a scheduled not-ready retry -> failed, never submitted, no pending', () async {
      // The STEP 94 strand: transport not ready -> _scheduleNext arms a retry timer -> persisted
      // status pendingTransport. With the approved submitted flag, dispose() now classifies this
      // never-submitted record as the existing `failed` status (retry-eligible) instead of leaving
      // it permanently pendingTransport. No transport frame is submitted and no record survives.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _FakeTransport()..ready = false;
      final d = G2dMessageDelivery(
        repository: r,
        transport: t,
        conversationId: 'a',
        retryDelay: const Duration(seconds: 30), // retry stays armed (never fires during the test)
      )..start();
      var disposed = false;
      addTearDown(() async {
        if (!disposed) d.dispose();
        await t.shutDown();
      });
      final stored = await d.send('not ready yet');
      await _drain();
      expect(
        (await r.listFor('a')).firstWhere((m) => m.id == stored.id).deliveryStatus,
        G2dDeliveryStatus.pendingTransport, // scheduled retry, persisted pending
      );
      expect(t.sent, isEmpty); // never handed to transport.send
      expect(d.pendingCount, 1); // a retry timer + record are live

      d.dispose(); // user closes the screen while the retry is scheduled
      disposed = true;
      await _drain();
      final m = (await r.listFor('a')).firstWhere((x) => x.id == stored.id);
      expect(m.deliveryStatus, G2dDeliveryStatus.failed); // strand resolved to failed
      expect(t.sent, isEmpty); // still no transport submission
      expect(d.pendingCount, 0); // record cleared
    });

    test('STEP 95: a scheduled-retry abandonment is retry-eligible with the same id/conversation', () async {
      // Recovery: once the abandoned scheduled retry is failed, a fresh delivery can retry it,
      // preserving the original message id and conversation id.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t1 = _FakeTransport()..ready = false;
      final d1 = G2dMessageDelivery(
        repository: r,
        transport: t1,
        conversationId: 'a',
        retryDelay: const Duration(seconds: 30),
      )..start();
      var disposed = false;
      addTearDown(() async {
        if (!disposed) d1.dispose();
        await t1.shutDown();
      });
      final stored = await d1.send('scheduled then abandoned');
      await _drain();
      d1.dispose();
      disposed = true;
      await _drain();
      expect(
        (await r.listFor('a')).firstWhere((x) => x.id == stored.id).deliveryStatus,
        G2dDeliveryStatus.failed, // abandoned scheduled retry
      );
      final t2 = _FakeTransport(); // ready
      final d2 =
          G2dMessageDelivery(repository: r, transport: t2, conversationId: 'a')..start();
      addTearDown(() async {
        d2.dispose();
        await t2.shutDown();
      });
      await d2.retry(stored.id);
      await _drain();
      final envs = t2.decodedSent().where((e) => e.isMessage).toList();
      expect(envs.length, 1);
      expect(envs.single.messageId, stored.id); // same id preserved
      expect(envs.single.conversationId, 'a'); // same conversation preserved
    });

    test('STEP 95: dispose does NOT overwrite an in-flight (already-submitted) transport operation', () async {
      // The manager's semantic boundary: a record already handed to transport.send() must keep its
      // existing in-flight behavior. With send() held open (submitted=true set before the call),
      // dispose() must NOT mark it failed; it stays pendingTransport (the post-await guard in
      // _attempt returns because the delivery is disposed, so it also does not advance to accepted).
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _GatedSendTransport(); // ready; send() records the frame and returns a held future
      final d = G2dMessageDelivery(repository: r, transport: t, conversationId: 'a')..start();
      var disposed = false;
      addTearDown(() async {
        if (!disposed) d.dispose();
        await t.shutDown();
      });
      final f = d.send('in flight');
      await _drain();
      expect(t.sent.length, 1); // transport.send has been invoked (submitted)
      expect(
        (await r.listFor('a')).single.deliveryStatus,
        G2dDeliveryStatus.pendingTransport, // awaiting the send result
      );
      d.dispose(); // dispose WHILE the transport submission is in flight
      disposed = true;
      t.completeNext(G2dSendResult.accepted); // the send resolves AFTER disposal
      await f;
      await _drain();
      final m = (await r.listFor('a')).single;
      expect(m.deliveryStatus, isNot(G2dDeliveryStatus.failed)); // never overwritten to failed
      expect(m.deliveryStatus, G2dDeliveryStatus.pendingTransport); // in-flight behavior preserved
      expect(d.pendingCount, 0);
    });

    test('STEP 95: dispose marks multiple scheduled not-ready records failed independently', () async {
      // Several never-submitted records can be scheduled at once; each is an independent
      // _PendingSend, so dispose() classifies each of them to failed on its own.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _FakeTransport()..ready = false;
      final d = G2dMessageDelivery(
        repository: r,
        transport: t,
        conversationId: 'a',
        retryDelay: const Duration(seconds: 30),
      )..start();
      var disposed = false;
      addTearDown(() async {
        if (!disposed) d.dispose();
        await t.shutDown();
      });
      final s1 = await d.send('first not ready');
      final s2 = await d.send('second not ready');
      await _drain();
      expect(d.pendingCount, 2); // two independent scheduled retries
      d.dispose();
      disposed = true;
      await _drain();
      final list = await r.listFor('a');
      expect(
        list.firstWhere((x) => x.id == s1.id).deliveryStatus,
        G2dDeliveryStatus.failed,
      );
      expect(
        list.firstWhere((x) => x.id == s2.id).deliveryStatus,
        G2dDeliveryStatus.failed,
      );
      expect(t.sent, isEmpty); // neither was ever submitted
      expect(d.pendingCount, 0);
    });

    test('STEP 98: isLive reports live _pending membership for the retry gate', () async {
      // The UI gate hides Retry for a live non-failed record and shows it once stranded. isLive is
      // the accessor it relies on, so it must track _pending membership across the lifecycle.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _FakeTransport(); // ready -> accepted
      final d = G2dMessageDelivery(
        repository: r,
        transport: t,
        conversationId: 'a',
        ackTimeout: const Duration(seconds: 30), // ack timer stays armed (record stays live)
      )..start();
      var disposed = false;
      addTearDown(() async {
        if (!disposed) d.dispose();
        await t.shutDown();
      });
      expect(d.isLive('never-sent'), isFalse); // unknown id is not live
      final stored = await d.send('live awaiting ack');
      await _drain();
      expect(
        (await r.listFor('a')).firstWhere((m) => m.id == stored.id).deliveryStatus,
        G2dDeliveryStatus.transportAccepted,
      );
      expect(d.isLive(stored.id), isTrue); // live in _pending -> gate must hide Retry
      d.dispose(); // abandoned: the record leaves _pending
      disposed = true;
      await _drain();
      expect(d.isLive(stored.id), isFalse); // no longer live -> gate may offer stranded recovery
    });
  });

  // -------------------------------------------------------------------------
  // Receiver (delivery service)
  // -------------------------------------------------------------------------

  group('receiver delivery', () {
    late G2dMessageRepository repo;
    late _FakeTransport transport;
    late G2dMessageDelivery delivery;

    setUp(() {
      repo = G2dMessageRepository(store: G2dInMemoryMessageStore());
      transport = _FakeTransport();
      delivery = G2dMessageDelivery(
        repository: repo,
        transport: transport,
        conversationId: 'c1',
      )..start();
    });

    tearDown(() async {
      delivery.dispose();
      await transport.shutDown();
    });

    test('first delivery persists and acknowledges', () async {
      final inbound = G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'remote1',
        conversationId: 'c1',
        body: 'from peer',
      );
      transport.deliver(inbound);
      await _drain();
      final all = await repo.listFor('c1');
      expect(all.where((m) => m.id == 'remote1').length, 1);
      expect(all.firstWhere((m) => m.id == 'remote1').body, 'from peer');
      // Exactly one ack returned.
      expect(transport.acksSent().length, 1);
      expect(transport.acksSent().single.messageId, 'remote1');
    });

    test('duplicate same-content delivery inserts once and still acks', () async {
      final inbound = G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'remote2',
        conversationId: 'c1',
        body: 'same',
      );
      transport.deliver(inbound);
      await _drain();
      transport.deliver(inbound); // duplicate
      await _drain();
      final all = await repo.listFor('c1');
      expect(all.where((m) => m.id == 'remote2').length, 1);
      // Both deliveries acknowledged (a lost ack must be recoverable).
      expect(transport.acksSent().length, 2);
    });

    test('same id with conflicting content is rejected and not acked', () async {
      transport.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'remote3',
        conversationId: 'c1',
        body: 'original',
      ));
      await _drain();
      transport.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'remote3',
        conversationId: 'c1',
        body: 'tampered',
      ));
      await _drain();
      final all = await repo.listFor('c1');
      final msg = all.firstWhere((m) => m.id == 'remote3');
      expect(msg.body, 'original'); // never overwritten
      expect(all.where((m) => m.id == 'remote3').length, 1);
      // Only the first (valid) delivery was acked.
      expect(transport.acksSent().length, 1);
    });

    test('a storage failure does not acknowledge', () async {
      final flakyStore = _FlakyStore();
      final flakyRepo = G2dMessageRepository(store: flakyStore);
      final flakyTransport = _FakeTransport();
      final flakyDelivery = G2dMessageDelivery(
        repository: flakyRepo,
        transport: flakyTransport,
        conversationId: 'c1',
      )..start();
      flakyStore.failSave = true;
      flakyTransport.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'nofail',
        conversationId: 'c1',
        body: 'x',
      ));
      await _drain();
      expect(flakyTransport.acksSent(), isEmpty);
      flakyDelivery.dispose();
      await flakyTransport.shutDown();
    });

    test('malformed and oversized inbound are dropped without ack', () async {
      transport.deliver(Uint8List.fromList(<int>[1, 9, 200, 0, 0, 0]));
      transport.deliver(Uint8List.fromList(List<int>.filled(600, 7)));
      await _drain();
      expect(await repo.listFor('c1'), isEmpty);
      expect(transport.acksSent(), isEmpty);
    });

    test('out-of-order deliveries both persist exactly once', () async {
      transport.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'b', conversationId: 'c1', body: 'second'));
      transport.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'a', conversationId: 'c1', body: 'first'));
      await _drain();
      final all = await repo.listFor('c1');
      expect(all.map((m) => m.id).toSet(), <String>{'a', 'b'});
    });

    test('an ack failure after persistence is harmless (retry dedups)', () async {
      transport.nextResult = G2dSendResult.failed; // ack send fails
      transport.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'ackfail', conversationId: 'c1', body: 'store me'));
      await _drain();
      // Persisted despite the failed ack send.
      expect((await repo.listFor('c1')).where((m) => m.id == 'ackfail').length, 1);
      // A retry of the same message dedups to one row, not two.
      transport.nextResult = G2dSendResult.accepted;
      transport.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'ackfail', conversationId: 'c1', body: 'store me'));
      await _drain();
      expect((await repo.listFor('c1')).where((m) => m.id == 'ackfail').length, 1);
    });

    test('a second start() does not create a duplicate inbound subscription', () async {
      // STEP 86 ownership invariant: start() is guarded (g2d_message_delivery.dart 66) so
      // re-calling it never double-subscribes. A duplicate subscription would run _onInbound
      // twice and emit a SECOND ack for the same message (persistence dedups by id, so the ack
      // count is the discriminator).
      delivery.start(); // already started in setUp; this must be a no-op
      transport.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'once', conversationId: 'c1', body: 'single'));
      await _drain();
      expect((await repo.listFor('c1')).where((m) => m.id == 'once').length, 1);
      expect(transport.acksSent().where((a) => a.messageId == 'once').length, 1);
    });

    test('disposing the delivery cancels its inbound subscription', () async {
      // STEP 86 ownership invariant: after dispose() the transport subscription is cancelled
      // (g2d_message_delivery.dart 283), so a later inbound frame on the same transport is NOT
      // persisted. Uses its own delivery/transport so the shared tearDown never double-disposes.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _FakeTransport();
      final d =
          G2dMessageDelivery(repository: r, transport: t, conversationId: 'c1')..start();
      addTearDown(() async {
        await t.shutDown();
      });
      t.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'pre', conversationId: 'c1', body: 'before dispose'));
      await _drain();
      expect((await r.listFor('c1')).where((m) => m.id == 'pre').length, 1);
      d.dispose(); // cancels _inboundSub
      t.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'post', conversationId: 'c1', body: 'after dispose'));
      await _drain();
      final all = await r.listFor('c1');
      expect(all.where((m) => m.id == 'post').length, 0); // not persisted after dispose
      expect(all.where((m) => m.id == 'pre').length, 1); // earlier one remains
    });

    test('an in-flight receiveRemote persists after dispose but is not acked or notified',
        () async {
      // STEP 87 boundary: _onInbound awaits repository.receiveRemote (222) and only checks
      // _disposed/generation AFTER that await (226). Cancelling the subscription stops NEW
      // events, but an already-started persistence still commits; the post-await guard then
      // suppresses the ack and the notification. So: persisted == true, ack == none, notify == 0.
      final store = _GatedSaveStore();
      final r = G2dMessageRepository(store: store);
      final t = _FakeTransport();
      final d = G2dMessageDelivery(repository: r, transport: t, conversationId: 'c1')..start();
      addTearDown(() async {
        await t.shutDown();
      });
      int notifications = 0;
      d.addListener(() => notifications += 1);

      store.gate = Completer<void>(); // hold the save pending
      t.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'race1', conversationId: 'c1', body: 'in flight'));
      await _drain(); // _onInbound reaches the gated save (receiveRemote pending)

      d.dispose(); // dispose WHILE persistence is in flight

      store.gate!.complete(); // the persistence that already started now commits
      await _drain();

      expect(store.backing.where((m) => m.id == 'race1').length, 1); // persisted
      expect(t.acksSent().where((a) => a.messageId == 'race1').isEmpty, isTrue); // not acked
      expect(notifications, 0); // no post-disposal notification
    });

    test('a late-persisted inbound is not duplicated by a reopened delivery instance',
        () async {
      // Cross-instance isolation (STEP 87): after a disposed delivery late-persists a message,
      // a NEW delivery for the same conversation receiving the SAME id dedups to one row and,
      // being live, acknowledges it. No duplicate insert, no double row.
      final store = _GatedSaveStore();
      final r = G2dMessageRepository(store: store);
      final t = _FakeTransport();
      final d1 = G2dMessageDelivery(repository: r, transport: t, conversationId: 'c1')..start();
      addTearDown(() async {
        await t.shutDown();
      });
      store.gate = Completer<void>();
      t.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'dup1', conversationId: 'c1', body: 'x'));
      await _drain();
      d1.dispose();
      store.gate!.complete();
      await _drain();
      expect(store.backing.where((m) => m.id == 'dup1').length, 1);
      expect(t.acksSent().where((a) => a.messageId == 'dup1').isEmpty, isTrue);

      final d2 =
          G2dMessageDelivery(repository: r, transport: t, conversationId: 'c1')..start();
      addTearDown(() {
        d2.dispose();
      });
      t.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'dup1', conversationId: 'c1', body: 'x'));
      await _drain();
      expect(store.backing.where((m) => m.id == 'dup1').length, 1); // still one row (dedup)
      expect(t.acksSent().where((a) => a.messageId == 'dup1').length, 1); // live instance acks
    });

    test('inbound is attributed to the envelope conversationId, not the delivery scope',
        () async {
      // STEP 88 routing: _onInbound keys the persisted message on envelope.conversationId
      // (g2d_message_delivery.dart 213), NOT the delivery scope's conversationId (which is used
      // only for outbound). A frame declaring conversation 'b', arriving through a scope opened
      // for 'a', must be stored under 'b' and must NOT leak into 'a'. Attribution follows the
      // envelope; it is not authenticated or derived from the route.
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _FakeTransport();
      final d =
          G2dMessageDelivery(repository: r, transport: t, conversationId: 'a')..start();
      addTearDown(() async {
        d.dispose();
        await t.shutDown();
      });
      t.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'x1', conversationId: 'b', body: 'belongs to b'));
      await _drain();
      final inA = await r.listFor('a');
      final inB = await r.listFor('b');
      expect(inA.where((m) => m.id == 'x1').isEmpty, isTrue); // not leaked into scope 'a'
      expect(inB.where((m) => m.id == 'x1').length, 1); // stored under its declared 'b'
      expect(inB.firstWhere((m) => m.id == 'x1').body, 'belongs to b');
      // Exactly one row overall: no duplicate attribution across conversations.
      expect(inA.length + inB.length, 1);
    });

    test('a reused message id in a different conversation conflicts and does not overwrite',
        () async {
      // STEP 88 dedup across conversations: ids are globally unique. 'mx' stored under 'a';
      // a later frame reusing 'mx' but claiming 'b' is a conflict (277-283) -> 'a' untouched,
      // 'b' not created, and the conflicting frame is NOT acknowledged (227-230).
      final r = G2dMessageRepository(store: G2dInMemoryMessageStore());
      final t = _FakeTransport();
      final d =
          G2dMessageDelivery(repository: r, transport: t, conversationId: 'a')..start();
      addTearDown(() async {
        d.dispose();
        await t.shutDown();
      });
      t.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'mx', conversationId: 'a', body: 'in A'));
      await _drain();
      t.deliver(G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'mx', conversationId: 'b', body: 'misattributed into B'));
      await _drain();
      final inA = await r.listFor('a');
      final inB = await r.listFor('b');
      expect(inA.where((m) => m.id == 'mx').length, 1);
      expect(inA.firstWhere((m) => m.id == 'mx').body, 'in A'); // original untouched
      expect(inB.where((m) => m.id == 'mx').isEmpty, isTrue); // not created in B
      expect(t.acksSent().where((a) => a.messageId == 'mx').length, 1); // only the valid one acked
    });
  });

  // -------------------------------------------------------------------------
  // Persistence + compatibility
  // -------------------------------------------------------------------------

  group('persistence and compatibility', () {
    test('a legacy record without deliveryStatus decodes as none', () {
      // The shape written before Increment 11: a version field, but no deliveryStatus.
      final legacy = <String, Object?>{
        'version': G2dMessage.formatVersion,
        'id': 'old1',
        'conversationId': 'c1',
        'body': 'legacy',
        'createdAtMillis': 1000,
        'localStatus': 'stored_locally',
      };
      final m = G2dMessage.fromMap(legacy);
      expect(m.deliveryStatus, G2dDeliveryStatus.none);
    });

    test('an unknown present deliveryStatus is rejected, not repaired', () {
      final bad = <String, Object?>{
        'version': G2dMessage.formatVersion,
        'id': 'old1',
        'conversationId': 'c1',
        'body': 'legacy',
        'createdAtMillis': 1000,
        'localStatus': 'stored_locally',
        'deliveryStatus': 'bogus_state',
      };
      expect(() => G2dMessage.fromMap(bad), throwsA(isA<FormatException>()));
    });

    test('delivery metadata survives an encoded toMap/fromMap round-trip', () async {
      final store = G2dInMemoryMessageStore();
      final repo = G2dMessageRepository(store: store);
      final m = await repo.append(conversationId: 'c1', body: 'x');
      final marked = await repo.markDelivery(m.id, G2dDeliveryStatus.transportAccepted);
      // Round-trip through the persisted representation (what the encrypted slot stores).
      final restored = G2dMessage.fromMap(marked.toMap());
      expect(restored, marked); // logical identity preserved
      expect(restored.deliveryStatus, G2dDeliveryStatus.transportAccepted);
      expect(restored.body, 'x');
    });

    test('markDelivery on an unknown id throws and does not create a row',
        () async {
      final repo = G2dMessageRepository(store: G2dInMemoryMessageStore());
      await expectLater(
        repo.markDelivery('ghost', G2dDeliveryStatus.failed),
        throwsA(isA<G2dMessageException>()),
      );
      expect(await repo.listFor('c1'), isEmpty);
    });

    test('delivery status is excluded from logical identity (dedup key)', () {
      final base = G2dMessage(
        id: 'm1',
        conversationId: 'c1',
        body: 'x',
        createdAtMillis: 1,
        localStatus: G2dMessageLocalStatus.storedLocally,
      );
      final advanced = base.withDeliveryStatus(G2dDeliveryStatus.transportAccepted);
      expect(advanced, base); // same logical message
      expect(advanced.hashCode, base.hashCode);
    });
  });

  // -------------------------------------------------------------------------
  // Production transport bridge (G2cBleMessageTransport)
  // -------------------------------------------------------------------------

  group('G2cBleMessageTransport bridge', () {
    late _FakeBleApi api;
    late G2cBleMessageTransport bridge;

    setUp(() {
      api = _FakeBleApi();
      bridge = G2cBleMessageTransport(api);
      bridge.start();
    });

    tearDown(() async {
      await bridge.dispose();
      await api.shutDown();
    });

    test('isReady follows the central service-ready state', () async {
      expect(bridge.isReady, isFalse);
      api.status.add(const G2cBleStatus(
        state: G2cLinkState.serviceReady,
        authenticated: false,
        testOnly: true,
      ));
      await _drain();
      expect(bridge.isReady, isTrue);
    });

    test('isReady follows the server role readiness', () async {
      api.status.add(const G2cBleStatus(
        state: G2cLinkState.disconnected,
        authenticated: false,
        testOnly: true,
        serverRunning: true,
        serverClientConnected: true,
        serverSubscriptionReady: true,
      ));
      await _drain();
      expect(bridge.isReady, isTrue);
    });

    test('send maps a queued outcome to accepted and uses the app frame type',
        () async {
      api.nextSendStatus = const G2cBleStatus(
        state: G2cLinkState.serviceReady,
        authenticated: false,
        testOnly: true,
        transportOutcome: G2cTransportOutcome.queued,
      );
      final result = await bridge.send(
        G2dMessageEnvelopeCodec.encodeAck(
            messageId: 'm1', conversationId: 'c1'),
      );
      expect(result, G2dSendResult.accepted);
      expect(api.lastSendType, g2dAppFrameType);
    });

    test('send maps busy / disconnected / unavailable errors', () async {
      for (final entry in <String, G2dSendResult>{
        'busy': G2dSendResult.busy,
        'disconnected': G2dSendResult.disconnected,
        'transport_unavailable': G2dSendResult.unavailable,
      }.entries) {
        api.nextSendStatus = G2cBleStatus(
          state: G2cLinkState.serviceReady,
          authenticated: false,
          testOnly: true,
          operationError: entry.key,
        );
        final r = await bridge.send(Uint8List.fromList(<int>[1, 2, 3]));
        expect(r, entry.value, reason: entry.key);
      }
    });

    test('linkUp emits only on readiness transitions', () async {
      final observed = <bool>[];
      final sub = bridge.linkUp.listen(observed.add);
      api.status.add(const G2cBleStatus(
        state: G2cLinkState.serviceReady, authenticated: false, testOnly: true));
      await _drain();
      api.status.add(const G2cBleStatus(
        state: G2cLinkState.serviceReady, authenticated: false, testOnly: true));
      await _drain(); // no transition → no new event
      api.status.add(const G2cBleStatus(
        state: G2cLinkState.disconnected, authenticated: false, testOnly: true));
      await _drain();
      expect(observed, <bool>[true, false]);
      await sub.cancel();
    });
  });
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

extension on String {
  String times(int n) => List<String>.filled(n, this).join();
}

/// Lets pending microtasks (async store round-trips) run.
Future<void> _drain() async {
  for (var i = 0; i < 12; i += 1) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Waits until the async [condition] is true, up to a bounded time.
Future<void> _settle(Future<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!await condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
