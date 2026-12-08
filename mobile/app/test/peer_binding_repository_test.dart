import 'package:cryptography/cryptography.dart';
import 'package:duman_messenger/identity/binding_trust.dart';
import 'package:duman_messenger/identity/identity_key_provider.dart';
import 'package:duman_messenger/identity/key_binding.dart';
import 'package:duman_messenger/identity/peer_binding_repository.dart';
import 'package:duman_messenger/identity/peer_binding_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Focused tests for importing peer bindings and for the trust transitions over them.
///
/// Real Ed25519 keys and real signatures: a stubbed verifier would prove nothing about
/// the one thing this layer exists to enforce — that a valid self-signature is stored as
/// *untrusted*, and that nothing else can promote it.
void main() {
  late G2dInMemoryPeerBindingStore store;
  late G2dPeerBindingRepository repository;
  int now = 1000;

  setUp(() {
    store = G2dInMemoryPeerBindingStore();
    now = 1000;
    repository = G2dPeerBindingRepository(store: store, nowMillis: () => now++);
  });

  test('a valid binding is imported as verified and never as trusted', () async {
    final _Peer peer = await _makePeer(3);

    final G2dPeerImportResult result = await repository.importBinding(peer.binding.toBase64Url());

    expect(result.status, G2dPeerImportStatus.imported);
    expect(result.entry!.state, G2dIdentityVerificationState.bindingVerified);
    expect(result.entry!.isTrusted, isFalse);
    expect((await store.load()).single.identityFingerprint,
        await G2dIdentityKeyProvider.fingerprintOfPublicKey(
            peer.binding.ed25519PublicKey));
  });

  test('text that is not a binding is refused before anything is written', () async {
    for (final String text in <String>['', '   ', 'not-a-binding', 'AAAA']) {
      final G2dPeerImportResult result = await repository.importBinding(text);
      expect(result.status, G2dPeerImportStatus.rejectedMalformed, reason: text);
    }
    expect(await store.load(), isEmpty);
  });

  test('a binding whose signature does not verify is refused', () async {
    final _Peer peer = await _makePeer(5);
    final List<int> wire = peer.binding.toBytes();
    wire[60] = wire[60] ^ 0x01; // inside the exchange key

    final G2dPeerImportResult result =
        await repository.importBinding(G2dKeyBinding.fromBytes(wire).toBase64Url());

    expect(result.status, G2dPeerImportStatus.rejectedSignature);
    expect(await store.load(), isEmpty);
  });

  test('the same peer with the same key is a duplicate with no second write', () async {
    final _Peer peer = await _makePeer(7);
    await repository.importBinding(peer.binding.toBase64Url());

    final G2dPeerImportResult again =
        await repository.importBinding(peer.binding.toBase64Url());

    expect(again.status, G2dPeerImportStatus.duplicate);
    expect(await store.load(), hasLength(1));
  });

  test('a continuing rotation is recorded as a change and the pin is kept', () async {
    final _Peer peer = await _makePeer(11);
    await repository.importBinding(peer.binding.toBase64Url());
    // Same identity, new exchange key, continuing the chain.
    final _Peer rotated = await _makePeer(11, exchangeBase: 77, generation: 2,
        previous: peer.binding);

    final G2dPeerImportResult result =
        await repository.importBinding(rotated.binding.toBase64Url());

    expect(result.status, G2dPeerImportStatus.identityChanged);
    final G2dPeerEntry stored = (await store.load()).single;
    expect(stored.state, G2dIdentityVerificationState.identityChanged);
    expect(stored.binding.toBytes(), peer.binding.toBytes(), reason: 'pin preserved');
    expect(stored.observedBinding!.toBytes(), rotated.binding.toBytes());
    expect(stored.isTrusted, isFalse);
  });

  test('a different key that does not continue the chain is refused, not stored',
      () async {
    final _Peer peer = await _makePeer(13);
    await repository.importBinding(peer.binding.toBase64Url());
    // Same identity root, a fresh generation-1 binding over another exchange key.
    final _Peer substituted = await _makePeer(13, exchangeBase: 99);

    final G2dPeerImportResult result =
        await repository.importBinding(substituted.binding.toBase64Url());

    expect(result.status, G2dPeerImportStatus.rejectedSubstitution);
    final G2dPeerEntry stored = (await store.load()).single;
    expect(stored.binding.toBytes(), peer.binding.toBytes());
    expect(stored.observedBinding, isNull);
  });

  test('trusting is explicit, recorded, and not repeatable', () async {
    final _Peer peer = await _makePeer(17);
    final G2dPeerImportResult imported =
        await repository.importBinding(peer.binding.toBase64Url());
    final String fingerprint = imported.entry!.identityFingerprint;

    final G2dPeerEntry trusted = await repository.trust(fingerprint);

    expect(trusted.state, G2dIdentityVerificationState.acceptedByUser);
    expect(trusted.isTrusted, isTrue);
    expect((await store.load()).single.isTrusted, isTrue);
    await expectLater(
      repository.trust(fingerprint),
      throwsA(isA<G2dBindingStateError>()),
    );
  });

  test('a changed identity is promoted only by an explicit decision, and kept as history',
      () async {
    final _Peer peer = await _makePeer(19);
    final G2dPeerImportResult imported =
        await repository.importBinding(peer.binding.toBase64Url());
    final String fingerprint = imported.entry!.identityFingerprint;

    // A pending change cannot be trusted by the normal transition.
    await repository.importBinding(
        (await _makePeer(19, exchangeBase: 55, generation: 2, previous: peer.binding))
            .binding
            .toBase64Url());
    await expectLater(
      repository.trust(fingerprint),
      throwsA(isA<G2dBindingStateError>()),
    );

    final G2dPeerEntry promoted = await repository.trustChangedIdentity(fingerprint);

    expect(promoted.state, G2dIdentityVerificationState.acceptedByUser);
    expect(promoted.observedBinding, isNull);
    expect(promoted.record.previousIdentityFingerprint, fingerprint);
    expect((await store.load()).single.toMap(), promoted.toMap());

    // Rejection is explicit too, and it keeps the pin as evidence.
    final G2dPeerEntry rejected = await repository.reject(fingerprint);
    expect(rejected.state, G2dIdentityVerificationState.bindingInvalid);
    expect(rejected.binding.toBytes(), promoted.binding.toBytes());
    expect(rejected.isTrusted, isFalse);
  });

  test('a persisted observed value that is not a binding fails safely', () async {
    final _Peer peer = await _makePeer(23);
    final G2dPeerEntry entry =
        (await repository.importBinding(peer.binding.toBase64Url())).entry!;

    // Straight from disk, as a damaged record would arrive.
    for (final Object? damaged in <Object?>[42, <String>['x'], '', 'not-a-binding']) {
      expect(
        () => G2dPeerEntry.fromMap(<String, Object?>{
          'identityFingerprint': entry.identityFingerprint,
          'binding': peer.binding.toBase64Url(),
          'record': entry.record.toMap(),
          'observedBinding': damaged,
        }),
        throwsA(anyOf(isA<FormatException>(), isA<G2dKeyBindingFormatException>())),
        reason: 'observed=$damaged',
      );
    }

    // The stored pin is exactly what it was: the refusals rewrote nothing.
    final G2dPeerEntry stored = (await store.load()).single;
    expect(stored.binding.toBytes(), peer.binding.toBytes());
    expect(stored.observedBinding, isNull);
    expect(stored.isTrusted, isFalse);
  });

  test('a rotation for a rejected peer is refused and writes nothing', () async {
    final _CountingStore store = _CountingStore();
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store);
    final _Peer first = await _makePeer(61);
    final _Peer rotated = await _makePeer(61, exchangeBase: 83, generation: 2,
        previous: first.binding);

    await repository.importBinding(first.binding.toBase64Url());
    final G2dPeerEntry rejected =
        await repository.reject((await store.load()).single.identityFingerprint);
    expect(rejected.state, G2dIdentityVerificationState.bindingInvalid);
    expect(rejected.record.decision, G2dIdentityBindingRecord.decisionUserRejected);
    final List<int> pin = rejected.binding.toBytes();
    final int savesAfterReject = store.saves;

    final G2dPeerImportResult attempt =
        await repository.importBinding(rotated.binding.toBase64Url());

    expect(attempt.status, G2dPeerImportStatus.peerPreviouslyRejected);
    expect(attempt.entry!.state, G2dIdentityVerificationState.bindingInvalid);
    expect(attempt.entry!.record.decision,
        G2dIdentityBindingRecord.decisionUserRejected);
    expect(attempt.entry!.binding.toBytes(), pin, reason: 'pin untouched');
    expect(store.saves, savesAfterReject, reason: 'zero writes for the refusal');

    final G2dPeerEntry stored = (await store.load()).single;
    expect(stored.state, G2dIdentityVerificationState.bindingInvalid);
    expect(stored.binding.toBytes(), pin);
    expect(stored.observedBinding, isNull,
        reason: 'the rotation is not recorded as a pending decision either');
  });

  test('repeated rejection is idempotent and writes nothing', () async {
    final _CountingStore store = _CountingStore();
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store, nowMillis: () => 5000);
    final _Peer peer = await _makePeer(67);
    await repository.importBinding(peer.binding.toBase64Url());

    final int beforeReject = store.saves;
    final G2dPeerEntry first =
        await repository.reject((await store.load()).single.identityFingerprint);
    expect(store.saves, beforeReject + 1);

    final int afterFirstReject = store.saves;
    final G2dPeerEntry second = await repository.reject(first.identityFingerprint);

    expect(store.saves, afterFirstReject, reason: 'no second write');
    expect(second.state, G2dIdentityVerificationState.bindingInvalid);
    expect(second.record.stateChangedAtMillis, first.record.stateChangedAtMillis);
    expect(second.record.reason, first.record.reason);
    expect(second.record.decision, first.record.decision,
        reason: 'the recorded decision is the one that was written');
    expect(second.record.decision, G2dIdentityBindingRecord.decisionUserRejected);
    expect(second.binding.toBytes(), first.binding.toBytes());
  });

  test('a rejected peer cannot be trusted', () async {
    final _CountingStore store = _CountingStore();
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store);
    final _Peer peer = await _makePeer(71);
    await repository.importBinding(peer.binding.toBase64Url());
    final G2dPeerEntry rejected =
        await repository.reject((await store.load()).single.identityFingerprint);
    final int saves = store.saves;

    expect(rejected.isRejected, isTrue);
    await expectLater(
      repository.trust(rejected.identityFingerprint),
      throwsA(isA<G2dBindingStateError>()),
    );
    expect(store.saves, saves, reason: 'a refused transition writes nothing');
    expect((await store.load()).single.isTrusted, isFalse);
    expect((await store.load()).single.state,
        G2dIdentityVerificationState.bindingInvalid);
  });

  test('reject writes the state and the explicit decision in one save', () async {
    final _CountingStore store = _CountingStore();
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store, nowMillis: () => 7000);
    final _Peer peer = await _makePeer(83);
    final G2dPeerImportResult imported =
        await repository.importBinding(peer.binding.toBase64Url());
    expect(imported.entry!.isRejected, isFalse,
        reason: 'a verified peer has not been refused');
    expect(imported.entry!.record.decision, isNull);

    final int saves = store.saves;
    final G2dPeerEntry rejected =
        await repository.reject(imported.entry!.identityFingerprint);

    expect(store.saves, saves + 1, reason: 'one write carries both fields');
    expect(rejected.state, G2dIdentityVerificationState.bindingInvalid);
    expect(rejected.record.decision, G2dIdentityBindingRecord.decisionUserRejected);
    expect(rejected.record.stateChangedAtMillis, 7000);
    expect(rejected.record.reason, 'rejected_by_user');
    expect(rejected.isRejected, isTrue);
    expect(rejected.isTrusted, isFalse);
    expect(rejected.binding.toBytes(), peer.binding.toBytes(), reason: 'pin kept');

    final G2dPeerEntry stored = (await store.load()).single;
    expect(stored.record.decision, G2dIdentityBindingRecord.decisionUserRejected);
    expect(stored.toMap(), rejected.toMap(),
        reason: 'what was written is what is read back');
  });

  test('a legacy rejection without a decision stays terminal and is not migrated',
      () async {
    // The exact shape the previous build stored: no decision key, the refusal carried by
    // the state and the free-text reason alone. Read through the production codec.
    final _Peer peer = await _makePeer(89);
    final String fingerprint = await G2dIdentityKeyProvider.fingerprintOfPublicKey(
      peer.binding.ed25519PublicKey,
    );
    final G2dPeerEntry legacy = G2dPeerEntry.fromMap(<String, Object?>{
      'identityFingerprint': fingerprint,
      'binding': peer.binding.toBase64Url(),
      'record': <String, Object?>{
        'version': 1,
        'identityFingerprint': fingerprint,
        'exchangeFingerprint': await peer.binding.exchangeKeyFingerprint(),
        'state': 'bindingInvalid',
        'stateChangedAtMillis': 900,
        'reason': 'rejected_by_user',
      },
    });
    final _CountingStore store = _CountingStore(initial: <G2dPeerEntry>[legacy]);
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store);

    expect(legacy.record.decision, isNull, reason: 'no decision was ever written');
    expect(legacy.record.isUserRejected, isFalse);
    expect(legacy.isRejected, isTrue, reason: 'the conservative reading of the state');
    expect(legacy.isTrusted, isFalse);

    // Ordinary re-import — the same binding, then a genuine rotation — writes nothing.
    expect(
      (await repository.importBinding(peer.binding.toBase64Url())).status,
      G2dPeerImportStatus.peerPreviouslyRejected,
    );
    final _Peer rotated = await _makePeer(89,
        exchangeBase: 101, generation: 2, previous: peer.binding);
    expect(
      (await repository.importBinding(rotated.binding.toBase64Url())).status,
      G2dPeerImportStatus.peerPreviouslyRejected,
    );
    expect(store.saves, 0, reason: 'a refusal is not a storage write');

    await expectLater(
      repository.trust(fingerprint),
      throwsA(isA<G2dBindingStateError>()),
    );
    expect(store.saves, 0, reason: 'trusting a refusal writes nothing');

    // A second rejection backfills nothing and re-dates nothing: the record is left as
    // the build that wrote it left it, and it keeps refusing.
    final G2dPeerEntry again = await repository.reject(fingerprint);
    expect(store.saves, 0, reason: 'a legacy refusal is not migrated by a decision');
    expect(again.record.decision, isNull);
    expect(again.record.stateChangedAtMillis, 900);
    expect(again.binding.toBytes(), peer.binding.toBytes());
  });

  test('a failed write on first contact is a status, not an exception', () async {
    final _CountingStore store = _CountingStore(failSave: true);
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store);
    final _Peer peer = await _makePeer(73);

    final G2dPeerImportResult result =
        await repository.importBinding(peer.binding.toBase64Url());

    expect(result.status, G2dPeerImportStatus.rejectedStorage);
    expect(result.entry, isNull);
    expect(await store.load(), isEmpty);
  });

  test('a failed write during a change is a status and the pin stays', () async {
    final _CountingStore store = _CountingStore();
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store);
    final _Peer first = await _makePeer(79);
    final _Peer rotated = await _makePeer(79, exchangeBase: 89, generation: 2,
        previous: first.binding);
    await repository.importBinding(first.binding.toBase64Url());

    store.failSave = true;
    final G2dPeerImportResult result =
        await repository.importBinding(rotated.binding.toBase64Url());

    expect(result.status, G2dPeerImportStatus.rejectedStorage);
    final G2dPeerEntry stored = (await store.load()).single;
    expect(stored.binding.toBytes(), first.binding.toBytes(), reason: 'pin unchanged');
    expect(stored.state, G2dIdentityVerificationState.bindingVerified);
    expect(stored.observedBinding, isNull);
  });
}

