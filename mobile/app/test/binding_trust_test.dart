import 'package:cryptography/cryptography.dart';
import 'package:duman_messenger/identity/binding_trust.dart';
import 'package:duman_messenger/identity/key_binding.dart';
import 'package:flutter_test/flutter_test.dart';

/// Focused tests for the identity verification state model.
///
/// The point of every case here is the same invariant from a different side: a valid
/// cryptographic binding never becomes trust on its own.
void main() {
  const String identityA = 'aa' 'aa' 'aa' 'aa' 'aa' 'aa' 'aa' 'aa'
      'aa' 'aa' 'aa' 'aa' 'aa' 'aa' 'aa' 'aa'
      'aa' 'aa' 'aa' 'aa' 'aa' 'aa' 'aa' 'aa'
      'aa' 'aa' 'aa' 'aa' 'aa' 'aa' 'aa' 'aa';
  const String identityB = 'bb' 'bb' 'bb' 'bb' 'bb' 'bb' 'bb' 'bb'
      'bb' 'bb' 'bb' 'bb' 'bb' 'bb' 'bb' 'bb'
      'bb' 'bb' 'bb' 'bb' 'bb' 'bb' 'bb' 'bb'
      'bb' 'bb' 'bb' 'bb' 'bb' 'bb' 'bb' 'bb';

  test('a valid binding on first sighting is unverified, not trust', () async {
    final _Keys keys = await _keys(5);
    final G2dKeyBinding binding = keys.binding;

    expect(
      await G2dIdentityBindingEvaluator.evaluate(
        binding: binding,
        identityFingerprint: identityA,
      ),
      G2dIdentityVerificationState.unverified,
    );
  });

  test('acceptance is explicit and only reachable from a verified binding', () async {
    final _Keys keys = await _keys(9);
    final G2dKeyBinding binding = keys.binding;

    final G2dIdentityBindingRecord seen = G2dIdentityBindingRecord(
      identityFingerprint: identityA,
      exchangeFingerprint: 'cc' * 32,
    );
    expect(
      () => seen.accept(atMillis: 1000),
      throwsA(isA<G2dBindingStateError>()),
      reason: 'an unverified record cannot be accepted',
    );

    // A record only reaches `bindingVerified` because something verified the signature;
    // the constructor's default is `unverified`, so the fixture has to say which it is.
    final G2dIdentityBindingRecord verified = G2dIdentityBindingRecord(
      identityFingerprint: identityA,
      exchangeFingerprint: await binding.exchangeKeyFingerprint(),
      state: G2dIdentityVerificationState.bindingVerified,
    );
    expect(
      await G2dIdentityBindingEvaluator.evaluate(
        binding: binding,
        identityFingerprint: identityA,
        previous: verified,
      ),
      G2dIdentityVerificationState.bindingVerified,
    );

    final G2dIdentityBindingRecord accepted = verified.accept(atMillis: 1234);
    expect(accepted.state, G2dIdentityVerificationState.acceptedByUser);
    expect(accepted.acceptedAtMillis, 1234);
    expect(
      accepted.acceptsExactly(
        identity: identityA,
        exchange: await binding.exchangeKeyFingerprint(),
      ),
      isTrue,
    );
    expect(
      accepted.acceptsExactly(identity: identityB, exchange: 'cc' * 32),
      isFalse,
    );
    expect(
      await G2dIdentityBindingEvaluator.evaluate(
        binding: binding,
        identityFingerprint: identityA,
        previous: accepted,
      ),
      G2dIdentityVerificationState.acceptedByUser,
    );
    expect(accepted.toString(), isNot(contains('aa')));
  });

  test('a binding that fails its own signature is invalid, even beside a good record',
      () async {
    final _Keys keys = await _keys(13);
    final List<int> bytes = keys.binding.toBytes();
    bytes[57] = bytes[57] ^ 0x01;
    final G2dKeyBinding tampered = G2dKeyBinding.fromBytes(bytes);

    final G2dIdentityBindingRecord accepted = G2dIdentityBindingRecord(
      identityFingerprint: identityA,
      exchangeFingerprint: await keys.binding.exchangeKeyFingerprint(),
      state: G2dIdentityVerificationState.bindingVerified,
    ).accept(atMillis: 4321);

    expect(
      await G2dIdentityBindingEvaluator.evaluate(
        binding: tampered,
        identityFingerprint: identityA,
        previous: accepted,
      ),
      G2dIdentityVerificationState.bindingInvalid,
    );
  });

  test('a different identity key is a change, and acceptance must be redone', () async {
    final _Keys keys = await _keys(17);
    final G2dIdentityBindingRecord accepted = G2dIdentityBindingRecord(
      identityFingerprint: identityA,
      exchangeFingerprint: await keys.binding.exchangeKeyFingerprint(),
      state: G2dIdentityVerificationState.bindingVerified,
    ).accept(atMillis: 2000);

    expect(
      await G2dIdentityBindingEvaluator.evaluate(
        binding: keys.binding,
        identityFingerprint: identityB,
        previous: accepted,
      ),
      G2dIdentityVerificationState.identityChanged,
    );

    final G2dIdentityBindingRecord changed = accepted._asChanged(identityB);
    expect(
      () => changed.accept(atMillis: 3000),
      throwsA(isA<G2dBindingStateError>()),
      reason: 'a changed identity needs its own ceremony',
    );
    final G2dIdentityBindingRecord reaffirmed =
        changed.acceptChangedIdentity(atMillis: 3000);
    expect(reaffirmed.state, G2dIdentityVerificationState.acceptedByUser);
    expect(reaffirmed.identityFingerprint, identityB);
    expect(reaffirmed.previousIdentityFingerprint, identityA);
    expect(reaffirmed.reason, G2dIdentityBindingRecord.reasonUserAcceptedIdentityChange);
  });

  test('a substituted exchange key does not inherit acceptance', () async {
    final _Keys keys = await _keys(19);
    final _Keys other = await _keys(29);
    final G2dIdentityBindingRecord accepted = G2dIdentityBindingRecord(
      identityFingerprint: identityA,
      exchangeFingerprint: await other.binding.exchangeKeyFingerprint(),
      state: G2dIdentityVerificationState.bindingVerified,
    ).accept(atMillis: 1500);

    expect(
      await G2dIdentityBindingEvaluator.evaluate(
        binding: keys.binding,
        identityFingerprint: identityA,
        previous: accepted,
      ),
      G2dIdentityVerificationState.identityChanged,
    );
  });

  test('a rotation that does not continue the chain is refused', () async {
    final _Keys keys = await _keys(23);
    final G2dKeyBinding first = keys.binding;
    final G2dKeyBinding skipped = await G2dKeyBinding.sign(
      ed25519Seed: keys.seed,
      x25519PublicKey: keys.x25519PublicKey,
      generation: 3,
      previousBindingDigest: await first.digest(),
    );

    expect(await skipped.verify(), G2dBindingVerdict.valid);
    expect(
      await G2dIdentityBindingEvaluator.evaluate(
        binding: skipped,
        identityFingerprint: identityA,
        previousBinding: first,
      ),
      G2dIdentityVerificationState.bindingInvalid,
      reason: 'a valid signature over a skipped generation is still a substitution',
    );
  });

  test('the record codec is strict and round-trips an acceptance', () async {
    final _Keys keys = await _keys(31);
    final G2dIdentityBindingRecord accepted = G2dIdentityBindingRecord(
      identityFingerprint: identityA,
      exchangeFingerprint: await keys.binding.exchangeKeyFingerprint(),
      state: G2dIdentityVerificationState.bindingVerified,
    ).accept(atMillis: 7777);

    final G2dIdentityBindingRecord decoded =
        G2dIdentityBindingRecord.fromMap(accepted.toMap());
    expect(decoded.toMap(), accepted.toMap());
    expect(decoded.state, G2dIdentityVerificationState.acceptedByUser);

    // An acceptance with no time, no reason, or a reason that is not the user's is refused.
    expect(
      () => G2dIdentityBindingRecord.fromMap(<String, Object?>{
        'version': 1,
        'identityFingerprint': identityA,
        'exchangeFingerprint': 'cc' * 32,
        'state': 'acceptedByUser',
      }),
      throwsFormatException,
    );
    expect(
      () => G2dIdentityBindingRecord.fromMap(<String, Object?>{
        'version': 1,
        'identityFingerprint': identityA,
        'exchangeFingerprint': 'cc' * 32,
        'state': 'trusted',
      }),
      throwsFormatException,
    );
    expect(
      () => G2dIdentityBindingRecord.fromMap(<String, Object?>{
        'version': 2,
        'identityFingerprint': identityA,
        'exchangeFingerprint': 'cc' * 32,
        'state': 'unverified',
      }),
      throwsFormatException,
    );
    // A fingerprint that is not the shape the rest of the app produces is refused.
    expect(
      () => G2dIdentityBindingRecord(
        identityFingerprint: 'not-a-fingerprint',
        exchangeFingerprint: 'cc' * 32,
      ),
      throwsFormatException,
    );
  });

  test('an explicit rejection decision round-trips with its state', () async {
    final _Keys keys = await _keys(37);
    final G2dIdentityBindingRecord rejected = G2dIdentityBindingRecord(
      identityFingerprint: identityA,
      exchangeFingerprint: await keys.binding.exchangeKeyFingerprint(),
      state: G2dIdentityVerificationState.bindingInvalid,
      stateChangedAtMillis: 5000,
      reason: 'rejected_by_user',
      decision: G2dIdentityBindingRecord.decisionUserRejected,
    );

    expect(rejected.state, G2dIdentityVerificationState.bindingInvalid,
        reason: 'the five state names did not change');
    expect(rejected.isUserRejected, isTrue);
    expect(rejected.toMap()['decision'], 'user_rejected');
    expect(rejected.toMap()['state'], 'bindingInvalid',
        reason: 'the decision is a second key, not a sixth state');

    final G2dIdentityBindingRecord decoded =
        G2dIdentityBindingRecord.fromMap(rejected.toMap());
    expect(decoded.toMap(), rejected.toMap());
    expect(decoded.decision, G2dIdentityBindingRecord.decisionUserRejected);
    expect(decoded.isUserRejected, isTrue);
    expect(decoded.isAccepted, isFalse);
  });

  test('a record written before the decision field decodes to exactly what it was', () {
    // Byte-for-byte what the previous build wrote for a refusal: the state and the
    // free-text reason, and no decision key.
    final Map<String, Object?> legacy = <String, Object?>{
      'version': 1,
      'identityFingerprint': identityA,
      'exchangeFingerprint': 'cc' * 32,
      'state': 'bindingInvalid',
      'stateChangedAtMillis': 4000,
      'reason': 'rejected_by_user',
    };

    final G2dIdentityBindingRecord decoded = G2dIdentityBindingRecord.fromMap(legacy);

    expect(decoded.state, G2dIdentityVerificationState.bindingInvalid);
    expect(decoded.reason, 'rejected_by_user');
    expect(decoded.decision, isNull, reason: 'the free-text reason is not a decision');
    expect(decoded.isUserRejected, isFalse);
    expect(decoded.toMap(), legacy,
        reason: 'decoding and re-encoding a legacy record adds nothing');

    // Even a reason string spelled like the decision does not become one: only the key
    // that means it is read as a decision.
    final G2dIdentityBindingRecord spelled = G2dIdentityBindingRecord.fromMap(
      <String, Object?>{...legacy, 'reason': 'user_rejected'},
    );
    expect(spelled.decision, isNull);
    expect(spelled.isUserRejected, isFalse);
    expect(spelled.toMap().containsKey('decision'), isFalse);
  });

  test('an unknown or mistyped decision is refused, not repaired', () {
    Map<String, Object?> withDecision(Object? value) => <String, Object?>{
          'version': 1,
          'identityFingerprint': identityA,
          'exchangeFingerprint': 'cc' * 32,
          'state': 'bindingInvalid',
          'decision': value,
        };

    for (final Object? bad in <Object?>[
      'trusted_forever',
      'USER_REJECTED',
      'userRejected',
      '',
      7,
      true,
      <String>['user_rejected'],
    ]) {
      expect(
        () => G2dIdentityBindingRecord.fromMap(withDecision(bad)),
        throwsFormatException,
        reason: 'decision=$bad',
      );
    }

    // An explicit JSON null is "no decision recorded", the same as an absent key.
    final G2dIdentityBindingRecord explicitNull =
        G2dIdentityBindingRecord.fromMap(withDecision(null));
    expect(explicitNull.decision, isNull);
    expect(explicitNull.isUserRejected, isFalse);
    expect(explicitNull.toMap().containsKey('decision'), isFalse);
  });

  test('a decision attached to any other state is refused', () {
    for (final String state in <String>[
      'unverified',
      'bindingVerified',
      'identityChanged',
    ]) {
      expect(
        () => G2dIdentityBindingRecord.fromMap(<String, Object?>{
          'version': 1,
          'identityFingerprint': identityA,
          'exchangeFingerprint': 'cc' * 32,
          'state': state,
          'decision': 'user_rejected',
        }),
        throwsFormatException,
        reason: state,
      );
    }

    // `acceptedByUser` needs its own facts, so supply them: the decision is the only
    // thing wrong with this map, and it must still be refused.
    expect(
      () => G2dIdentityBindingRecord.fromMap(<String, Object?>{
        'version': 1,
        'identityFingerprint': identityA,
        'exchangeFingerprint': 'cc' * 32,
        'state': 'acceptedByUser',
        'acceptedAtMillis': 1000,
        'reason': 'user_accepted',
        'decision': 'user_rejected',
      }),
      throwsFormatException,
      reason: 'nobody accepts and refuses in one record',
    );

    // The constructor enforces the same rule without a map in the way.
    expect(
      () => G2dIdentityBindingRecord(
        identityFingerprint: identityA,
        exchangeFingerprint: 'cc' * 32,
        state: G2dIdentityVerificationState.bindingVerified,
        decision: G2dIdentityBindingRecord.decisionUserRejected,
      ),
      throwsFormatException,
    );
  });

  test('unknown unrelated keys stay ignored so a newer build stays readable', () {
    final G2dIdentityBindingRecord decoded = G2dIdentityBindingRecord.fromMap(
      <String, Object?>{
        'version': 1,
        'identityFingerprint': identityA,
        'exchangeFingerprint': 'cc' * 32,
        'state': 'bindingInvalid',
        'decision': 'user_rejected',
        'someFutureField': <String, Object?>{'nested': true},
      },
    );

    expect(decoded.isUserRejected, isTrue);
    expect(decoded.decision, G2dIdentityBindingRecord.decisionUserRejected);
    expect(decoded.toMap().containsKey('someFutureField'), isFalse,
        reason: 'unknown keys are not copied forward');
  });
}

