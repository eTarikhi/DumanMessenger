import 'package:duman_messenger/identity/binding_trust.dart';
import 'package:duman_messenger/identity/identity_channel.dart';
import 'package:duman_messenger/identity/identity_key_provider.dart';
import 'package:duman_messenger/identity/key_binding.dart';
import 'package:duman_messenger/identity/peer_binding_repository.dart';
import 'package:duman_messenger/identity/peer_binding_store.dart';
import 'package:duman_messenger/screens/peer_bindings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'identity_fake_platform.dart';
import 'peer_binding_fixtures.dart';

/// Tests for the shared peer binding fixtures.
///
/// The fixtures are only useful if they are real, so every test here goes through the
/// production decoder, the production verifier and the production repository. Nothing is
/// mocked, nothing is coerced, and no validation is relaxed: if a fixture imported here,
/// it imports in the app.
void main() {
  test('the fixture is a binding the production decoder accepts', () async {
    final G2dPeerFixture fixture = await buildPeerFixture(1);

    final G2dKeyBinding parsed = G2dKeyBinding.fromBase64Url(fixture.base64Url);

    expect(parsed.toBytes(), fixture.binding.toBytes(), reason: 'byte for byte');
    expect(parsed.generation, 1);
    expect(parsed.ed25519PublicKey, hasLength(32));
    expect(parsed.x25519PublicKey, hasLength(32));
    expect(G2dKeyBinding.fromBytes(fixture.binding.toBytes()).toBase64Url(),
        fixture.base64Url);
  });

  test('the signature verifies and the fingerprint is the binding key', () async {
    final G2dPeerFixture fixture = await buildPeerFixture(2);
    final G2dKeyBinding parsed = G2dKeyBinding.fromBase64Url(fixture.base64Url);

    expect(await parsed.verify(), G2dBindingVerdict.valid);
    expect(
      await parsed.verify(expectedEd25519PublicKey: parsed.ed25519PublicKey),
      G2dBindingVerdict.valid,
    );

    expect(
      fixture.identityFingerprint,
      await G2dIdentityKeyProvider.fingerprintOfPublicKey(parsed.ed25519PublicKey),
      reason: 'the fingerprint names the key inside the binding',
    );
    expect(fixture.identityFingerprint, hasLength(64));
    expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(fixture.identityFingerprint), isTrue,
        reason: 'lowercase hex, as the provider writes it');

    // A different key is not this binding's key, and the verifier says so.
    final G2dPeerFixture other = await buildPeerFixture(3);
    expect(
      await parsed.verify(expectedEd25519PublicKey: other.binding.ed25519PublicKey),
      G2dBindingVerdict.identityMismatch,
    );
  });

  test('fixtures are deterministic and distinct per index', () async {
    final G2dPeerFixture first = await buildPeerFixture(4);
    final G2dPeerFixture again = await buildPeerFixture(4);
    expect(again.base64Url, first.base64Url,
        reason: 'no randomness: the same index gives the same text');

    final Set<String> fingerprints = <String>{};
    for (int index = 0; index < 5; index++) {
      fingerprints.add((await buildPeerFixture(index)).identityFingerprint);
    }
    expect(fingerprints, hasLength(5), reason: 'no two indices share an identity');
  });

  test('importing a fixture is first contact: verified, untrusted, stored', () async {
    final G2dInMemoryPeerBindingStore store = G2dInMemoryPeerBindingStore();
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: store);
    final G2dPeerFixture fixture = await buildPeerFixture(5);

    final G2dPeerImportResult result =
        await repository.importBinding(fixture.base64Url);

    expect(result.status, G2dPeerImportStatus.imported);
    expect(result.entry!.state, G2dIdentityVerificationState.bindingVerified);
    expect(result.entry!.isTrusted, isFalse,
        reason: 'a valid self-signature is not trust');
    expect(result.entry!.identityFingerprint, fixture.identityFingerprint);
    expect(result.entry!.binding.toBytes(), fixture.binding.toBytes());

    final G2dPeerEntry stored = (await store.load()).single;
    expect(stored.binding.toBytes(), fixture.binding.toBytes());
    expect(stored.state, G2dIdentityVerificationState.bindingVerified);
    expect(stored.isTrusted, isFalse);
  });

  test('the fixture persists through the peer slot and reloads untrusted',
      () async {
    final FakeIdentityPlatform platform = FakeIdentityPlatform();
    platform.install();
    addTearDown(platform.uninstall);

    final G2dPeerFixture fixture = await buildPeerFixture(6);
    final G2dPeerBindingRepository repository = G2dPeerBindingRepository(
      store: G2dKeystorePeerBindingStore(channel: G2dIdentityChannel()),
    );
    expect((await repository.importBinding(fixture.base64Url)).status,
        G2dPeerImportStatus.imported);
    expect(platform.peerSaveCount, 1);
    expect(platform.storedPeers, isNotNull);

    // A fresh store and repository, as the next launch would build.
    final G2dPeerBindingRepository relaunched = G2dPeerBindingRepository(
      store: G2dKeystorePeerBindingStore(channel: G2dIdentityChannel()),
    );
    final G2dPeerEntry reloaded = (await relaunched.list()).single;
    expect(reloaded.identityFingerprint, fixture.identityFingerprint);
    expect(reloaded.binding.toBytes(), fixture.binding.toBytes());
    expect(reloaded.state, G2dIdentityVerificationState.bindingVerified);
    expect(reloaded.isTrusted, isFalse, reason: 'a reload never promotes a peer');

    // Trust is still a decision, made explicitly, and it is that decision that persists.
    expect((await relaunched.trust(fixture.identityFingerprint)).isTrusted, isTrue);
    final G2dPeerBindingRepository afterTrust = G2dPeerBindingRepository(
      store: G2dKeystorePeerBindingStore(channel: G2dIdentityChannel()),
    );
    expect((await afterTrust.list()).single.isTrusted, isTrue);
  });

  test('arbitrary base64url text is refused and nothing is written', () async {
    final FakeIdentityPlatform platform = FakeIdentityPlatform();
    platform.install();
    addTearDown(platform.uninstall);

    final G2dPeerBindingRepository repository = G2dPeerBindingRepository(
      store: G2dKeystorePeerBindingStore(channel: G2dIdentityChannel()),
    );

    for (final String text in <String>[notABindingBase64Url, 'not-a-binding', '', '  ']) {
      final G2dPeerImportResult result = await repository.importBinding(text);
      expect(result.status, G2dPeerImportStatus.rejectedMalformed, reason: text);
      expect(result.entry, isNull, reason: text);
    }

    expect(platform.peerSaveCount, 0, reason: 'nothing reached the write path');
    expect(platform.storedPeers, isNull);
    expect(await repository.list(), isEmpty);
  });

  testWidgets('the fixture imports through the peer bindings screen',
      (WidgetTester tester) async {
    final G2dPeerFixture fixture = await buildPeerFixture(7);
    final G2dPeerBindingRepository repository =
        G2dPeerBindingRepository(store: G2dInMemoryPeerBindingStore());

    await tester.pumpWidget(
      MaterialApp(home: PeerBindingsScreen(repository: repository)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
        find.byKey(const Key('peer-import-field')), fixture.base64Url);
    await tester.ensureVisible(find.byKey(const Key('peer-import-action')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('peer-import-action')));
    await tester.pumpAndSettle();

    expect(
      find.text('Binding imported: the signature verifies. It is not trusted.'),
      findsOneWidget,
    );
    expect(find.textContaining('Binding verified'), findsOneWidget);
    expect((await repository.list()).single.isTrusted, isFalse);

    // Decodable non-binding text is still refused, and still writes nothing.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('peer-import-field')), notABindingBase64Url);
    await tester.tap(find.byKey(const Key('peer-import-action')));
    await tester.pumpAndSettle();

    expect(find.text('That text is not a binding. Nothing was stored.'),
        findsOneWidget);
    expect(await repository.list(), hasLength(1));
  });
}
