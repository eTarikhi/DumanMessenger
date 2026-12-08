import 'dart:convert';

import 'binding_trust.dart';
import 'identity_channel.dart';
import 'identity_key_provider.dart';
import 'key_binding.dart';
import 'peer_binding_repository.dart';

/// Raised when the stored peer records cannot be read, or cannot be believed.
///
/// One type for both failures on purpose. The identity slots distinguish "corrupt"
/// from "unavailable" because corruption there is the only state that permits a
/// destructive reset; peer records have no reset, so a caller can only do one thing
/// either way — report it and write nothing. Pretending to choose would be a lie with
/// a destructive button attached.
class G2dPeerStorageException implements Exception {
  const G2dPeerStorageException(this.message);

  /// Fixed text. Never a fingerprint, a key, a signature or payload content: this
  /// message can be shown and logged, and those values must not be.
  final String message;

  @override
  String toString() => 'G2dPeerStorageException: $message';
}

/// Durable peer storage on Android: directory `peers`, Keystore alias `g2d.peers.v1`,
/// the same two-slot AES-256-GCM envelope as the other five slots.
///
/// The payload is a versioned document holding the imported peer entries. It contains
/// only public bindings and trust decisions — no private key — and it is encrypted at
/// rest anyway, because a list of device fingerprints is exactly what a person gains
/// from knowing.
///
/// Three rules govern this class, and they are the reason it exists rather than a bare
/// JSON string being handed to the channel:
///
/// * **Validate before writing.** [save] refuses an entry that [load] would refuse, so
///   the slot cannot be made unreadable by the app that writes it.
/// * **Fail closed on read.** A document that does not decode, an entry that is not a
///   peer, a pin whose signature does not verify, an observed key that does not
///   continue the pinned chain — each is a [G2dPeerStorageException], never an empty
///   list and never a repaired record. Returning an empty list would be
///   indistinguishable from "no peers yet" and the next write would silently replace
///   data the app could not read.
/// * **Never invent trust.** Nothing here sets a state. A reloaded entry carries the
///   state that was written, and a pin only counts as trusted through
///   [G2dIdentityBindingRecord.acceptsExactly], which is a structural check, not a
///   promotion.
class G2dKeystorePeerBindingStore implements G2dPeerBindingStore {
  G2dKeystorePeerBindingStore({required this.channel});

  final G2dIdentityChannel channel;

  /// Version of the stored document, independent of the binding and record versions.
  static const int storageVersion = 1;

  @override
  String get storeKind => 'keystore';

  @override
  bool get isPersistent => true;

  @override
  Future<List<G2dPeerEntry>> load() async {
    final String? payload = await _readPayload();
    if (payload == null) {
      return const <G2dPeerEntry>[];
    }

    final List<G2dPeerEntry> peers = _decodeOrThrow(payload);
    for (final G2dPeerEntry peer in peers) {
      await _requireBelievable(peer);
    }
    return List<G2dPeerEntry>.unmodifiable(peers);
  }

  @override
  Future<void> save(List<G2dPeerEntry> peers) async {
    // Validate before writing. A store whose own output it cannot read is worse than
    // one that refuses to write: the damage would only surface on the next load, after
    // the previous readable generation had been rolled over.
    final Set<String> seen = <String>{};
    for (final G2dPeerEntry peer in peers) {
      if (!seen.add(peer.identityFingerprint)) {
        throw const G2dPeerStorageException(
          'two peers cannot share one identity fingerprint',
        );
      }
      await _requireBelievable(peer);
    }
    try {
      await channel.savePeers(
        jsonEncode(<String, Object?>{
          'version': storageVersion,
          'peers': <Object?>[for (final G2dPeerEntry peer in peers) peer.toMap()],
        }),
      );
    } catch (_) {
      throw const G2dPeerStorageException('the peer records could not be written');
    }
  }

  Future<String?> _readPayload() async {
    try {
      return await channel.loadPeers();
    } catch (_) {
      // Missing key, failed tag, unreadable file, unregistered channel: all of it is
      // "the bytes are not available to this build", and none of it is permission to
      // delete or recreate anything.
      throw const G2dPeerStorageException('the peer storage is unavailable');
    }
  }

