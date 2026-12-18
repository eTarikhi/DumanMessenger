import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../identity/binding_trust.dart';
import '../identity/identity_models.dart';
import '../identity/key_binding.dart';
import '../identity/peer_binding_repository.dart';
import '../identity/peer_binding_store.dart';
import '../widgets/app_page_body.dart';
import '../widgets/foundation_notice.dart';

/// The abbreviation this screen shows for a peer fingerprint.
///
/// Eight hex characters at each end are enough to tell two peers apart on a list and are
/// **not** the value a person compares out of band: the full fingerprint is what the
/// comparison ceremony uses, and this screen deliberately has no way to copy one.
String formatPeerFingerprintForDisplay(String fingerprint) {
  if (fingerprint.length != 64) {
    // Every stored fingerprint is validated before it is stored, so this is a state the
    // screen should never see. A dash is still better than throwing inside a build.
    return '—';
  }
  return '${fingerprint.substring(0, 8)}…${fingerprint.substring(56)}';
}

/// Peer bindings: import, look at, and decide about.
///
/// What this screen can honestly offer is small. A pasted binding is a statement the
/// other device signed about its own two public keys; checking it proves only that the
/// two keys belong together. It does not prove who sent the text, and there is no
/// transport, no session and no encrypted conversation behind any of it. So the screen
/// never says a peer was "authenticated", and importing never trusts anything: the
/// person has to ask for that, and the only state that counts as trust is the one an
/// explicit tap produced.
class PeerBindingsScreen extends StatefulWidget {
  const PeerBindingsScreen({super.key, this.repository});

  /// The application's peer repository, created in `main` over the encrypted peer slot.
  ///
  /// Optional so tests can inject their own store; a screen built without one keeps its
  /// peers in memory for its own lifetime and says so.
  final G2dPeerBindingRepository? repository;

  @override
  State<PeerBindingsScreen> createState() => _PeerBindingsScreenState();
}

class _PeerBindingsScreenState extends State<PeerBindingsScreen> {
  late final G2dPeerBindingRepository _repository;
  final TextEditingController _controller = TextEditingController();

  List<G2dPeerEntry>? _peers;
  String? _loadError;
  bool _busy = false;

  /// Peers whose full fingerprint the person has asked to see. Keyed by fingerprint, so a
  /// list reload does not silently reveal anything that was hidden before.
  final Set<String> _revealed = <String>{};

  /// Exchange-key fingerprints of the *observed* (newly announced, not yet accepted) binding,
  /// for peers in an identity-changed state, keyed by identity fingerprint. Derived from the
  /// transient observed binding so the card can show it distinctly from the recorded key. It
  /// is never labelled accepted/verified/trusted/active, and is simply absent when there is no
  /// observed binding or the fingerprint cannot be derived.
  Map<String, String> _observedExchange = const <String, String>{};

