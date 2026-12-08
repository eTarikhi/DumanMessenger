import 'binding_trust.dart';
import 'identity_key_provider.dart';
import 'identity_models.dart';
import 'key_binding.dart';

/// What an import attempt concluded. Every value is a state the UI can name.
enum G2dPeerImportStatus {
  /// A new peer, stored as verified-but-untrusted.
  imported,

  /// The same peer with the same exchange key: nothing was written.
  duplicate,

  /// The same identity announced a new exchange key. Recorded as observed; the pin
  /// is untouched and nothing is trusted until a person decides.
  identityChanged,

  /// Not a binding at all.
  rejectedMalformed,

  /// A structurally valid binding whose signature does not verify.
  rejectedSignature,

  /// A different exchange key that does not continue the pinned rotation chain.
  /// Refused and not written: a valid signature over a broken chain is a substitution.
  rejectedSubstitution,

  /// A binding for a peer this device has already rejected.
  ///
  /// Nothing was written. A rejection is terminal here: an import — even a genuine,
  /// correctly chained rotation — cannot reopen the peer for review, so a refusal cannot
  /// be undone by pasting text.
  peerPreviouslyRejected,

  /// The peer store could not be read or written.
  rejectedStorage,
}

class G2dPeerImportResult {
  const G2dPeerImportResult({required this.status, this.entry, this.reason});

  final G2dPeerImportStatus status;
  final G2dPeerEntry? entry;
  final String? reason;

  bool get isStored =>
      status == G2dPeerImportStatus.imported ||
      status == G2dPeerImportStatus.identityChanged;
}

/// One peer as this device records it: the pinned binding, the trust record, and any
/// observed binding that has not replaced the pin.
class G2dPeerEntry {
  G2dPeerEntry({
    required this.identityFingerprint,
    required this.binding,
    required this.record,
    this.observedBinding,
  }) {
    if (!G2dIdentityRecord.isValidFingerprint(identityFingerprint)) {
      throw const FormatException('Invalid peer identity fingerprint.');
    }
    if (record.identityFingerprint != identityFingerprint) {
      throw const FormatException('The trust record belongs to another identity.');
    }
    if (record.state == G2dIdentityVerificationState.identityChanged &&
        observedBinding == null) {
      throw const FormatException('A changed identity needs the observed binding.');
    }
  }

  final String identityFingerprint;
  final G2dKeyBinding binding;
  final G2dIdentityBindingRecord record;
  final G2dKeyBinding? observedBinding;

  G2dIdentityVerificationState get state => record.state;
  bool get isTrusted => record.acceptsExactly(
        identity: identityFingerprint,
        exchange: record.exchangeFingerprint,
      );

  /// True when this device has refused this peer and nothing may reopen it.
  ///
  /// Two clauses, both deliberate:
  ///
  /// * [G2dIdentityBindingRecord.isUserRejected] names the refusal a record now carries
  ///   explicitly, so the answer still holds if
  ///   [G2dIdentityVerificationState.bindingInvalid] ever gains another producer.
  /// * `state == bindingInvalid` covers the records written before that field existed.
  ///   Such a record cannot say why it is invalid, and in this store its only historical
  ///   producer was [G2dPeerBindingRepository.reject], so the conservative reading — a
  ///   refusal — is the one that cannot silently reopen a peer. It is also what makes the
  ///   rejected-entry exemption in the peer store keep reading those documents.
  ///
  /// This is the single predicate for "may not be imported, trusted or rejected again".
  bool get isRejected =>
      state == G2dIdentityVerificationState.bindingInvalid ||
      record.isUserRejected;

  G2dPeerEntry _with({
    required G2dIdentityBindingRecord record,
    G2dKeyBinding? binding,
    G2dKeyBinding? observedBinding,
    bool clearObserved = false,
  }) =>
      G2dPeerEntry(
        identityFingerprint: identityFingerprint,
        binding: binding ?? this.binding,
        record: record,
        observedBinding: clearObserved ? null : (observedBinding ?? this.observedBinding),
      );

  Map<String, Object?> toMap() => <String, Object?>{
        'identityFingerprint': identityFingerprint,
        'binding': binding.toBase64Url(),
        'record': record.toMap(),
        if (observedBinding != null) 'observedBinding': observedBinding!.toBase64Url(),
      };

