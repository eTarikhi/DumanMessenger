import 'package:cryptography/cryptography.dart';
import 'package:duman_messenger/identity/binding_trust.dart';
import 'package:duman_messenger/identity/identity_key_provider.dart';
import 'package:duman_messenger/identity/key_binding.dart';
import 'package:duman_messenger/identity/peer_binding_repository.dart';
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