  /// [load]'s read path: decode, and report every refusal as this class's own failure
  /// with fixed text. A syntax error and a well-formed document holding an unreadable
  /// binding are different bugs, and they keep different messages.
  static List<G2dPeerEntry> _decodeOrThrow(String payload) {
    try {
      return _decodeDocument(payload);
    } on G2dKeyBindingFormatException {
      throw const G2dPeerStorageException('a stored peer binding is not a valid binding');
    } on FormatException {
      throw const G2dPeerStorageException('the stored peer records could not be read');
    }
  }

  /// Decodes the document into entries. Shape and types only; [load] then checks that
  /// each entry is *believable*, which needs hash and signature work.
  static List<G2dPeerEntry> _decodeDocument(String payload) {
    final Object? decoded = jsonDecode(payload);
    if (decoded is! Map) {
      throw const FormatException('the peer document is not a map');
    }
    if (decoded['version'] != storageVersion) {
      throw const FormatException('the peer document version is not supported');
    }
    final Object? entries = decoded['peers'];
    if (entries is! List) {
      throw const FormatException('the peer document holds no peer list');
    }
    final List<G2dPeerEntry> peers = <G2dPeerEntry>[];
    final Set<String> seen = <String>{};
    for (final Object? raw in entries) {
      final G2dPeerEntry entry = G2dPeerEntry.fromMap(raw);
      if (!seen.add(entry.identityFingerprint)) {
        throw const FormatException('the peer document names the same identity twice');
      }
      peers.add(entry);
    }
    return peers;
  }

  /// Checks that [entry] is internally consistent and signed.
  ///
  /// These are not trust decisions — nothing here promotes or demotes a state. They
  /// answer one question: *is this entry the peer it says it is?* An entry that fails
  /// any check is refused rather than loaded, because a loaded one would be a pin, a
  /// history or an acceptance attached to keys the document does not actually name.
  ///
  /// The record's `exchangeFingerprint` must name the key the entry is presenting —
  /// the pin, or the observed binding while a change waits. That is what stops a
  /// document from claiming an acceptance for one exchange key while pinning another:
  /// [G2dPeerEntry.isTrusted] trusts a record whose state is `acceptedByUser`, and a
  /// stored record must therefore describe the keys it is trusted for.
  ///
  /// A rejected entry — [G2dPeerEntry.isRejected], which covers both a record carrying the
  /// explicit decision and an older one whose only trace is
  /// [G2dIdentityVerificationState.bindingInvalid] — is exempt: rejecting a change keeps
  /// the old pin and keeps naming the refused key, so the refusal is not rewritten out of
  /// the record. Neither shape carries any trust, so nothing is gained by forcing the two
  /// back together.
  static Future<void> _requireBelievable(G2dPeerEntry entry) async {
    final String fingerprint = await G2dIdentityKeyProvider.fingerprintOfPublicKey(
      entry.binding.ed25519PublicKey,
    );
    if (fingerprint != entry.identityFingerprint) {
      throw const G2dPeerStorageException(
        'a stored peer binding does not belong to the identity it is filed under',
      );
    }
    if (!(await entry.binding.verify()).isValid) {
      throw const G2dPeerStorageException(
        'a stored peer binding is not signed by the key it names',
      );
    }
    if (!entry.isRejected) {
      final String described = entry.observedBinding == null
          ? await entry.binding.exchangeKeyFingerprint()
          : await entry.observedBinding!.exchangeKeyFingerprint();
      if (described != entry.record.exchangeFingerprint) {
        throw const G2dPeerStorageException(
          'a stored peer record does not describe the binding it pins',
        );
      }
    }

    final G2dKeyBinding? observed = entry.observedBinding;
    if (observed == null) {
      return;
    }
    // An observed binding exists only while a change is waiting for a person. Any other
    // state holding one is a document this class will not interpret.
    if (entry.state != G2dIdentityVerificationState.identityChanged) {
      throw const G2dPeerStorageException(
        'a stored peer record holds an observed binding but no pending change',
      );
    }
    if (!(await observed.verify()).isValid) {
      throw const G2dPeerStorageException(
        'a stored observed binding is not signed by the key it names',
      );
    }
    if (!(await observed.continuesFrom(entry.binding))) {
      throw const G2dPeerStorageException(
        'a stored observed binding does not continue the pinned chain',
      );
    }
  }
}
