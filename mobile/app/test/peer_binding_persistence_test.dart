import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:duman_messenger/identity/binding_trust.dart';
import 'package:duman_messenger/identity/identity_channel.dart';
import 'package:duman_messenger/identity/identity_key_provider.dart';
import 'package:duman_messenger/identity/key_binding.dart';
import 'package:duman_messenger/identity/peer_binding_repository.dart';
import 'package:duman_messenger/identity/peer_binding_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'identity_fake_platform.dart';

/// Focused tests for persisting peer records in their own encrypted slot.
///
/// The platform double stores the document in the clear, so nothing here proves
/// encryption — that is the Android instrumentation tests' job. What this file proves is
/// the part the fake *can* witness: what the store writes, what it refuses to read, what
/// it refuses to write, and that a reloaded peer carries the state it was given rather
/// than a state the store invented. Real Ed25519 keys sign every binding, so "it
/// verifies" here means it actually verified.
void main() {
  late FakeIdentityPlatform platform;
  late G2dKeystorePeerBindingStore store;
  late G2dPeerBindingRepository repository;
  int now = 1000;

  setUp(() {
    platform = FakeIdentityPlatform();
    platform.install();
    now = 1000;
    store = G2dKeystorePeerBindingStore(channel: G2dIdentityChannel());
    repository = G2dPeerBindingRepository(store: store, nowMillis: () => now++);
  });

  tearDown(() {
    platform.uninstall();
  });

  /// A second store over the same platform, as a fresh launch would build.
  G2dKeystorePeerBindingStore relaunchedStore() =>
      G2dKeystorePeerBindingStore(channel: G2dIdentityChannel());

  G2dPeerBindingRepository relaunchedRepository() =>
      G2dPeerBindingRepository(store: relaunchedStore(), nowMillis: () => now++);

  String document(List<Object?> peers, {Object? version = 1}) =>
      jsonEncode(<String, Object?>{'version': version, 'peers': peers});

  test('an empty peer slot reads as absent, not as damage', () async {
    expect(await store.load(), isEmpty);
    expect(store.storeKind, 'keystore');
    expect(store.isPersistent, isTrue);
    expect(platform.peerSaveCount, 0, reason: 'reading never writes');
    expect(platform.calls.map((MethodCall call) => call.method), <String>['loadPeers']);
  });

  test('a stored peer round-trips with its state and its pin', () async {
    final _Peer peer = await _makePeer(3);
    final G2dPeerImportResult result =
        await repository.importBinding(peer.binding.toBase64Url());
    expect(result.status, G2dPeerImportStatus.imported);
    expect(platform.peerSaveCount, 1);
    expect(jsonDecode(platform.savedPeerPayloads.single)['version'], 1);

    final G2dPeerEntry reloaded = (await relaunchedStore().load()).single;
    expect(reloaded.identityFingerprint, result.entry!.identityFingerprint);
    expect(reloaded.state, G2dIdentityVerificationState.bindingVerified);
    expect(reloaded.isTrusted, isFalse, reason: 'a signature is still not trust');
    expect(reloaded.binding.toBytes(), peer.binding.toBytes());
    expect(reloaded.observedBinding, isNull);
  });

  test('several peers persist and reload in the order they were added', () async {
    final List<_Peer> peers = <_Peer>[
      await _makePeer(31),
      await _makePeer(37),
      await _makePeer(41),
    ];
    for (final _Peer peer in peers) {
      final G2dPeerImportResult result =
          await repository.importBinding(peer.binding.toBase64Url());
      expect(result.status, G2dPeerImportStatus.imported);
    }

    final List<G2dPeerEntry> reloaded = await relaunchedStore().load();
    expect(reloaded, hasLength(3));
    for (int i = 0; i < peers.length; i++) {
      expect(reloaded[i].binding.toBytes(), peers[i].binding.toBytes());
      expect(reloaded[i].isTrusted, isFalse);
    }
    expect(
      reloaded.map((G2dPeerEntry entry) => entry.identityFingerprint).toSet(),
      hasLength(3),
    );
  });

  test('a change keeps the pin and its history across a reload', () async {
    final _Peer first = await _makePeer(11);
    final _Peer rotated = await _makePeer(11, exchangeBase: 77, generation: 2,
        previous: first.binding);

    expect(
      (await repository.importBinding(first.binding.toBase64Url())).status,
      G2dPeerImportStatus.imported,
    );
    final G2dPeerImportResult changed =
        await repository.importBinding(rotated.binding.toBase64Url());
    expect(changed.status, G2dPeerImportStatus.identityChanged);

    final G2dPeerEntry pending = (await relaunchedStore().load()).single;
    expect(pending.state, G2dIdentityVerificationState.identityChanged);
    expect(pending.binding.toBytes(), first.binding.toBytes(), reason: 'pin preserved');
    expect(pending.observedBinding!.toBytes(), rotated.binding.toBytes());
    expect(pending.isTrusted, isFalse, reason: 'a pending change trusts nothing');

    // Only an explicit decision moves the pin, and it must survive a reload too.
    final G2dPeerEntry accepted = await relaunchedRepository()
        .trustChangedIdentity(pending.identityFingerprint);
    expect(accepted.binding.toBytes(), rotated.binding.toBytes());
    expect(accepted.record.previousIdentityFingerprint, pending.identityFingerprint);

    final G2dPeerEntry settled = (await relaunchedStore().load()).single;
    expect(settled.state, G2dIdentityVerificationState.acceptedByUser);
    expect(settled.isTrusted, isTrue);
    expect(settled.binding.toBytes(), rotated.binding.toBytes());
    expect(settled.record.previousIdentityFingerprint, pending.identityFingerprint,
        reason: 'the displaced identity is not rewritten out of the record');
    expect(settled.observedBinding, isNull);
  });

  test('trust is recorded once and read back, never inferred on reload', () async {
    final _Peer peer = await _makePeer(5);
    final G2dPeerEntry imported =
        (await repository.importBinding(peer.binding.toBase64Url())).entry!;

    final G2dPeerEntry beforeTrust = (await relaunchedStore().load()).single;
    expect(beforeTrust.isTrusted, isFalse);

    final int acceptedAt = now;
    await relaunchedRepository().trust(imported.identityFingerprint);

    final G2dPeerEntry trusted = (await relaunchedStore().load()).single;
    expect(trusted.state, G2dIdentityVerificationState.acceptedByUser);
    expect(trusted.record.acceptedAtMillis, acceptedAt);
    expect(trusted.isTrusted, isTrue);
    expect(trusted.binding.toBytes(), peer.binding.toBytes());
  });

  test('a rejection survives a reload and keeps the pin as evidence', () async {
    final _Peer peer = await _makePeer(13);
    final G2dPeerEntry imported =
        (await repository.importBinding(peer.binding.toBase64Url())).entry!;
    await repository.reject(imported.identityFingerprint);

    final G2dPeerEntry rejected = (await relaunchedStore().load()).single;
    expect(rejected.state, G2dIdentityVerificationState.bindingInvalid);
    expect(rejected.record.reason, 'rejected_by_user');
    expect(rejected.record.decision,
        G2dIdentityBindingRecord.decisionUserRejected);
    expect(rejected.isRejected, isTrue);
    expect(rejected.binding.toBytes(), peer.binding.toBytes(), reason: 'evidence kept');
    expect(rejected.isTrusted, isFalse);

    // The decision is in the document itself, not only in the object that wrote it.
    final Map<String, Object?> written =
        jsonDecode(platform.storedPeers!) as Map<String, Object?>;
    final Map<String, Object?> storedRecord =
        ((written['peers']! as List<Object?>).single as Map<String, Object?>)['record']!
            as Map<String, Object?>;
    expect(storedRecord['decision'], 'user_rejected');
    expect(storedRecord['state'], 'bindingInvalid');

    // Rejection is terminal: the peer's own next rotation is refused, not reviewed.
    final _Peer rotated = await _makePeer(13, exchangeBase: 71, generation: 2,
        previous: peer.binding);
    expect(
      (await repository.importBinding(rotated.binding.toBase64Url())).status,
      G2dPeerImportStatus.peerPreviouslyRejected,
    );

    final G2dPeerEntry stillRejected = (await relaunchedStore().load()).single;
    expect(stillRejected.state, G2dIdentityVerificationState.bindingInvalid);
    expect(stillRejected.binding.toBytes(), peer.binding.toBytes());
    expect(stillRejected.observedBinding, isNull);
    expect(stillRejected.isTrusted, isFalse);
  });

  test('rejecting a pending change keeps the old pin and still loads', () async {
    // Only a rejection made while a change is waiting produces this shape: the record
    // names the refused exchange key while the pin stays on the old one. The store's
    // consistency check has to read that back rather than call it a damaged record.
    final _Peer first = await _makePeer(61);
    final _Peer rotated = await _makePeer(61, exchangeBase: 67, generation: 2,
        previous: first.binding);
    final G2dPeerEntry imported =
        (await repository.importBinding(first.binding.toBase64Url())).entry!;
    expect(
      (await repository.importBinding(rotated.binding.toBase64Url())).status,
      G2dPeerImportStatus.identityChanged,
    );
    await repository.reject(imported.identityFingerprint);

    final G2dPeerEntry rejected = (await relaunchedStore().load()).single;
    expect(rejected.state, G2dIdentityVerificationState.bindingInvalid);
    expect(rejected.record.decision,
        G2dIdentityBindingRecord.decisionUserRejected);
    expect(rejected.binding.toBytes(), first.binding.toBytes(), reason: 'pin kept');
    expect(rejected.record.exchangeFingerprint,
        await rotated.binding.exchangeKeyFingerprint(),
        reason: 'the record still names the refused key');
    expect(rejected.observedBinding, isNull);
    expect(rejected.isTrusted, isFalse);
  });

  test('a legacy rejected document loads, keeps its pin, and stays refused', () async {
    // What the previous build wrote for a refusal made while a change was waiting: the
    // pin is the old key, the record names the refused key, and there is no decision key
    // anywhere. The store's consistency exemption has to read this back.
    final _Peer peer = await _makePeer(67);
    final _Peer rotated = await _makePeer(67,
        exchangeBase: 103, generation: 2, previous: peer.binding);
    final String fingerprint = await G2dIdentityKeyProvider.fingerprintOfPublicKey(
      peer.binding.ed25519PublicKey,
    );
    platform.peersLoadOverride = document(<Object?>[
      <String, Object?>{
        'identityFingerprint': fingerprint,
        'binding': peer.binding.toBase64Url(),
        'record': <String, Object?>{
          'version': 1,
          'identityFingerprint': fingerprint,
          'exchangeFingerprint': await rotated.binding.exchangeKeyFingerprint(),
          'state': 'bindingInvalid',
          'stateChangedAtMillis': 900,
          'reason': 'rejected_by_user',
        },
      },
    ]);

    final int writes = platform.peerSaveCount;
    final G2dPeerEntry legacy = (await relaunchedStore().load()).single;
    expect(legacy.state, G2dIdentityVerificationState.bindingInvalid);
    expect(legacy.record.decision, isNull);
    expect(legacy.isRejected, isTrue, reason: 'the state alone is enough to refuse');
    expect(legacy.binding.toBytes(), peer.binding.toBytes(), reason: 'pin kept');
    expect(legacy.observedBinding, isNull);
    expect(legacy.isTrusted, isFalse);

    // The same binding and the genuine rotation it refused are both refused again.
    expect(
      (await relaunchedRepository().importBinding(peer.binding.toBase64Url())).status,
      G2dPeerImportStatus.peerPreviouslyRejected,
    );
    expect(
      (await relaunchedRepository().importBinding(rotated.binding.toBase64Url())).status,
      G2dPeerImportStatus.peerPreviouslyRejected,
    );
    await expectLater(
      relaunchedRepository().trust(fingerprint),
      throwsA(isA<G2dBindingStateError>()),
    );
    expect(platform.peerSaveCount, writes, reason: 'nothing rewrites a legacy refusal');

    final G2dPeerEntry after = (await relaunchedStore().load()).single;
    expect(after.record.decision, isNull, reason: 'loading does not migrate a record');
    expect(after.toMap(), legacy.toMap());
  });

  test('a damaged document fails closed and is never replaced', () async {
    final _Peer peer = await _makePeer(17);
    await repository.importBinding(peer.binding.toBase64Url());
    final String original = platform.storedPeers!;
    final int writes = platform.peerSaveCount;

    for (final String damaged in <String>[
      'not json',
      '[]',
      '{"version":2,"peers":[]}',
      '{"version":1}',
      '{"version":1,"peers":[1]}',
      '{"version":1,"peers":[{}]}',
    ]) {
      platform.peersLoadOverride = damaged;
      await expectLater(
        relaunchedStore().load(),
        throwsA(isA<G2dPeerStorageException>()),
        reason: damaged,
      );
    }

    platform.peersLoadOverride = null;
    expect(platform.peerSaveCount, writes, reason: 'nothing is rewritten on a failed read');
    expect(platform.storedPeers, original);
    expect((await relaunchedStore().load()).single.binding.toBytes(),
        peer.binding.toBytes());
  });

  test('wrong types inside a stored peer are refused, not coerced', () async {
    final _Peer peer = await _makePeer(19);
    final G2dPeerEntry entry =
        (await repository.importBinding(peer.binding.toBase64Url())).entry!;
    final Map<String, Object?> valid = entry.toMap();

    final List<Map<String, Object?>> damaged = <Map<String, Object?>>[
      <String, Object?>{...valid, 'binding': 42},
      <String, Object?>{...valid, 'binding': <String>['x']},
      <String, Object?>{...valid, 'identityFingerprint': <String>['x']},
      <String, Object?>{...valid, 'record': 'not a record'},
      <String, Object?>{...valid, 'observedBinding': 7},
      <String, Object?>{...valid, 'observedBinding': ''},
      <String, Object?>{...valid, 'observedBinding': 'not-a-binding'},
    ];

    for (final Map<String, Object?> map in damaged) {
      platform.peersLoadOverride = document(<Object?>[map]);
      await expectLater(
        relaunchedStore().load(),
        throwsA(isA<G2dPeerStorageException>()),
        reason: 'map=${jsonEncode(map.keys.toList())}',
      );
    }

    platform.peersLoadOverride = null;
    final G2dPeerEntry stillStored = (await relaunchedStore().load()).single;
    expect(stillStored.binding.toBytes(), peer.binding.toBytes());
    expect(stillStored.isTrusted, isFalse);
  });

  test('a decision this build does not define fails the document closed', () async {
    final _Peer peer = await _makePeer(71);
    final G2dPeerEntry entry =
        (await repository.importBinding(peer.binding.toBase64Url())).entry!;
    final Map<String, Object?> map = entry.toMap();
    final Map<String, Object?> record =
        map['record']! as Map<String, Object?>;

    for (final Object? bad in <Object?>[
      'trusted_forever',
      'USER_REJECTED',
      7,
      <String>['user_rejected'],
    ]) {
      platform.peersLoadOverride = document(<Object?>[
        <String, Object?>{
          ...map,
          'record': <String, Object?>{...record, 'decision': bad},
        },
      ]);
      await expectLater(
        relaunchedStore().load(),
        throwsA(isA<G2dPeerStorageException>()),
        reason: 'decision=$bad',
      );
    }

    // A decision on a state that is not a refusal is the same kind of damage, even
    // though every other field of this record is internally consistent.
    platform.peersLoadOverride = document(<Object?>[
      <String, Object?>{
        ...map,
        'record': <String, Object?>{
          ...record,
          'state': 'bindingVerified',
          'decision': 'user_rejected',
        },
      },
    ]);
    await expectLater(
      relaunchedStore().load(),
      throwsA(isA<G2dPeerStorageException>()),
    );

    // None of those reads rewrote the document that was already stored.
    platform.peersLoadOverride = null;
    expect((await relaunchedStore().load()).single.toMap(), map);
  });

  test('a stored record cannot claim trust for a key it does not pin', () async {
    final _Peer peer = await _makePeer(23);
    final G2dPeerEntry entry =
        (await repository.importBinding(peer.binding.toBase64Url())).entry!;

    // The same identity root with a different exchange key: the binding verifies, so
    // only the record's own account of which key it describes can catch this. Generation
    // 1 on purpose — a later generation would have to name a predecessor, and this
    // fixture is about a key that is *not* the pinned one, not about a chain.
    final _Peer sibling = await _makePeer(23, exchangeBase: 91);
    expect(entry.identityFingerprint,
        await G2dIdentityKeyProvider.fingerprintOfPublicKey(
            sibling.binding.ed25519PublicKey),
        reason: 'fixture sanity: same identity key');

    final Map<String, Object?> record = Map<String, Object?>.of(entry.record.toMap())
      ..['state'] = 'acceptedByUser'
      ..['acceptedAtMillis'] = 1234
      ..['reason'] = 'user_accepted';
    final Map<String, Object?> forged = <String, Object?>{
      ...entry.toMap(),
      'binding': sibling.binding.toBase64Url(),
      'record': record,
    };

    platform.peersLoadOverride = document(<Object?>[forged]);
    await expectLater(
      relaunchedStore().load(),
      throwsA(isA<G2dPeerStorageException>()),
    );
  });

  test('one identity cannot appear twice, on read or on write', () async {
    final _Peer peer = await _makePeer(29);
    final G2dPeerEntry entry =
        (await repository.importBinding(peer.binding.toBase64Url())).entry!;

    platform.peersLoadOverride = document(<Object?>[entry.toMap(), entry.toMap()]);
    await expectLater(
      relaunchedStore().load(),
      throwsA(isA<G2dPeerStorageException>()),
    );

    platform.peersLoadOverride = null;
    final int writes = platform.peerSaveCount;
    await expectLater(
      relaunchedStore().save(<G2dPeerEntry>[entry, entry]),
      throwsA(isA<G2dPeerStorageException>()),
    );
    expect(platform.peerSaveCount, writes, reason: 'a refused list is not written');
  });

  test('an observed binding outside a pending change is refused', () async {
    final _Peer peer = await _makePeer(31);
    final _Peer rotated = await _makePeer(31, exchangeBase: 53, generation: 2,
        previous: peer.binding);
    await repository.importBinding(peer.binding.toBase64Url());
    final G2dPeerEntry pending =
        (await repository.importBinding(rotated.binding.toBase64Url())).entry!;
    expect(pending.state, G2dIdentityVerificationState.identityChanged);

    // The document describes the observed key correctly, but calls the state
    // "verified, decided". An observed binding only has a meaning while a person is
    // being asked about it, so this record is one the store will not interpret.
    final Map<String, Object?> record =
        Map<String, Object?>.of(pending.record.toMap())
          ..['state'] = 'bindingVerified';
    final Map<String, Object?> inconsistent = <String, Object?>{
      ...pending.toMap(),
      'record': record,
    };
    platform.peersLoadOverride = document(<Object?>[inconsistent]);
    await expectLater(
      relaunchedStore().load(),
      throwsA(isA<G2dPeerStorageException>()),
    );
  });

  test('an unavailable peer slot is not permission to start over', () async {
    final _Peer peer = await _makePeer(43);

    for (final String code in <String>[
      'key_missing',
      'auth_failed',
      'ciphertext_malformed',
      'io_unavailable',
      'internal_error',
    ]) {
      platform.persistentLoadFailure =
          PlatformException(code: code, message: 'simulated $code');
      await expectLater(
        relaunchedStore().load(),
        throwsA(isA<G2dPeerStorageException>()),
        reason: code,
      );
      final G2dPeerImportResult result =
          await relaunchedRepository().importBinding(peer.binding.toBase64Url());
      expect(result.status, G2dPeerImportStatus.rejectedStorage, reason: code);
      expect(result.entry, isNull);
    }

    expect(platform.peerSaveCount, 0, reason: 'a failed read wrote nothing');
  });

  test('writing peers leaves the five existing slots untouched', () async {
    platform.storedPayload = 'identity-document';
    platform.storedKeyMaterial = 'key-material-document';
    platform.storedConversations = 'conversation-document';
    platform.storedMessages = 'message-document';
    platform.storedBindings = 'binding-document';

    final _Peer peer = await _makePeer(47);
    expect(
      (await repository.importBinding(peer.binding.toBase64Url())).status,
      G2dPeerImportStatus.imported,
    );

    expect(platform.storedPayload, 'identity-document');
    expect(platform.storedKeyMaterial, 'key-material-document');
    expect(platform.storedConversations, 'conversation-document');
    expect(platform.storedMessages, 'message-document');
    expect(platform.storedBindings, 'binding-document');
    expect(
      platform.calls.map((MethodCall call) => call.method).toSet(),
      <String>{'loadPeers', 'savePeers'},
      reason: 'peers use their own methods and no other slot is touched',
    );
  });

  test('a rejected peer stays rejected when a rotation is imported', () async {
    final _Peer peer = await _makePeer(53);
    final _Peer rotated = await _makePeer(53, exchangeBase: 97, generation: 2,
        previous: peer.binding);
    expect(
      (await repository.importBinding(peer.binding.toBase64Url())).status,
      G2dPeerImportStatus.imported,
    );
    final String fingerprint = (await relaunchedStore().load()).single.identityFingerprint;
    expect((await repository.reject(fingerprint)).state,
        G2dIdentityVerificationState.bindingInvalid);

    final int writes = platform.peerSaveCount;
    final String storedDocument = platform.storedPeers!;

    final G2dPeerImportResult attempt =
        await relaunchedRepository().importBinding(rotated.binding.toBase64Url());

    expect(attempt.status, G2dPeerImportStatus.peerPreviouslyRejected);
    expect(platform.peerSaveCount, writes, reason: 'zero writes for the refusal');
    expect(platform.storedPeers, storedDocument,
        reason: 'the stored document is byte-identical');

    // The same binding again is not a duplicate either: the peer stays rejected.
    expect(
      (await relaunchedRepository().importBinding(peer.binding.toBase64Url())).status,
      G2dPeerImportStatus.peerPreviouslyRejected,
    );

    final G2dPeerEntry afterReload = (await relaunchedStore().load()).single;
    expect(afterReload.state, G2dIdentityVerificationState.bindingInvalid);
    expect(afterReload.binding.toBytes(), peer.binding.toBytes(),
        reason: 'the pin survives the refusal and the reload');
    expect(afterReload.isTrusted, isFalse);
  });

  test('a rejected peer is still rejected after a fresh store is built', () async {
    final _Peer peer = await _makePeer(59);
    await repository.importBinding(peer.binding.toBase64Url());
    final String fingerprint = (await relaunchedStore().load()).single.identityFingerprint;
    await repository.reject(fingerprint);

    // Nothing about the rejection depends on the instance that made it.
    final G2dPeerEntry reloaded = (await relaunchedStore().load()).single;
    expect(reloaded.state, G2dIdentityVerificationState.bindingInvalid);
    expect(reloaded.binding.toBytes(), peer.binding.toBytes());
    expect(reloaded.isTrusted, isFalse);
    await expectLater(
      relaunchedRepository().trust(fingerprint),
      throwsA(isA<G2dBindingStateError>()),
    );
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