  /// Exchange-key fingerprints of each peer's PINNED binding, keyed by identity fingerprint.
  /// Derived from [G2dPeerEntry.binding] (not the record, whose stored exchange fingerprint
  /// tracks the observed key during an identity change) so the "recorded" value always names
  /// the key this device actually pins.
  Map<String, String> _pinnedExchange = const <String, String>{};

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ??
        G2dPeerBindingRepository(store: G2dInMemoryPeerBindingStore());
    unawaited(_load());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final List<G2dPeerEntry> loaded = await _repository.list();
      // Derive the pinned binding's exchange fingerprint for every peer, and the observed
      // binding's for identity-changed peers, so the card can name recorded vs observed keys
      // distinctly. A fingerprint we cannot derive is left absent (never guessed).
      final Map<String, String> pinned = <String, String>{};
      final Map<String, String> observed = <String, String>{};
      for (final G2dPeerEntry entry in loaded) {
        try {
          pinned[entry.identityFingerprint] =
              await entry.binding.exchangeKeyFingerprint();
        } catch (_) {
          // Skip — the exchange section will fall back to the record value for this peer.
        }
        final G2dKeyBinding? observedBinding = entry.observedBinding;
        if (observedBinding != null) {
          try {
            observed[entry.identityFingerprint] =
                await observedBinding.exchangeKeyFingerprint();
          } catch (_) {
            // Skip — the observed section will simply not render for this peer.
          }
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _peers = loaded;
        _pinnedExchange = pinned;
        _observedExchange = observed;
        _loadError = null;
      });
    } on G2dPeerStorageException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _peers = null;
        _loadError = error.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _peers = null;
        _loadError = 'the peer records could not be read';
      });
    }
  }

  Future<void> _import() async {
    if (_busy) {
      return;
    }
    // Nothing to import is not the same as text that failed to parse, and saying so is
    // the difference between a person knowing what happened and guessing. Checked before
    // the repository is touched at all: an empty submit is not a storage event.
    if (_controller.text.trim().isEmpty) {
      _say('Paste a binding first. Nothing was imported.');
      return;
    }
    setState(() => _busy = true);

    G2dPeerImportResult? result;
    try {
      result = await _repository.importBinding(_controller.text);
    } catch (_) {
      // The repository turns every refusal into a status; an escaping error would mean
      // it failed in a way it did not describe, and this screen still must not claim a
      // write happened.
      result = null;
    }
    await _load();
    if (!mounted) {
      return;
    }
    setState(() => _busy = false);
    if (result == null) {
      _say('Nothing was imported.');
      return;
    }
    // The field keeps whatever was imported. Clearing it made the next Import tap submit
    // an empty string, which then read as a malformed binding — and after a rejection the
    // same text is exactly what a person wants to re-submit, because the repository is the
    // thing that answers "already rejected".
    _say(_messageFor(result.status));
  }

  Future<void> _decide(
    Future<G2dPeerEntry> Function() action,
    String success,
  ) async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);

    String message;
    try {
      await action();
      message = success;
    } on G2dBindingStateError {
      // The repository refuses transitions that are not allowed from the current state.
      // Its message names the state, which is true but reads like a log line; the
      // sentence below is what a person needs.
      message = 'That decision is not available for this peer right now.';
    } on G2dPeerStorageException catch (error) {
      message = error.message;
    } catch (_) {
      message = 'Nothing was changed.';
    }

    await _load();
    if (!mounted) {
      return;
    }
    setState(() => _busy = false);
    _say(message);
  }

  void _toggleReveal(String fingerprint) {
    setState(() {
      if (!_revealed.remove(fingerprint)) {
        _revealed.add(fingerprint);
      }
    });
  }

  /// Copies the **full** fingerprint, and only on request.
  ///
  /// A fingerprint is public material — it is the value a person compares out of band —
  /// and it is the only peer value that ever reaches the clipboard. No key, no signature
  /// and no binding text does.
  Future<void> _copyFingerprint(String fingerprint) async {
    await Clipboard.setData(ClipboardData(text: fingerprint));
    if (!mounted) {
      return;
    }
    _say('Public fingerprint copied.');
  }

  Future<void> _reject(G2dPeerEntry entry) async {
    final bool confirmed = await _confirm(
      title: 'Reject this peer?',
      explanation: 'This device will treat the peer as rejected, and the pinned '
          'fingerprint is kept as evidence. Rejection cannot be undone on this screen.',
      fingerprint: entry.identityFingerprint,
      confirmLabel: 'Reject',
    );
    if (!confirmed || !mounted) {
      return;
    }
    await _decide(
      () => _repository.reject(entry.identityFingerprint),
      'Peer rejected. The pinned fingerprint is kept as evidence.',
    );
  }

  Future<void> _trustChanged(G2dPeerEntry entry) async {
    final bool confirmed = await _confirm(
      title: 'Trust this changed identity?',
      explanation: 'The pinned fingerprint will be replaced by the changed one. The '
          'displaced fingerprint stays in the record.',
      fingerprint: entry.identityFingerprint,
      confirmLabel: 'Trust changed identity',
    );
    if (!confirmed || !mounted) {
      return;
    }
    await _decide(
      () => _repository.trustChangedIdentity(entry.identityFingerprint),
      'Changed key accepted. The displaced fingerprint is kept in the record.',
    );
  }

  /// Asks before an action that cannot be undone on this screen, showing the full
  /// fingerprint the decision is about. A dismissed dialog is `false`, and the caller then
  /// does nothing at all — no repository call, no write.
  Future<bool> _confirm({
    required String title,
    required String explanation,
    required String fingerprint,
    required String confirmLabel,
  }) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(explanation),
            const SizedBox(height: 12),
            SelectableText(
              G2dIdentityRecord.formatFingerprintForDisplay(fingerprint),
              key: const Key('peer-dialog-fingerprint'),
              style: Theme.of(dialogContext).textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    letterSpacing: 0.4,
                  ),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('peer-dialog-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('peer-dialog-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  /// What this record means, said without overclaiming.
  ///
  /// Two sentences, because there are two record shapes and they do not make the same
  /// claim:
  ///
  /// * A record that carries [G2dIdentityBindingRecord.decisionUserRejected] says a
  ///   person refused this peer here, and it says exactly that.
  /// * A record that is only [G2dIdentityVerificationState.bindingInvalid] — every record
  ///   written before the decision field existed — cannot say which history produced it,
  ///   so it gets a neutral sentence: unusable and untrusted, pin kept, no claim about
  ///   who decided what. Attributing a refusal to a person who may never have made one
  ///   would be the screen inventing evidence.
  ///
  /// Both are refused by the repository ([G2dPeerEntry.isRejected]) and neither shows a
  /// Reject button, so the wording is the only difference the two shapes get.
  static String _stateText(G2dPeerEntry entry) {
    if (entry.record.isUserRejected) {
      return 'Rejected on this device — not trusted. The pinned fingerprint is kept '
          'as evidence.';
    }
    if (entry.state == G2dIdentityVerificationState.bindingInvalid) {
      return 'This record cannot be used and is not trusted. Its pinned fingerprint is '
          'kept.';
    }
    return entry.state.label;
  }

  /// The time this device recorded for the current state.
  ///
  /// It is the device's own clock, which can be wrong or can be changed, so the text says
  /// so and no decision depends on it.
  static String _recordedTimeText(G2dPeerEntry entry) {
    final int? millis =
        entry.record.acceptedAtMillis ?? entry.record.stateChangedAtMillis;
    if (millis == null) {
      return 'not recorded';
    }
    final DateTime time = DateTime.fromMillisecondsSinceEpoch(millis);
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)} (device clock)';
  }

  void _say(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// One fixed sentence per outcome. Never the reason string: those come from parsers,
  /// and a parser message belongs in a test, not in front of a person.
  static String _messageFor(G2dPeerImportStatus status) {
    switch (status) {
      case G2dPeerImportStatus.imported:
        return 'Binding imported: the signature verifies. It is not trusted.';
      case G2dPeerImportStatus.duplicate:
        return 'That binding is already stored. Nothing changed.';
      case G2dPeerImportStatus.identityChanged:
        return 'This peer announced a new exchange key. The pinned key is unchanged '
            'until you decide.';
      case G2dPeerImportStatus.rejectedMalformed:
        return 'That text is not a binding. Nothing was stored.';
      case G2dPeerImportStatus.rejectedSignature:
        return 'The signature on that binding does not verify. Nothing was stored.';
      case G2dPeerImportStatus.rejectedSubstitution:
        return 'That key does not continue the pinned chain, so it was not stored.';
      case G2dPeerImportStatus.peerPreviouslyRejected:
        return 'This peer was rejected on this device. Nothing was imported.';
      case G2dPeerImportStatus.rejectedStorage:
        return 'Peer storage could not be read or written. Nothing was changed.';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Peer bindings')),
      body: AppPageBody(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const _NoticeCard(
              key: Key('peer-explain'),
              icon: Icons.help_outline,
              title: 'A binding is a claim, not an authentication',
              body: 'A pasted binding is a statement the other device signed about its '
                  'own two public keys. Importing it proves the keys belong together. '
                  'It does not prove who sent it, and this app has no transport, no '
                  'session and no encrypted conversation.',
            ),
            if (!_repository.store.isPersistent) ...<Widget>[
              const SizedBox(height: 12),
              const _NoticeCard(
                key: Key('peer-not-persistent'),
                icon: Icons.memory,
                title: 'These peers are kept for this session only',
                body: 'No encrypted peer slot is wired up in this build, so this list '
                    'is not written anywhere.',
              ),
            ],
            const SizedBox(height: 20),
            ..._buildBody(context),
            const SizedBox(height: 24),
            const FoundationNotice(),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildBody(BuildContext context) {
    if (_loadError != null) {
      return <Widget>[
        const _NoticeCard(
          key: Key('peer-load-error'),
          icon: Icons.error_outline,
          title: 'Peer records could not be read',
          body: 'Nothing has been changed or deleted. The stored records are still '
              'there; this screen will not start over on top of them.',
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: const Key('peer-retry'),
            onPressed: _busy ? null : () => unawaited(_load()),
            icon: const Icon(Icons.refresh),
            label: const Text('Try again'),
          ),
        ),
      ];
    }

    final List<G2dPeerEntry>? peers = _peers;
    if (peers == null) {
      return <Widget>[
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Text('Loading peer bindings…', key: Key('peer-loading')),
        ),
      ];
    }

    return <Widget>[
      _buildImport(context),
      const SizedBox(height: 24),
      Text(
        peers.isEmpty ? 'No peers yet' : '${peers.length} peer(s)',
        key: const Key('peer-count'),
        style: Theme.of(context).textTheme.titleMedium,
      ),
      const SizedBox(height: 8),
      if (peers.isEmpty)
        const Text(
          'Nothing has been imported on this device yet.',
          key: Key('peer-empty'),
        ),
      if (peers.isNotEmpty)
        for (int index = 0; index < peers.length; index++)
          _buildPeer(context, peers[index], index),
    ];
  }

  Widget _buildImport(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        TextField(
          key: const Key('peer-import-field'),
          controller: _controller,
          minLines: 1,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Pasted binding',
            helperText: 'Base64URL text. Nothing is sent anywhere.',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            key: const Key('peer-import-action'),
            onPressed: _busy ? null : () => unawaited(_import()),
            icon: const Icon(Icons.add_link),
            label: const Text('Import'),
          ),
        ),
      ],
    );
  }

  Widget _buildPeer(BuildContext context, G2dPeerEntry entry, int index) {
    final TextStyle? mono = Theme.of(context).textTheme.bodyMedium?.copyWith(
          fontFamily: 'monospace',
          letterSpacing: 0.4,
        );

    // The recorded value is the PINNED binding's exchange key (never the record's, which
    // tracks the observed key mid-change); the observed value exists only during an identity
    // change. Both fall back safely when a fingerprint could not be derived.
    final String recordedExchange = _pinnedExchange[entry.identityFingerprint] ??
        entry.record.exchangeFingerprint;
    final String? observedExchange = _observedExchange[entry.identityFingerprint];

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        key: Key('peer-card-$index'),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                'Peer fingerprint (short form)',
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: 6),
              Text(
                formatPeerFingerprintForDisplay(entry.identityFingerprint),
                key: Key('peer-fingerprint-$index'),
                semanticsLabel:
                    'Peer identity fingerprint: ${formatPeerFingerprintForDisplay(entry.identityFingerprint)}',
                style: mono,
              ),
              const SizedBox(height: 8),
              Text(
                entry.observedBinding != null
                    ? 'Recorded exchange key (short form)'
                    : 'Exchange key (short form)',
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: 6),
              Text(
                formatPeerFingerprintForDisplay(recordedExchange),
                key: Key('peer-exchange-$index'),
                semanticsLabel:
                    '${entry.observedBinding != null ? 'Recorded exchange key' : 'Exchange key'}: '
                    '${formatPeerFingerprintForDisplay(recordedExchange)}',
                style: mono,
              ),
              if (entry.observedBinding != null &&
                  observedExchange != null) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  'Observed exchange key (not accepted)',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                const SizedBox(height: 6),
                Text(
                  formatPeerFingerprintForDisplay(observedExchange),
                  key: Key('peer-observed-exchange-$index'),
                  semanticsLabel:
                      'Observed exchange key, not accepted: ${formatPeerFingerprintForDisplay(observedExchange)}',
                  style: mono,
                ),
              ],
              const SizedBox(height: 10),
              Text(
                _stateText(entry),
                key: Key('peer-state-$index'),
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              if (entry.observedBinding != null) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  'A different exchange key was announced. The pinned key below is '
                  'unchanged; accepting the change is the only thing that replaces it.',
                  key: Key('peer-change-note-$index'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: 10),
              Text(
                'Binding generation ${entry.binding.generation}',
                key: Key('peer-generation-$index'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 2),
              Text(
                'Recorded time: ${_recordedTimeText(entry)}',
                key: Key('peer-recorded-at-$index'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (entry.record.previousIdentityFingerprint != null) ...<Widget>[
                const SizedBox(height: 2),
                Text(
                  'Displaced identity fingerprint (as recorded): '
                  '${formatPeerFingerprintForDisplay(entry.record.previousIdentityFingerprint!)}',
                  key: Key('peer-previous-$index'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: 8),
              if (_revealed.contains(entry.identityFingerprint)) ...<Widget>[
                SelectableText(
                  G2dIdentityRecord.formatFingerprintForDisplay(
                      entry.identityFingerprint),
                  key: Key('peer-full-fingerprint-$index'),
                  semanticsLabel:
                      'Full peer identity fingerprint: ${G2dIdentityRecord.formatFingerprintForDisplay(entry.identityFingerprint)}',
                  style: mono,
                ),
                const SizedBox(height: 4),
                Text(
                  entry.observedBinding != null
                      ? 'Recorded exchange key fingerprint'
                      : 'Exchange key fingerprint',
                  key: Key('peer-full-exchange-label-$index'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                SelectableText(
                  G2dIdentityRecord.formatFingerprintForDisplay(recordedExchange),
                  key: Key('peer-full-exchange-$index'),
                  semanticsLabel:
                      'Recorded exchange key fingerprint: ${G2dIdentityRecord.formatFingerprintForDisplay(recordedExchange)}',
                  style: mono,
                ),
                if (entry.observedBinding != null &&
                    observedExchange != null) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    'Observed exchange key fingerprint (not accepted)',
                    key: Key('peer-full-observed-exchange-label-$index'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  SelectableText(
                    G2dIdentityRecord.formatFingerprintForDisplay(observedExchange),
                    key: Key('peer-full-observed-exchange-$index'),
                    semanticsLabel:
                        'Observed exchange key, not accepted: ${G2dIdentityRecord.formatFingerprintForDisplay(observedExchange)}',
                    style: mono,
                  ),
                ],
                const SizedBox(height: 4),
              ],
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: <Widget>[
                  TextButton.icon(
                    key: Key('peer-reveal-$index'),
                    onPressed: () => _toggleReveal(entry.identityFingerprint),
                    icon: Icon(
                      _revealed.contains(entry.identityFingerprint)
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                      size: 18,
                    ),
                    label: Text(
                      _revealed.contains(entry.identityFingerprint)
                          ? 'Hide full fingerprint'
                          : 'Show full fingerprint',
                    ),
                  ),
                  TextButton.icon(
                    key: Key('peer-copy-$index'),
                    onPressed: () =>
                        unawaited(_copyFingerprint(entry.identityFingerprint)),
                    icon: const Icon(Icons.copy_all_outlined, size: 18),
                    label: const Text('Copy fingerprint'),
                  ),
                  TextButton.icon(
                    key: Key('peer-copy-exchange-$index'),
                    onPressed: () =>
                        unawaited(_copyFingerprint(recordedExchange)),
                    icon: const Icon(Icons.copy_all_outlined, size: 18),
                    label: const Text('Copy exchange key'),
                  ),
                  if (entry.observedBinding != null && observedExchange != null)
                    TextButton.icon(
                      key: Key('peer-copy-observed-exchange-$index'),
                      onPressed: () =>
                          unawaited(_copyFingerprint(observedExchange)),
                      icon: const Icon(Icons.copy_all_outlined, size: 18),
                      label: const Text('Copy observed key'),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  if (entry.state == G2dIdentityVerificationState.bindingVerified)
                    OutlinedButton.icon(
                      key: Key('peer-trust-$index'),
                      onPressed: _busy
                          ? null
                          : () => unawaited(_decide(
                                () => _repository.trust(entry.identityFingerprint),
                                'Peer trusted. This device now accepts the pinned key.',
                              )),
                      icon: const Icon(Icons.verified_user_outlined, size: 18),
                      label: const Text('Trust'),
                    ),
                  if (entry.state == G2dIdentityVerificationState.identityChanged)
                    FilledButton.icon(
                      key: Key('peer-trust-changed-$index'),
                      onPressed: _busy ? null : () => unawaited(_trustChanged(entry)),
                      icon: const Icon(Icons.swap_horiz, size: 18),
                      label: const Text('Trust changed identity'),
                    ),
                  if (!entry.isRejected)
                    TextButton.icon(
                      key: Key('peer-reject-$index'),
                      onPressed: _busy ? null : () => unawaited(_reject(entry)),
                      icon: const Icon(Icons.block, size: 18),
                      label: const Text('Reject'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({
    super.key,
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Card(
      color: colors.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(icon, color: colors.onSurfaceVariant),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 4),
                  Text(body, style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