  static G2dPeerEntry fromMap(Object? value) {
    if (value is! Map) {
      throw const FormatException('A peer entry must be a map.');
    }
    final Object? fingerprint = value['identityFingerprint'];
    final Object? binding = value['binding'];
    final Object? observed = value['observedBinding'];
    if (fingerprint is! String || binding is! String) {
      throw const FormatException('A peer entry needs a fingerprint and a binding.');
    }
    // Decode to a typed value *before* parsing: the parser takes a String, and storage
    // hands back an Object. Coercion here would turn 42 into "42" and let a damaged
    // record reach the binding reader as if it were text.
    final String? observedText = _optionalText(observed, 'observedBinding');
    return G2dPeerEntry(
      identityFingerprint: fingerprint,
      binding: G2dKeyBinding.fromBase64Url(binding),
      record: G2dIdentityBindingRecord.fromMap(value['record']),
      observedBinding:
          observedText == null ? null : G2dKeyBinding.fromBase64Url(observedText),
    );
  }

  /// Storage boundary: `null` stays `null`, text stays text, and everything else — a
  /// number, a list, a map — is a [FormatException] rather than something a parser is
  /// asked to interpret.
  static String? _optionalText(Object? value, String label) {
    if (value == null) {
      return null;
    }
    if (value is! String) {
      throw FormatException('A stored $label must be text.');
    }
    return value;
  }

  /// Never prints fingerprints or keys: a peer entry can reach a log.
  @override
  String toString() => 'G2dPeerEntry(${state.name})';
}

/// Where imported peers live. One entry per identity fingerprint.
abstract interface class G2dPeerBindingStore {
  String get storeKind;

  bool get isPersistent;

  Future<List<G2dPeerEntry>> load();

  Future<void> save(List<G2dPeerEntry> peers);
}

class G2dInMemoryPeerBindingStore implements G2dPeerBindingStore {
  G2dInMemoryPeerBindingStore({List<G2dPeerEntry>? initial})
      : _peers = <G2dPeerEntry>[...?initial];

  List<G2dPeerEntry> _peers;

  @override
  String get storeKind => 'memory';

  @override
  bool get isPersistent => false;

  @override
  Future<List<G2dPeerEntry>> load() async => List<G2dPeerEntry>.unmodifiable(_peers);

  @override
  Future<void> save(List<G2dPeerEntry> peers) async {
    _peers = <G2dPeerEntry>[...peers];
  }
}

/// Imports peer bindings and owns the trust transitions over them.
///
/// A valid self-signature proves only that one private key signed one statement about
/// two public keys. It says nothing about who operates them, so nothing here is trusted
/// on import: a new peer lands in [G2dIdentityVerificationState.bindingVerified] and a
/// person must move it further.
///
/// Rejection is terminal in this layer. [reject] records a refusal, and every later
/// import for that peer is answered with [G2dPeerImportStatus.peerPreviouslyRejected]
/// and no write — otherwise anyone able to paste the peer's next binding could quietly
/// turn a refusal back into a pending decision. There is deliberately no un-reject here;
/// reconsidering a peer would be a separate, explicit workflow.
///
/// A refusal is stored as [G2dIdentityVerificationState.bindingInvalid] **plus**
/// [G2dIdentityBindingRecord.decisionUserRejected] in the record's `decision` field, both
/// written by [reject] in one save. The state keeps its old meaning for the records that
/// predate that field: inside a *peer* record its only producer has been [reject] —
/// [importBinding] refuses an unverified binding instead of storing it, and the peer
/// store requires the pinned binding of every record to verify before it loads — so a
/// bare `bindingInvalid` peer record is still read as a refusal. [G2dPeerEntry.isRejected]
/// is the one place that decision is made, and it answers yes for both shapes.
class G2dPeerBindingRepository {
  G2dPeerBindingRepository({required this.store, int Function()? nowMillis})
      : _nowMillis = nowMillis ?? _systemMillis;

  final G2dPeerBindingStore store;
  final int Function() _nowMillis;

  Future<List<G2dPeerEntry>> list() => store.load();

  Future<G2dPeerEntry?> find(String identityFingerprint) async {
    for (final G2dPeerEntry entry in await store.load()) {
      if (entry.identityFingerprint == identityFingerprint) {
        return entry;
      }
    }
    return null;
  }

