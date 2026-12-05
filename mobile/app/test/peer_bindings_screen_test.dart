import 'package:cryptography/cryptography.dart';
import 'package:duman_messenger/identity/binding_trust.dart';
import 'package:duman_messenger/identity/identity_channel.dart';
import 'package:duman_messenger/identity/key_binding.dart';
import 'package:duman_messenger/identity/peer_binding_repository.dart';
import 'package:duman_messenger/identity/peer_binding_store.dart';
import 'package:duman_messenger/screens/peer_bindings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'identity_fake_platform.dart';
import 'test_helpers.dart';

/// Focused widget tests for the peer bindings screen.
///
/// Every binding here is signed with a real Ed25519 key, so "the signature verifies" is
/// something the app actually did, not something the test assumed. What is being checked
/// is the screen's part: that an import lands untrusted, that each decision is a separate
/// tap, that a refusal is a sentence rather than a silent no-op, and that a failure to
/// read storage never reads as "no peers".
void main() {
  Future<G2dPeerBindingRepository> pumpScreen(
    WidgetTester tester, {
    G2dPeerBindingStore? store,
  }) async {
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store ?? G2dInMemoryPeerBindingStore());
    await tester.pumpWidget(
      MaterialApp(home: PeerBindingsScreen(repository: repository)),
    );
    await tester.pumpAndSettle();
    return repository;
  }

  Future<void> tapKey(WidgetTester tester, Key key) async {
    // A snackbar from the previous action can sit over the button being tapped, and a
    // hit test that lands on it would make the test lie about what it pressed. Let it
    // expire first; the duration is the SnackBar default.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    final Finder finder = find.byKey(key);
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> importText(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.byKey(const Key('peer-import-field')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('peer-import-field')), text);
    await tapKey(tester, const Key('peer-import-action'));
  }

  String textOf(WidgetTester tester, Key key) =>
      tester.widget<Text>(find.byKey(key)).data ?? '';

  testWidgets('an import is verified, listed, and never trusted', (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(3);

    expect(find.byKey(const Key('peer-empty')), findsOneWidget);
    await importText(tester, peer.binding.toBase64Url());

    expect(find.text('Binding imported: the signature verifies. It is not trusted.'),
        findsOneWidget);
    expect(textOf(tester, const Key('peer-state-0')), contains('Binding verified'));
    expect(textOf(tester, const Key('peer-state-0')), contains('not verified by you'));
    expect(find.byKey(const Key('peer-trust-0')), findsOneWidget);

    // The list holds it, and the list does not trust it.
    final G2dPeerEntry stored = (await repository.list()).single;
    expect(stored.isTrusted, isFalse);
    expect(stored.state, G2dIdentityVerificationState.bindingVerified);
  });

  testWidgets('the screen shows an abbreviation, never the full material',
      (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(5);
    await importText(tester, peer.binding.toBase64Url());

    final String fingerprint = (await repository.list()).single.identityFingerprint;
    expect(textOf(tester, const Key('peer-fingerprint-0')),
        formatPeerFingerprintForDisplay(fingerprint));
    expect(find.text(fingerprint), findsNothing, reason: 'no full fingerprint');
    expect(find.text(peer.binding.toBase64Url()), findsNothing,
        reason: 'no binding text on screen');
  });

  testWidgets('a duplicate import changes nothing', (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(7);

    await importText(tester, peer.binding.toBase64Url());
    await importText(tester, peer.binding.toBase64Url());

    expect(find.text('That binding is already stored. Nothing changed.'),
        findsOneWidget);
    expect(await repository.list(), hasLength(1));
    expect(find.byKey(const Key('peer-card-1')), findsNothing);
  });

  testWidgets('trust is a separate tap and is recorded', (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(11);
    await importText(tester, peer.binding.toBase64Url());

    expect((await repository.list()).single.isTrusted, isFalse);
    await tapKey(tester, const Key('peer-trust-0'));

    expect(textOf(tester, const Key('peer-state-0')), 'Accepted by you');
    expect(find.byKey(const Key('peer-trust-0')), findsNothing,
        reason: 'there is nothing left to accept');
    final G2dPeerEntry trusted = (await repository.list()).single;
    expect(trusted.isTrusted, isTrue);
    expect(trusted.binding.toBytes(), peer.binding.toBytes());
  });

  testWidgets('a changed key needs its own decision and keeps the pin',
      (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer first = await _makePeer(13);
    final _Peer rotated = await _makePeer(13, exchangeBase: 71, generation: 2,
        previous: first.binding);

    await importText(tester, first.binding.toBase64Url());
    await importText(tester, rotated.binding.toBase64Url());

    expect(
      find.text('This peer announced a new exchange key. The pinned key is unchanged '
          'until you decide.'),
      findsOneWidget,
    );
    expect(textOf(tester, const Key('peer-state-0')), contains('Identity changed'));
    expect(find.byKey(const Key('peer-change-note-0')), findsOneWidget);
    expect(find.byKey(const Key('peer-trust-0')), findsNothing,
        reason: 'a change is not a fresh verified binding');
    expect(find.byKey(const Key('peer-trust-changed-0')), findsOneWidget);

    // Nothing has moved yet.
    final G2dPeerEntry pending = (await repository.list()).single;
    expect(pending.binding.toBytes(), first.binding.toBytes());
    expect(pending.isTrusted, isFalse);

    await tapKey(tester, const Key('peer-trust-changed-0'));

    expect(textOf(tester, const Key('peer-state-0')), 'Accepted by you');
    final G2dPeerEntry accepted = (await repository.list()).single;
    expect(accepted.binding.toBytes(), rotated.binding.toBytes(),
        reason: 'only the explicit tap moves the pin');
    expect(accepted.record.previousIdentityFingerprint, accepted.identityFingerprint,
        reason: 'the displaced identity is kept in the record');
  });

  testWidgets('reject keeps the pinned fingerprint as evidence', (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(17);
    await importText(tester, peer.binding.toBase64Url());

    await tapKey(tester, const Key('peer-reject-0'));

    expect(textOf(tester, const Key('peer-state-0')), contains('Binding invalid'));
    expect(find.byKey(const Key('peer-card-0')), findsOneWidget,
        reason: 'rejection is not deletion');
    expect(find.byKey(const Key('peer-reject-0')), findsNothing);
    expect(find.byKey(const Key('peer-trust-0')), findsNothing);

    final G2dPeerEntry rejected = (await repository.list()).single;
    expect(rejected.binding.toBytes(), peer.binding.toBytes(),
        reason: 'the pin survives the rejection');
    expect(rejected.isTrusted, isFalse);
  });

  testWidgets('text that is not a binding is refused in a sentence', (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);

    await importText(tester, 'not-a-binding');
    expect(find.text('That text is not a binding. Nothing was stored.'),
        findsOneWidget);

    await importText(tester, '   ');
    expect(find.text('That text is not a binding. Nothing was stored.'),
        findsOneWidget);

    expect(await repository.list(), isEmpty);
    expect(find.byKey(const Key('peer-empty')), findsOneWidget);
  });

  testWidgets('unreadable storage is reported and never shown as empty',
      (tester) async {
    final _FailingPeerStore store = _FailingPeerStore();
    await pumpScreen(tester, store: store);

    expect(find.byKey(const Key('peer-load-error')), findsOneWidget);
    expect(find.byKey(const Key('peer-empty')), findsNothing,
        reason: 'a failure must not look like an empty list');
    expect(find.byKey(const Key('peer-import-field')), findsNothing,
        reason: 'nothing may be written over records that could not be read');

    store.failLoad = false;
    await tapKey(tester, const Key('peer-retry'));

    expect(find.byKey(const Key('peer-load-error')), findsNothing);
    expect(find.byKey(const Key('peer-import-field')), findsOneWidget);
    expect(find.byKey(const Key('peer-empty')), findsOneWidget);
  });

  testWidgets('the screen reads and writes the encrypted peer slot',
      (tester) async {
    final FakeIdentityPlatform platform = FakeIdentityPlatform();
    platform.install();
    addTearDown(platform.uninstall);

    final G2dPeerBindingRepository repository = G2dPeerBindingRepository(
      store: G2dKeystorePeerBindingStore(channel: G2dIdentityChannel()),
    );
    final _Peer peer = await _makePeer(19);

    await tester.pumpWidget(
      MaterialApp(home: PeerBindingsScreen(repository: repository)),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('peer-not-persistent')), findsNothing);

    await importText(tester, peer.binding.toBase64Url());
    expect(platform.peerSaveCount, 1);
    expect(platform.storedPeers, isNotNull);
    expect(platform.calls.map((call) => call.method).toSet(),
        <String>{'loadPeers', 'savePeers'});

    // A fresh store over the same platform, as the next launch would build.
    final G2dPeerBindingRepository relaunched = G2dPeerBindingRepository(
      store: G2dKeystorePeerBindingStore(channel: G2dIdentityChannel()),
    );
    await tester.pumpWidget(
      MaterialApp(home: PeerBindingsScreen(key: const ValueKey('relaunch'), repository: relaunched)),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('peer-card-0')), findsOneWidget);
    expect((await relaunched.list()).single.binding.toBytes(), peer.binding.toBytes());
  });

  testWidgets('the peers entry in settings reaches the screen', (tester) async {
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: G2dInMemoryPeerBindingStore());

    await showConversations(tester, peerBindingRepository: repository);
    await tester.tap(find.byKey(const Key('open-settings')));
    await tester.pumpAndSettle();
    await tapKey(tester, const Key('settings-open-peers'));

    expect(find.text('Peer bindings'), findsOneWidget);
    expect(find.byKey(const Key('peer-import-field')), findsOneWidget);
    expect(find.byKey(const Key('peer-explain')), findsOneWidget);
    expect(find.textContaining('no transport, no session'),
        findsOneWidget);
  });
}

class _FailingPeerStore implements G2dPeerBindingStore {
  bool failLoad = true;
  List<G2dPeerEntry> entries = <G2dPeerEntry>[];

  @override
  String get storeKind => 'failing';

  @override
  bool get isPersistent => true;

  @override
  Future<List<G2dPeerEntry>> load() async {
    if (failLoad) {
      throw const G2dPeerStorageException('the peer storage is unavailable');
    }
    return List<G2dPeerEntry>.unmodifiable(entries);
  }

  @override
  Future<void> save(List<G2dPeerEntry> peers) async {
    entries = <G2dPeerEntry>[...peers];
  }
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
  final SimplePublicKey identityPublic =
      await (await Ed25519().newKeyPairFromSeed(seed)).extractPublicKey();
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
  expect(binding.ed25519PublicKey, identityPublic.bytes, reason: 'fixture sanity');
  return _Peer(binding: binding);
}
