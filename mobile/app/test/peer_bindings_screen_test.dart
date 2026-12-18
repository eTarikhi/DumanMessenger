import 'package:cryptography/cryptography.dart';
import 'package:duman_messenger/identity/binding_trust.dart';
import 'package:duman_messenger/identity/identity_key_provider.dart';
import 'package:duman_messenger/identity/identity_models.dart';
import 'package:duman_messenger/identity/identity_channel.dart';
import 'package:duman_messenger/identity/key_binding.dart';
import 'package:duman_messenger/identity/peer_binding_repository.dart';
import 'package:duman_messenger/identity/peer_binding_store.dart';
import 'package:duman_messenger/screens/peer_bindings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

  /// Answers the confirmation dialog. Its buttons sit in an overlay, not a scroll view,
  /// so they are tapped directly rather than scrolled into place.
  Future<void> answerDialog(WidgetTester tester, {required bool accept}) async {
    await tester.tap(find.byKey(
        Key(accept ? 'peer-dialog-confirm' : 'peer-dialog-cancel')));
    await tester.pumpAndSettle();
  }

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

  testWidgets('the full fingerprint is hidden until it is asked for',
      (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(5);
    await importText(tester, peer.binding.toBase64Url());

    final String fingerprint = (await repository.list()).single.identityFingerprint;
    final String grouped =
        G2dIdentityRecord.formatFingerprintForDisplay(fingerprint);

    // Default: abbreviation only, and no complete fingerprint anywhere.
    expect(textOf(tester, const Key('peer-fingerprint-0')),
        formatPeerFingerprintForDisplay(fingerprint));
    expect(find.byKey(const Key('peer-full-fingerprint-0')), findsNothing);
    expect(find.text(grouped), findsNothing, reason: 'not revealed by default');
    // The field holds what was pasted — that is the user's own input, kept so it can be
    // re-submitted. The *card* must show none of it, and the complete fingerprint appears
    // nowhere until it is asked for.
    expect(
      find.descendant(
        of: find.byKey(const Key('peer-card-0')),
        matching: find.text(peer.binding.toBase64Url()),
      ),
      findsNothing,
      reason: 'the record card shows no binding text',
    );

    await tapKey(tester, const Key('peer-reveal-0'));
    expect(tester.widget<SelectableText>(
            find.byKey(const Key('peer-full-fingerprint-0'))).data, grouped);

    await tapKey(tester, const Key('peer-reveal-0'));
    expect(find.byKey(const Key('peer-full-fingerprint-0')), findsNothing,
        reason: 'hiding it again removes it');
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
    expect(find.byKey(const Key('peer-dialog-fingerprint')), findsOneWidget);
    await answerDialog(tester, accept: true);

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
    expect(find.byKey(const Key('peer-dialog-fingerprint')), findsOneWidget,
        reason: 'the dialog shows the fingerprint being rejected');
    expect(find.textContaining('cannot be undone'), findsOneWidget);
    await answerDialog(tester, accept: true);

    // What this device did, not a verdict about a signature.
    expect(
      textOf(tester, const Key('peer-state-0')),
      'Rejected on this device — not trusted. The pinned fingerprint is kept '
      'as evidence.',
    );
    expect(textOf(tester, const Key('peer-state-0')), isNot(contains('Binding invalid')));
    expect(
      textOf(tester, const Key('peer-state-0')),
      isNot(contains('cannot be used')),
      reason: 'the refusal this screen recorded is not worded as a legacy record',
    );
    expect(find.byKey(const Key('peer-card-0')), findsOneWidget,
        reason: 'rejection is not deletion');
    expect(find.byKey(const Key('peer-reject-0')), findsNothing);
    expect(find.byKey(const Key('peer-trust-0')), findsNothing);

    final G2dPeerEntry rejected = (await repository.list()).single;
    expect(rejected.record.decision, G2dIdentityBindingRecord.decisionUserRejected,
        reason: 'the tap records the decision that earns this sentence');
    expect(rejected.binding.toBytes(), peer.binding.toBytes(),
        reason: 'the pin survives the rejection');
    expect(rejected.isTrusted, isFalse);

    // Re-importing the same binding does not reopen the peer.
    await importText(tester, peer.binding.toBase64Url());
    expect(find.text('This peer was rejected on this device. Nothing was imported.'),
        findsOneWidget);
    expect((await repository.list()).single.state, rejected.state);
  });

  testWidgets('a legacy rejection is worded neutrally and offers no decision',
      (tester) async {
    // A record from before the decision field existed: the refusal is in the state and
    // the free-text reason only, and the screen must not attribute that to a person.
    final _Peer peer = await _makePeer(47);
    final String fingerprint = await G2dIdentityKeyProvider.fingerprintOfPublicKey(
      peer.binding.ed25519PublicKey,
    );
    final G2dInMemoryPeerBindingStore store = G2dInMemoryPeerBindingStore(
      initial: <G2dPeerEntry>[
        G2dPeerEntry.fromMap(<String, Object?>{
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
        }),
      ],
    );
    final G2dPeerBindingRepository repository =
        await pumpScreen(tester, store: store);

    expect(
      textOf(tester, const Key('peer-state-0')),
      'This record cannot be used and is not trusted. Its pinned fingerprint is kept.',
    );
    expect(textOf(tester, const Key('peer-state-0')),
        isNot(contains('Rejected on this device')),
        reason: 'this record never recorded a decision');
    expect(find.byKey(const Key('peer-card-0')), findsOneWidget,
        reason: 'the evidence is still listed');
    expect(find.byKey(const Key('peer-reject-0')), findsNothing);
    expect(find.byKey(const Key('peer-trust-0')), findsNothing);

    final G2dPeerEntry legacy = (await repository.list()).single;
    expect(legacy.record.decision, isNull);
    expect(legacy.isRejected, isTrue, reason: 'a legacy refusal is still a refusal');
    expect(legacy.isTrusted, isFalse);

    // And the import gate refuses it like any other rejection: no write, no reopening.
    await importText(tester, peer.binding.toBase64Url());
    expect(find.text('This peer was rejected on this device. Nothing was imported.'),
        findsOneWidget);
    expect((await repository.list()).single.toMap(), legacy.toMap());
  });

  testWidgets('text that is not a binding is refused in a sentence', (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);

    await importText(tester, 'not-a-binding');
    expect(find.text('That text is not a binding. Nothing was stored.'),
        findsOneWidget);

    // Whitespace is not malformed text: it is nothing to import, and says so.
    await importText(tester, '   ');
    expect(find.text('Paste a binding first. Nothing was imported.'), findsOneWidget);
    expect(find.text('That text is not a binding. Nothing was stored.'), findsNothing);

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

  testWidgets('copy puts exactly the full fingerprint on the clipboard',
      (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(23);
    await importText(tester, peer.binding.toBase64Url());

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    final String fingerprint = (await repository.list()).single.identityFingerprint;
    await tapKey(tester, const Key('peer-copy-0'));

    expect(copied, fingerprint);
    expect(find.text('Public fingerprint copied.'), findsOneWidget);
    expect(find.byKey(const Key('peer-full-fingerprint-0')), findsNothing,
        reason: 'copying does not reveal it on screen');
  });

  testWidgets('cancelling the reject dialog writes nothing', (tester) async {
    final _RecordingStore store = _RecordingStore();
    final G2dPeerBindingRepository repository =
        await pumpScreen(tester, store: store);
    final _Peer peer = await _makePeer(29);
    await importText(tester, peer.binding.toBase64Url());
    final int writes = store.saves;

    await tapKey(tester, const Key('peer-reject-0'));
    await answerDialog(tester, accept: false);

    expect(store.saves, writes, reason: 'cancel is not a write');
    final G2dPeerEntry stored = (await repository.list()).single;
    expect(stored.state, G2dIdentityVerificationState.bindingVerified);
    expect(textOf(tester, const Key('peer-state-0')), contains('Binding verified'));
  });

  testWidgets('cancelling the changed-identity dialog writes nothing',
      (tester) async {
    final _RecordingStore store = _RecordingStore();
    final G2dPeerBindingRepository repository =
        await pumpScreen(tester, store: store);
    final _Peer first = await _makePeer(31);
    final _Peer rotated = await _makePeer(31, exchangeBase: 53, generation: 2,
        previous: first.binding);
    await importText(tester, first.binding.toBase64Url());
    await importText(tester, rotated.binding.toBase64Url());
    final int writes = store.saves;

    await tapKey(tester, const Key('peer-trust-changed-0'));
    await answerDialog(tester, accept: false);

    expect(store.saves, writes, reason: 'cancel is not a write');
    final G2dPeerEntry stored = (await repository.list()).single;
    expect(stored.state, G2dIdentityVerificationState.identityChanged);
    expect(stored.observedBinding, isNotNull, reason: 'the change is still pending');
    expect(textOf(tester, const Key('peer-state-0')), contains('Identity changed'));
  });

  testWidgets('the card shows generation and a device-recorded time',
      (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(37);
    await importText(tester, peer.binding.toBase64Url());

    expect(textOf(tester, const Key('peer-generation-0')), 'Binding generation 1');
    final String recorded = textOf(tester, const Key('peer-recorded-at-0'));
    expect(recorded, startsWith('Recorded time: '));
    expect(recorded, contains('(device clock)'),
        reason: 'a device clock is not an authority');
    expect(find.byKey(const Key('peer-previous-0')), findsNothing,
        reason: 'nothing has been displaced yet');

    // After an accepted change the record names the displaced fingerprint.
    final _Peer rotated = await _makePeer(37, exchangeBase: 41, generation: 2,
        previous: peer.binding);
    await importText(tester, rotated.binding.toBase64Url());
    await tapKey(tester, const Key('peer-trust-changed-0'));
    await answerDialog(tester, accept: true);

    expect(textOf(tester, const Key('peer-generation-0')), 'Binding generation 2');
    expect(find.byKey(const Key('peer-previous-0')), findsOneWidget);
    expect((await repository.list()).single.state,
        G2dIdentityVerificationState.acceptedByUser,
        reason: 'the accepted change is what the card is describing');
  });

  testWidgets('an empty field is reported as empty, not as bad text', (tester) async {
    final _RecordingStore store = _RecordingStore();
    final G2dPeerBindingRepository repository =
        await pumpScreen(tester, store: store);
    final int loads = store.loads;
    final int saves = store.saves;

    await tapKey(tester, const Key('peer-import-action'));

    expect(find.text('Paste a binding first. Nothing was imported.'), findsOneWidget);
    expect(find.text('That text is not a binding. Nothing was stored.'), findsNothing);
    expect(store.loads, loads, reason: 'the repository is not entered at all');
    expect(store.saves, saves, reason: 'nothing is written');
    expect(await repository.list(), isEmpty);
  });

  testWidgets('a successful import keeps the text in the field', (tester) async {
    await pumpScreen(tester);
    final _Peer peer = await _makePeer(41);
    final String text = peer.binding.toBase64Url();
    await importText(tester, text);

    expect(find.text('Binding imported: the signature verifies. It is not trusted.'),
        findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('peer-import-field')))
          .controller!
          .text,
      text,
      reason: 'the imported text stays, so it can be submitted again deliberately',
    );
  });

  testWidgets('the retained text answers with the rejection, not a parse failure',
      (tester) async {
    final _RecordingStore store = _RecordingStore();
    final G2dPeerBindingRepository repository =
        await pumpScreen(tester, store: store);
    final _Peer peer = await _makePeer(43);
    await importText(tester, peer.binding.toBase64Url());
    await tapKey(tester, const Key('peer-reject-0'));
    await answerDialog(tester, accept: true);

    final G2dPeerEntry rejected = (await repository.list()).single;
    final int saves = store.saves;

    // No pasting and no typing: the field still holds the binding that was imported.
    await tapKey(tester, const Key('peer-import-action'));

    expect(
      find.text('This peer was rejected on this device. Nothing was imported.'),
      findsOneWidget,
    );
    expect(find.text('That text is not a binding. Nothing was stored.'), findsNothing);
    expect(store.saves, saves, reason: 'a refusal writes nothing');

    final G2dPeerEntry after = (await repository.list()).single;
    expect(after.state, G2dIdentityVerificationState.bindingInvalid);
    expect(after.binding.toBytes(), rejected.binding.toBytes());
    expect(after.binding.toBytes(), peer.binding.toBytes());
    expect(after.isTrusted, isFalse);
  });

  testWidgets('the card surfaces the exchange key fingerprint', (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(59);
    await importText(tester, peer.binding.toBase64Url());
    final G2dPeerEntry entry = (await repository.list()).single;

    // Short form is always visible, next to the identity fingerprint.
    expect(
      textOf(tester, const Key('peer-exchange-0')),
      formatPeerFingerprintForDisplay(entry.record.exchangeFingerprint),
    );
    // The full exchange fingerprint is hidden until revealed, like the identity one.
    expect(find.byKey(const Key('peer-full-exchange-0')), findsNothing);
    await tapKey(tester, const Key('peer-reveal-0'));
    expect(
      tester
          .widget<SelectableText>(find.byKey(const Key('peer-full-exchange-0')))
          .data,
      G2dIdentityRecord.formatFingerprintForDisplay(entry.record.exchangeFingerprint),
    );
    // The card shows only public fingerprints/state — never the raw binding text.
    expect(
      find.descendant(
        of: find.byKey(const Key('peer-card-0')),
        matching: find.text(peer.binding.toBase64Url()),
      ),
      findsNothing,
    );
  });

  testWidgets('copy exchange key puts exactly the exchange fingerprint on the clipboard',
      (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(61);
    await importText(tester, peer.binding.toBase64Url());

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    final String exchange =
        (await repository.list()).single.record.exchangeFingerprint;
    await tapKey(tester, const Key('peer-copy-exchange-0'));

    expect(copied, exchange);
    expect(find.text('Public fingerprint copied.'), findsOneWidget);
    expect(find.byKey(const Key('peer-full-exchange-0')), findsNothing,
        reason: 'copying does not reveal it on screen');
  });

  // --- identity-change fingerprint comparison (STEP 11) ----------------------

  testWidgets('a peer without an identity change shows no observed exchange section',
      (tester) async {
    await pumpScreen(tester);
    final _Peer peer = await _makePeer(67);
    await importText(tester, peer.binding.toBase64Url());

    expect(find.byKey(const Key('peer-observed-exchange-0')), findsNothing);
    expect(find.byKey(const Key('peer-copy-observed-exchange-0')), findsNothing);
    expect(find.textContaining('Observed exchange key'), findsNothing);
  });

  testWidgets('an identity-changed peer shows recorded and observed keys as distinct',
      (tester) async {
    final repository = await pumpScreen(tester);
    final _Peer first = await _makePeer(71);
    final _Peer rotated = await _makePeer(71,
        exchangeBase: 83, generation: 2, previous: first.binding);
    await importText(tester, first.binding.toBase64Url());
    await importText(tester, rotated.binding.toBase64Url());

    final G2dPeerEntry entry = (await repository.list()).single;
    expect(entry.state, G2dIdentityVerificationState.identityChanged);
    final String recorded = await first.binding.exchangeKeyFingerprint();
    final String observed = await rotated.binding.exchangeKeyFingerprint();
    expect(recorded, isNot(observed));

    // Recorded names the PIN (first), not the observed key the record now carries.
    expect(textOf(tester, const Key('peer-exchange-0')),
        formatPeerFingerprintForDisplay(recorded));
    expect(textOf(tester, const Key('peer-observed-exchange-0')),
        formatPeerFingerprintForDisplay(observed));
    expect(find.textContaining('Observed exchange key (not accepted)'), findsOneWidget);

    // Reveal exposes the correct full value for each field.
    await tapKey(tester, const Key('peer-reveal-0'));
    expect(
      tester.widget<SelectableText>(find.byKey(const Key('peer-full-exchange-0'))).data,
      G2dIdentityRecord.formatFingerprintForDisplay(recorded),
    );
    expect(
      tester
          .widget<SelectableText>(
              find.byKey(const Key('peer-full-observed-exchange-0')))
          .data,
      G2dIdentityRecord.formatFingerprintForDisplay(observed),
    );

    // No raw binding text in the card.
    expect(
      find.descendant(
        of: find.byKey(const Key('peer-card-0')),
        matching: find.text(rotated.binding.toBase64Url()),
      ),
      findsNothing,
    );
  });

  testWidgets('copying the observed key copies exactly the observed fingerprint',
      (tester) async {
    await pumpScreen(tester);
    final _Peer first = await _makePeer(73);
    final _Peer rotated = await _makePeer(73,
        exchangeBase: 89, generation: 2, previous: first.binding);
    await importText(tester, first.binding.toBase64Url());
    await importText(tester, rotated.binding.toBase64Url());

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    final String observed = await rotated.binding.exchangeKeyFingerprint();
    await tapKey(tester, const Key('peer-copy-observed-exchange-0'));
    expect(copied, observed);
  });

  // --- accessibility semantics (STEP 13) -------------------------------------

  testWidgets('identity fingerprint value carries a descriptive semantics label',
      (tester) async {
    final G2dPeerBindingRepository repository = await pumpScreen(tester);
    final _Peer peer = await _makePeer(93);
    await importText(tester, peer.binding.toBase64Url());
    final String fp = (await repository.list()).single.identityFingerprint;
    final Text value =
        tester.widget<Text>(find.byKey(const Key('peer-fingerprint-0')));
    expect(
      value.semanticsLabel,
      'Peer identity fingerprint: ${formatPeerFingerprintForDisplay(fp)}',
    );
  });

  testWidgets('recorded and observed exchange values have distinct semantics; observed is '
      'announced not accepted; concealed full values are absent', (tester) async {
    await pumpScreen(tester);
    final _Peer first = await _makePeer(91);
    final _Peer rotated = await _makePeer(91,
        exchangeBase: 97, generation: 2, previous: first.binding);
    await importText(tester, first.binding.toBase64Url());
    await importText(tester, rotated.binding.toBase64Url());

    final String recorded = await first.binding.exchangeKeyFingerprint();
    final String observed = await rotated.binding.exchangeKeyFingerprint();

    final Text recordedValue =
        tester.widget<Text>(find.byKey(const Key('peer-exchange-0')));
    final Text observedValue =
        tester.widget<Text>(find.byKey(const Key('peer-observed-exchange-0')));

    // Distinct values, each labelled with its role.
    expect(recordedValue.data, formatPeerFingerprintForDisplay(recorded));
    expect(observedValue.data, formatPeerFingerprintForDisplay(observed));
    expect(recordedValue.semanticsLabel, contains('Recorded exchange key'));
    expect(recordedValue.semanticsLabel, isNot(contains('not accepted')));
    expect(observedValue.semanticsLabel, contains('not accepted'));

    // While concealed, the full observed value is not in the tree at all.
    expect(find.byKey(const Key('peer-full-observed-exchange-0')), findsNothing);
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

/// A store that keeps its peers and counts commits.
class _RecordingStore implements G2dPeerBindingStore {
  List<G2dPeerEntry> entries = <G2dPeerEntry>[];

  int saves = 0;

  /// Reads are counted as well: an import starts with a load, so an unchanged count is
  /// evidence that the repository was never entered.
  int loads = 0;

  @override
  String get storeKind => 'recording';

  @override
  bool get isPersistent => true;

  @override
  Future<List<G2dPeerEntry>> load() async {
    loads += 1;
    return List<G2dPeerEntry>.unmodifiable(entries);
  }

  @override
  Future<void> save(List<G2dPeerEntry> peers) async {
    saves += 1;
    entries = <G2dPeerEntry>[...peers];
  }
}