  /// Decodes, verifies and stores [text] as a Base64URL binding.
  ///
  /// Never throws for bad input: every refusal is a status, because the caller is a text
  /// field and a shrug is not an answer.
  Future<G2dPeerImportResult> importBinding(String text) async {
    final String trimmed = text.trim();
    if (trimmed.isEmpty) {
      return const G2dPeerImportResult(
        status: G2dPeerImportStatus.rejectedMalformed,
        reason: 'the binding text is empty',
      );
    }
    final G2dKeyBinding binding;
    try {
      binding = G2dKeyBinding.fromBase64Url(trimmed);
    } on G2dKeyBindingFormatException catch (error) {
      return G2dPeerImportResult(
        status: G2dPeerImportStatus.rejectedMalformed,
        reason: error.message,
      );
    }
    if (!(await binding.verify()).isValid) {
      return const G2dPeerImportResult(
        status: G2dPeerImportStatus.rejectedSignature,
        reason: 'the binding is not signed by the identity key it names',
      );
    }
    final String identityFingerprint =
        await G2dIdentityKeyProvider.fingerprintOfPublicKey(binding.ed25519PublicKey);
    final String exchangeFingerprint = await binding.exchangeKeyFingerprint();

    final List<G2dPeerEntry> peers;
    try {
      peers = List<G2dPeerEntry>.of(await store.load());
    } catch (error) {
      return G2dPeerImportResult(
        status: G2dPeerImportStatus.rejectedStorage,
        reason: error.toString(),
      );
    }
    final int index = peers.indexWhere(
      (G2dPeerEntry entry) => entry.identityFingerprint == identityFingerprint,
    );

    if (index < 0) {
      // First contact: verified, untrusted, and stored that way.
      final G2dPeerEntry entry = G2dPeerEntry(
        identityFingerprint: identityFingerprint,
        binding: binding,
        record: G2dIdentityBindingRecord(
          identityFingerprint: identityFingerprint,
          exchangeFingerprint: exchangeFingerprint,
          // The state the signature earns, and the only one it earns. The record's
          // default is `unverified`, meaning "nobody has checked anything"; this caller
          // has just verified the signature, so leaving the default would both understate
          // what happened and make `trust()` unreachable, since it accepts only a
          // verified record. Note what it is *not*: `acceptedByUser` would require an
          // acceptance time and a user reason, and no user has decided anything here.
          state: G2dIdentityVerificationState.bindingVerified,
          stateChangedAtMillis: _nowMillis(),
          reason: 'binding_verified',
        ),
      );
      peers.add(entry);
      try {
        await store.save(peers);
      } catch (error) {
        return G2dPeerImportResult(
          status: G2dPeerImportStatus.rejectedStorage,
          reason: error.toString(),
        );
      }
      return G2dPeerImportResult(
        status: G2dPeerImportStatus.imported,
        entry: entry,
      );
    }

    final G2dPeerEntry existing = peers[index];
    if (existing.isRejected) {
      // Terminal: no write, no state change, and the same binding is not "a duplicate"
      // either — it is a peer this device already refused once, whether the record says
      // so with a decision or predates the field and carried only the state.
      return G2dPeerImportResult(
        status: G2dPeerImportStatus.peerPreviouslyRejected,
        entry: existing,
        reason: 'this peer was rejected on this device',
      );
    }
    final String pinnedExchange = await existing.binding.exchangeKeyFingerprint();
    if (pinnedExchange == exchangeFingerprint) {
      return G2dPeerImportResult(
        status: G2dPeerImportStatus.duplicate,
        entry: existing,
      );
    }

    // A different exchange key. It may only be treated as a rotation if it continues the
    // pinned chain; otherwise it is a valid signature over a substitution attempt.
    final bool continues = await binding.continuesFrom(existing.binding);
    if (!continues) {
      return const G2dPeerImportResult(
        status: G2dPeerImportStatus.rejectedSubstitution,
        reason: 'the new exchange key does not continue the pinned binding',
      );
    }
    final G2dPeerEntry changed = existing._with(
      binding: existing.binding, // the pin is preserved, not replaced
      observedBinding: binding,
      record: G2dIdentityBindingRecord(
        identityFingerprint: identityFingerprint,
        exchangeFingerprint: exchangeFingerprint,
        state: G2dIdentityVerificationState.identityChanged,
        previousIdentityFingerprint: existing.record.previousIdentityFingerprint,
        stateChangedAtMillis: _nowMillis(),
        reason: 'identity_changed',
      ),
    );
    peers[index] = changed;
    try {
      await store.save(peers);
    } catch (error) {
      return G2dPeerImportResult(
        status: G2dPeerImportStatus.rejectedStorage,
        reason: error.toString(),
      );
    }
    return G2dPeerImportResult(
      status: G2dPeerImportStatus.identityChanged,
      entry: changed,
    );
  }

