/// Deterministic, cryptographically real peer bindings.
///
/// Two uses, one implementation: the focused tests import these fixtures through the
/// production repository, and the owner can paste the same Base64URL text into the app to
/// watch a real import land in the list.
///
/// * **Independent of the device.** Every seed here is derived from a small integer and
///   exists only in test code. Nothing reads, overwrites, rotates or regenerates the
///   device identity, its keys, its self-binding or its peer records.
/// * **Really signed.** The binding is produced by [G2dKeyBinding.sign] and verified by
///   [G2dKeyBinding.verify] — the production signer and check — so a fixture that imports
///   in a test imports in the app. There is no test-only path through validation, and the
///   parser is the one the app uses.
/// * **Reproducible.** The same index yields the same bytes on every machine: Ed25519
///   signing in `package:cryptography` is deterministic for a given seed and message, so
///   no timestamp or randomness enters the fixture.
library;

import 'package:cryptography/cryptography.dart';
import 'package:duman_messenger/identity/identity_key_provider.dart';
import 'package:duman_messenger/identity/key_binding.dart';

/// Base64URL text that decodes but is not a binding.
///
/// It exists so tests can prove that decodable input is still refused, rather than only
/// proving that obvious nonsense is.
const String notABindingBase64Url = 'c3ViamVjdHM_X2Q9MQ';

/// One fixture peer: its signed binding and the identity fingerprint it must hash to.
class G2dPeerFixture {
  const G2dPeerFixture({
    required this.binding,
    required this.identityFingerprint,
  });

  final G2dKeyBinding binding;

  /// `SHA-256("DumanDevice/v1" || ed25519_public_key)`, lowercase hex — computed by the
  /// same provider the app uses, never by a second implementation in test code.
  final String identityFingerprint;

  String get base64Url => binding.toBase64Url();

  int get generation => binding.generation;
}

/// The independent identity seed for fixture [index].
///
/// Indices `0..188` give distinct seeds (the multiplier is coprime with 189); tests use
/// small indices, and a test below checks that the first few do not collide. Every byte
/// lands in `0x21..0xdd`, so no fixture seed is all zeros or all ones.
List<int> peerFixtureIdentitySeed(int index) =>
    List<int>.generate(32, (int i) => 0x21 + ((index * 37 + i * 11) % 0xbd));

/// The independent exchange seed for fixture [index].
///
/// Separate from the identity seed on purpose: one seed must not produce both keys, even
/// in a fixture.
List<int> peerFixtureExchangeSeed(int index) =>
    List<int>.generate(32, (int i) => 0x21 + ((index * 53 + i * 17 + 7) % 0xbd));

/// Builds fixture [index] as a real signed binding.
///
/// [exchangeIndex] defaults to [index]; pass another value for a peer that announced a
/// new exchange key — with [generation] and [previous] set accordingly, that is a genuine
/// continuing rotation, not a replacement.
Future<G2dPeerFixture> buildPeerFixture(
  int index, {
  int? exchangeIndex,
  int generation = 1,
  G2dPeerFixture? previous,
}) async {
  final List<int> identitySeed = peerFixtureIdentitySeed(index);
  final SimplePublicKey exchange = await (await X25519()
          .newKeyPairFromSeed(peerFixtureExchangeSeed(exchangeIndex ?? index)))
      .extractPublicKey();

  final G2dKeyBinding binding = await G2dKeyBinding.sign(
    ed25519Seed: identitySeed,
    x25519PublicKey: exchange.bytes,
    generation: generation,
    previousBindingDigest: previous == null ? null : await previous.binding.digest(),
  );

  return G2dPeerFixture(
    binding: binding,
    identityFingerprint:
        await G2dIdentityKeyProvider.fingerprintOfPublicKey(binding.ed25519PublicKey),
  );
}

/// Fixture [index] rotated to a fresh exchange key, continuing the pinned chain.
///
/// Same identity key, different exchange key, generation + 1, naming the previous
/// digest — the shape [G2dKeyBinding.continuesFrom] accepts and the one a peer's real
/// rotation would have.
Future<G2dPeerFixture> buildRotatedPeerFixture(
  int index, {
  required G2dPeerFixture previous,
}) =>
    buildPeerFixture(
      index,
      exchangeIndex: index + 500,
      generation: previous.generation + 1,
      previous: previous,
    );