class _Peer {
  const _Peer({required this.binding});

  final G2dKeyBinding binding;
}

Future<_Peer> _makePeer(
  int identityBase, {
  int? exchangeBase,
  int generation = 1,
  G2dKeyBinding? previous,
}) async {
  final List<int> seed = List<int>.generate(32, (int i) => (identityBase + i) & 0xFF);
  // The public key the fixture expects the signer to end up with.
  final SimpleKeyPair pair = await Ed25519().newKeyPairFromSeed(seed);
  final SimplePublicKey publicKey = await pair.extractPublicKey();
  final List<int> exchangeSeed =
      List<int>.generate(32, (int i) => ((exchangeBase ?? identityBase * 3) + i) & 0xFF);
  final SimplePublicKey exchange =
      await (await X25519().newKeyPairFromSeed(exchangeSeed)).extractPublicKey();

  final G2dKeyBinding binding = await G2dKeyBinding.sign(
      ed25519Seed: seed,
      x25519PublicKey: exchange.bytes,
      generation: generation,
      previousBindingDigest: previous == null ? null : await previous.digest(),
  );
  expect(binding.ed25519PublicKey, publicKey.bytes, reason: 'fixture sanity');
  return _Peer(binding: binding);
}

/// A store that counts commits and can refuse them.
///
/// The in-memory production double cannot answer "did this call write?", and that is the
/// question several tests above are actually about.
class _CountingStore implements G2dPeerBindingStore {
  _CountingStore({List<G2dPeerEntry>? initial, this.failSave = false})
      : _entries = <G2dPeerEntry>[...?initial];

  List<G2dPeerEntry> _entries;

  bool failSave;

  int saves = 0;

  @override
  String get storeKind => 'counting';

  @override
  bool get isPersistent => true;

  @override
  Future<List<G2dPeerEntry>> load() async =>
      List<G2dPeerEntry>.unmodifiable(_entries);

  @override
  Future<void> save(List<G2dPeerEntry> peers) async {
    saves += 1;
    if (failSave) {
      throw const G2dPeerStorageException('the peer records could not be written');
    }
    _entries = <G2dPeerEntry>[...peers];
  }
}