  /// The user compared this peer's fingerprint out of band and accepts it.
  Future<G2dPeerEntry> trust(String identityFingerprint) async {
    final (List<G2dPeerEntry> peers, int index) = await _require(identityFingerprint);
    final G2dPeerEntry entry = peers[index];
    if (entry.isRejected) {
      // Named before the state check so the refusal is the stated reason, and so a
      // rejected record is refused even if it somehow arrives in another state.
      throw const G2dBindingStateError('cannot trust a peer rejected on this device');
    }
    if (entry.state != G2dIdentityVerificationState.bindingVerified) {
      throw G2dBindingStateError('cannot trust a peer in state ${entry.state.name}');
    }
    final G2dPeerEntry trusted = entry._with(record: entry.record.accept(atMillis: _nowMillis()));
    peers[index] = trusted;
    await store.save(peers);
    return trusted;
  }

  /// The user re-checked a changed exchange key and accepts the new one.
  ///
  /// The only path that replaces a pin, and it keeps the displaced identity fingerprint.
  Future<G2dPeerEntry> trustChangedIdentity(String identityFingerprint) async {
    final (List<G2dPeerEntry> peers, int index) = await _require(identityFingerprint);
    final G2dPeerEntry entry = peers[index];
    if (entry.state != G2dIdentityVerificationState.identityChanged) {
      throw G2dBindingStateError('no pending identity change for this peer');
    }
    final G2dKeyBinding observed = entry.observedBinding!;
    if (!(await observed.verify()).isValid ||
        !(await observed.continuesFrom(entry.binding))) {
      throw const G2dBindingStateError('the observed binding is not a valid rotation');
    }
    final G2dPeerEntry promoted = G2dPeerEntry(
      identityFingerprint: entry.identityFingerprint,
      binding: observed,
      record: entry.record.acceptChangedIdentity(atMillis: _nowMillis()),
    );
    peers[index] = promoted;
    await store.save(peers);
    return promoted;
  }

  /// The user refuses this peer. The pin is kept as evidence; nothing is deleted.
  Future<G2dPeerEntry> reject(String identityFingerprint) async {
    final (List<G2dPeerEntry> peers, int index) = await _require(identityFingerprint);
    final G2dPeerEntry entry = peers[index];
    if (entry.isRejected) {
      // Already rejected. Re-writing would move the recorded time of a decision that has
      // not changed, and would be a storage write with nothing to say. In the legacy case
      // it would also backfill a decision the stored record was never written with, which
      // is a migration, not a decision — the record stays as it is and keeps refusing.
      return entry;
    }
    final G2dPeerEntry rejected = entry._with(
      record: G2dIdentityBindingRecord(
        identityFingerprint: entry.identityFingerprint,
        exchangeFingerprint: entry.record.exchangeFingerprint,
        state: G2dIdentityVerificationState.bindingInvalid,
        previousIdentityFingerprint: entry.record.identityFingerprint,
        stateChangedAtMillis: _nowMillis(),
        reason: 'rejected_by_user',
        // The whole point of the field: this state was reached by a person's refusal on
        // this device, and the record now says so. Written in the same save as the state,
        // so there is no instant in which one exists without the other.
        decision: G2dIdentityBindingRecord.decisionUserRejected,
      ),
      clearObserved: true,
    );
    peers[index] = rejected;
    await store.save(peers);
    return rejected;
  }

  Future<(List<G2dPeerEntry>, int)> _require(String identityFingerprint) async {
    final List<G2dPeerEntry> peers = List<G2dPeerEntry>.of(await store.load());
    final int index = peers.indexWhere(
      (G2dPeerEntry entry) => entry.identityFingerprint == identityFingerprint,
    );
    if (index < 0) {
      throw const G2dBindingStateError('unknown peer');
    }
    return (peers, index);
  }

  static int _systemMillis() => DateTime.now().millisecondsSinceEpoch;
}