class _Keys {
  const _Keys({required this.seed, required this.x25519PublicKey, required this.binding});

  final List<int> seed;
  final List<int> x25519PublicKey;
  final G2dKeyBinding binding;
}

Future<_Keys> _keys(int base) async {
  final List<int> seed = List<int>.generate(32, (int i) => (base + i) & 0xFF);
  final SimpleKeyPair edPair = await Ed25519().newKeyPairFromSeed(seed);
  final SimplePublicKey edPublic = await edPair.extractPublicKey();
  final List<int> xSeed = List<int>.generate(32, (int i) => (base * 5 + i) & 0xFF);
  final SimpleKeyPair xPair = await X25519().newKeyPairFromSeed(xSeed);
  final SimplePublicKey xPublic = await xPair.extractPublicKey();

  final G2dKeyBinding binding = await G2dKeyBinding.sign(
    ed25519Seed: seed,
    x25519PublicKey: xPublic.bytes,
  );
  expect(binding.ed25519PublicKey, edPublic.bytes);
  return _Keys(seed: seed, x25519PublicKey: xPublic.bytes, binding: binding);
}

extension on G2dIdentityBindingRecord {
  /// Rebuilds this record as a changed identity, which is how a caller would persist a
  /// change it observed. Mirrors the evaluator's verdict without widening the public API.
  G2dIdentityBindingRecord _asChanged(String identity) {
    expect(state, G2dIdentityVerificationState.acceptedByUser);
    return G2dIdentityBindingRecord(
      identityFingerprint: identity,
      exchangeFingerprint: exchangeFingerprint,
      state: G2dIdentityVerificationState.identityChanged,
      previousIdentityFingerprint: identityFingerprint,
      stateChangedAtMillis: acceptedAtMillis,
      reason: 'identity_changed',
    );
  }
}
