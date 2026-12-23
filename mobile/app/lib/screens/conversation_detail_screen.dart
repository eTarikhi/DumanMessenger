import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../conversations/conversation.dart';
import '../conversations/conversation_repository.dart';
import '../messages/message.dart';
import '../messages/message_repository.dart';
import '../messaging/g2d_message_delivery.dart';
import '../widgets/localized_timestamp.dart';
// G2dMessageException is declared alongside the store contract; the composer
// distinguishes an expected storage/validation failure from a programming error,
// so the type has to be imported here rather than caught broadly.
import '../messages/message_store.dart';

/// One conversation, opened by its stable id.
///
/// What this screen does: loads the conversation from the store by id, shows its
/// title, lists the messages saved on this device, and lets the user write one and
/// save it locally.
///
/// When a [delivery] service is supplied, it additionally offers a send action that
/// persists the message first and then hands it to an unauthenticated, unencrypted
/// application transport, and it labels each message with its honest delivery state.
/// Without a [delivery] service (the current default wiring, and every existing test)
/// the screen is local-only exactly as before: it never claims a transport state.
class ConversationDetailScreen extends StatefulWidget {
  const ConversationDetailScreen({
    super.key,
    this.conversationId,
    this.conversationRepository,
    this.messageRepository,
    this.delivery,
  });

  /// The stable id the conversation was opened with. A missing value is rendered
  /// as a missing conversation, not repaired into a new one.
  final String? conversationId;

  final G2dConversationRepository? conversationRepository;
  final G2dMessageRepository? messageRepository;

  /// Optional application transport delivery service. Null means local-only.
  final G2dMessageDelivery? delivery;

  @override
  State<ConversationDetailScreen> createState() =>
      _ConversationDetailScreenState();
}

class _ConversationDetailScreenState extends State<ConversationDetailScreen> {
  final TextEditingController _composer = TextEditingController();

  G2dConversation? _conversation;
  List<G2dMessage>? _messages;
  String? _loadError;
  bool _busy = false;

  /// Keeps the conversation pinned to the newest message. [_firstLayoutDone] drives a forced
  /// jump to the bottom the first time messages render; afterwards the list only follows new
  /// content while the user is already near the bottom, so scrolling up into history is never
  /// yanked away by an async delivery-state refresh.
  final ScrollController _scrollController = ScrollController();
  bool _firstLayoutDone = false;

  /// Ids already rendered, so a genuine new arrival can be told apart from a delivery-state
  /// refresh of the same messages. Seeded without counting on the very first load.
  final Set<String> _seenMessageIds = <String>{};

  /// New messages that arrived while the user was scrolled up reading history; surfaced as a
  /// "new messages" pill and cleared when the user returns to the bottom.
  int _newMessageCount = 0;

  /// Set by a user-initiated send/save/retry so that action always follows to the newest
  /// message and is never counted as an "arrival while reading".
  bool _followRequested = false;

  /// Monotonic token identifying the most recent [_load()]. The message reads are not
  /// serialized, so two [_load()] calls (for example the initial load still awaiting its
  /// read when a delivery notification or a post-send reload starts another) can finish out
  /// of order. A load applies its snapshot, runs its scroll-follow callback and marks read
  /// only while it is still the newest one; a superseded load discards its result entirely
  /// instead of letting an older snapshot overwrite newer state. Bumped on every [_load()]
  /// entry and never reset, so it only ever grows within this State's lifetime.
  int _loadSeq = 0;

  bool get _isNearBottom {
    if (!_scrollController.hasClients) {
      return true;
    }
    final ScrollPosition position = _scrollController.position;
    return position.pixels >= position.maxScrollExtent - 120;
  }

  void _jumpToBottom() {
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
    }
  }

  // Returning to the bottom by scrolling dismisses the new-messages pill.
  void _onScroll() {
    if (_newMessageCount == 0) {
      return; // nothing was flagged as an unread arrival; nothing to settle
    }
    if (!_isNearBottom || !mounted) {
      return;
    }
    setState(() => _newMessageCount = 0);
    // Reaching the bottom means the user has now seen the newest message, so advance the read
    // watermark to it — the exact rule [_load] applies when a reload happens at the bottom
    // (markRead only when wasAtBottom). Without this, the pill clears (signalling "caught up")
    // while the conversation stays unread on the inbox until some later reload, a contradictory
    // signal. markRead is idempotent (never moves backwards, skips no-op writes).
    final G2dConversation? conversation = _conversation;
    final List<G2dMessage>? messages = _messages;
    final String? id = widget.conversationId;
    final G2dConversationRepository? conversations = widget.conversationRepository;
    if (conversation != null &&
        messages != null &&
        messages.isNotEmpty &&
        id != null &&
        conversations != null) {
      unawaited(conversations.markRead(id, messages.last.createdAtMillis));
    }
  }

  // Tapping the pill jumps to the newest message and clears the count.
  void _showLatest() {
    _jumpToBottom();
    if (_newMessageCount != 0 && mounted) {
      setState(() => _newMessageCount = 0);
    }
  }

  @override
  void initState() {
    super.initState();
    widget.delivery?.addListener(_onDeliveryChanged);
    _scrollController.addListener(_onScroll);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.delivery?.removeListener(_onDeliveryChanged);
    _scrollController.removeListener(_onScroll);
    _composer.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  // A delivery state change (accepted / acknowledged / failed) reloads the list so the
  // honest per-message label is current.
  void _onDeliveryChanged() {
    if (!mounted) return;
    unawaited(_load());
  }

  Future<void> _load() async {
    final int seq = ++_loadSeq;
    final String? id = widget.conversationId;
    final G2dConversationRepository? conversations =
        widget.conversationRepository;
    if (id == null || conversations == null || widget.messageRepository == null) {
      setState(() {
        _conversation = null;
        _messages = const <G2dMessage>[];
      });
      return;
    }
    try {
      final G2dConversation? conversation = await conversations.findById(id);
      final List<G2dMessage> messages =
          conversation == null
              ? const <G2dMessage>[]
              : await widget.messageRepository!.listFor(id);
      if (!mounted || seq != _loadSeq) {
        // Superseded by a newer load (or disposed): discard so an older snapshot cannot
        // overwrite current state, clobber the seen-id set, or consume the follow flag.
        return;
      }
      // Decide arrival handling from the position *before* the new content is laid out, so a
      // user who was following the bottom keeps following, and one reading history is not yanked.
      final bool wasAtBottom =
          !_firstLayoutDone || _followRequested || _isNearBottom;
      final Set<String> incoming =
          messages.map((G2dMessage m) => m.id).toSet();
      // A delivery-state refresh changes content but not ids, so it is never counted; the
      // initial load seeds the set without counting; only a genuinely new id while scrolled
      // up raises the indicator.
      final int arrivedWhileReading = _firstLayoutDone && !wasAtBottom
          ? incoming.difference(_seenMessageIds).length
          : 0;
      _seenMessageIds
        ..clear()
        ..addAll(incoming);
      _followRequested = false;

      setState(() {
        _conversation = conversation;
        _messages = messages;
        _loadError = null;
        if (arrivedWhileReading > 0) {
          _newMessageCount += arrivedWhileReading;
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || seq != _loadSeq) {
          return;
        }
        if (wasAtBottom) {
          _jumpToBottom();
        }
        _firstLayoutDone = true;
      });
      // Only a user who is actually at the bottom has seen the newest message; mark read to
      // it. A user scrolled up is not marked, so newer arrivals correctly stay unread.
      if (wasAtBottom && messages.isNotEmpty) {
        await conversations.markRead(id, messages.last.createdAtMillis);
      }
    } catch (error) {
      if (!mounted || seq != _loadSeq) {
        return;
      }
      // A refresh that fails AFTER a conversation is already shown must not blank the valid,
      // still-stored content the user is looking at (a transient store-read failure is not
      // "the conversation is gone"). Keep the current view, give honest non-destructive
      // feedback, and let a later successful load recover; the stored data is untouched. Only a
      // failure with nothing loaded yet (the initial load) falls through to the error state.
      if (_conversation != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not refresh this conversation. Showing the last loaded copy.'),
          ),
        );
        return;
      }
      setState(() {
        _conversation = null;
        _messages = const <G2dMessage>[];
        _loadError = error.toString();
      });
    }
  }

  /// Clears only the text that was actually submitted, so a message typed while an
  /// asynchronous save/send was still in flight is never silently discarded. If the field is
  /// unchanged it is emptied; if the user appended to it, only the submitted prefix is
  /// removed; if the user replaced it entirely, the current text is left untouched.
  void _clearSubmittedComposerText(String submitted) {
    final String current = _composer.text;
    if (current == submitted) {
      _composer.clear();
    } else if (current.startsWith(submitted)) {
      final String rest = current.substring(submitted.length);
      _composer.value = TextEditingValue(
        text: rest,
        selection: TextSelection.collapsed(offset: rest.length),
      );
    }
    // Otherwise the user replaced the text during the pending write: keep it, never discard.
  }

  Future<void> _saveMessage() async {
    final G2dConversation? conversation = _conversation;
    final G2dMessageRepository? messages = widget.messageRepository;
    if (conversation == null || messages == null || _busy) {
      return;
    }
    setState(() => _busy = true);
    // Snapshot the text being submitted so that anything the user types while the write is
    // in flight is not lost when the composer is cleared (see [_clearSubmittedComposerText]).
    final String submitted = _composer.text;
    String message;
    try {
      final G2dMessage saved = await messages.append(
        conversationId: conversation.id,
        body: submitted,
      );
      _clearSubmittedComposerText(submitted);
      _followRequested = true;
      await _load();
      message = saved.localStatus == G2dMessageLocalStatus.storedLocally
          ? 'Saved on this device.'
          : 'Message was not saved.';
    } on G2dMessageException catch (error) {
      message = error.message;
    } catch (error) {
      message = 'Message was not saved: $error';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// Persists the composed message and hands it to the application transport. The message
  /// is written to the encrypted store *before* any submission, so a failure here never
  /// loses it; the tile then reflects its honest delivery state. The transport is
  /// unauthenticated and unencrypted — this is not a secure or confirmed delivery.
  Future<void> _sendMessage() async {
    final G2dMessageDelivery? delivery = widget.delivery;
    if (delivery == null || _busy) return;
    setState(() => _busy = true);
    final String submitted = _composer.text;
    String message;
    try {
      await delivery.send(submitted);
      _clearSubmittedComposerText(submitted);
      _followRequested = true;
      await _load();
      message = 'Saved on this device and handed to the transport (unverified).';
    } on G2dMessageException catch (error) {
      message = error.message;
    } catch (error) {
      message = 'Message was not saved: $error';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  /// Whether a message may be manually retried: a failed message always can; a message stuck at
  /// pendingTransport / transportAccepted can only when it is NOT currently live in the delivery
  /// (i.e. abandoned by a screen close or link reset), so the UI never resets an active cycle's
  /// bounded attempt counter and never offers a redundant press on a record already advancing.
  static bool _isRetryable(G2dMessageDelivery delivery, G2dMessage message) {
    return switch (message.deliveryStatus) {
      G2dDeliveryStatus.failed => true,
      G2dDeliveryStatus.pendingTransport ||
      G2dDeliveryStatus.transportAccepted =>
        !delivery.isLive(message.id),
      G2dDeliveryStatus.none ||
      G2dDeliveryStatus.receivedRemotelyUnverified =>
        false,
    };
  }

  /// Re-submits an already-persisted message under its original id through the existing
  /// [G2dMessageDelivery.retry] path (bounded attempts, receiver-side dedup). Nothing new is
  /// created and the message is never removed; the transport is still unauthenticated and
  /// unencrypted, so a successful retry is only "handed to the transport (unverified)".
  Future<void> _retryMessage(G2dMessage message) async {
    final G2dMessageDelivery? delivery = widget.delivery;
    if (delivery == null || _busy) return;
    // Re-check liveness at CLICK time, not only at render. If the record became live after the
    // button was painted (a stale frame), delivery.retry() would reset its bounded attempt counter,
    // so ignore the press. This makes the attempt-cap guard hold against an actual click, closing
    // the render-vs-click gap; a stranded record (not live) still retries normally.
    if (delivery.isLive(message.id)) return;
    setState(() => _busy = true);
    String outcome;
    try {
      await delivery.retry(message.id);
      _followRequested = true;
      await _load();
      outcome = 'Re-queued for the transport (unverified).';
    } on G2dMessageException catch (error) {
      outcome = error.message;
    } catch (error) {
      outcome = 'Message was not re-sent: $error';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(outcome)));
  }

  /// Copies the full stored body of [message] to the device clipboard and confirms briefly.
  /// It reads only the message body — never an id, envelope, delivery state or metadata — and
  /// changes nothing about the stored message. The clipboard itself is owned by the operating
  /// system; this makes no claim about secure handling or automatic erasure.
  Future<void> _copyMessage(G2dMessage message) async {
    // Copy is read-only and harmless, so it is never gated by _busy. A platform clipboard write
    // can still fail (service unavailable, permission, etc.); that must not surface as an
    // uncaught asynchronous error nor as a false "copied" confirmation. Report the outcome
    // honestly: a success notice only when the write actually completed, otherwise a truthful
    // failure notice. The copied text is the stored body verbatim; nothing is sent anywhere.
    bool copied = false;
    try {
      await Clipboard.setData(ClipboardData(text: message.body));
      copied = true;
    } catch (_) {
      copied = false;
    }
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          copied ? 'Message copied' : 'Could not copy the message on this device.',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _deleteMessage(G2dMessage message) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('Delete for me?'),
        content: const Text(
          'Removes this message from this device only. It is not deleted from any '
          'peer, and this cannot be undone here.',
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('message-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('message-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Delete for me'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    final G2dMessageRepository? messages = widget.messageRepository;
    if (messages == null) {
      return;
    }
    String outcome;
    try {
      // Drop any in-flight outbound tracking first, so a background retry can never
      // resubmit a message the user just deleted, and a later ACK cannot act on it.
      widget.delivery?.cancel(message.id);
      await messages.delete(message.id);
      await _load();
      outcome = 'Deleted on this device.';
    } on G2dMessageException catch (error) {
      outcome = error.message;
    } catch (error) {
      outcome = 'Message was not deleted: $error';
    }
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(outcome)));
  }

  @override
  Widget build(BuildContext context) {
    final G2dConversation? conversation = _conversation;
    return Scaffold(
      appBar: AppBar(
        title: Text(conversation?.title ?? 'Conversation'),
      ),
      body: SafeArea(
        // Give the composer a hard ceiling of the available body height so that, when the
        // keyboard is open on a short viewport at large text scales, it cannot push the whole
        // Column past its bounds. The message list (Expanded) collapses to zero first; if the
        // composer still does not fit it scrolls within its ceiling, so the input and the
        // Save/Send controls stay reachable instead of overflowing. At normal sizes the
        // composer is shorter than the ceiling and renders exactly as before.
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) => Column(
            children: <Widget>[
              Flexible(
                // The transport / local-only note is shrinkable (so an extreme text scale can
                // never force the body Column to overflow) but weighted far below the message
                // area. As equal-flex siblings of the Expanded list they previously split the
                // free space 1:1, so the banner claimed ~half the height and the empty state
                // overflowed by ~28px at 1x on 360x640. A 1:3 split keeps the note visible while
                // leaving the message list enough room.
                flex: 1,
                child: SingleChildScrollView(
                  child: _LocalOnlyBanner(hasTransport: widget.delivery != null),
                ),
              ),
              Expanded(flex: 3, child: _buildBody(context)),
              if (conversation != null)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: constraints.maxHeight),
                  child: SingleChildScrollView(
                    child: _buildComposer(context),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (widget.conversationId == null || widget.conversationRepository == null) {
      return const _MissingConversation(
        reason: 'No conversation was supplied for this screen.',
      );
    }
    if (_loadError != null) {
      return _MissingConversation(
        key: const Key('conversation-detail-load-error'),
        reason: 'This conversation could not be read: $_loadError',
      );
    }
    if (_messages == null) {
      return const Center(child: Text('Loading messages…'));
    }
    if (_conversation == null) {
      return const _MissingConversation(
        key: Key('conversation-detail-missing'),
        reason: 'This conversation is no longer stored on this device. It may '
            'have been deleted; nothing was recreated.',
      );
    }
    if (_messages!.isEmpty) {
      return _EmptyMessages(hasTransport: widget.delivery != null);
    }
    return Stack(
      children: <Widget>[
        ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          itemCount: _messages!.length,
          itemBuilder: (BuildContext context, int index) {
            final G2dMessage message = _messages![index];
            return _MessageTile(
              message: message,
              onCopy: () => unawaited(_copyMessage(message)),
              onDelete: _busy
                  ? null
                  : () => unawaited(_deleteMessage(message)),
              // Retry is offered when a transport is wired and: the message is failed (unchanged
              // behavior), OR it is stuck at pendingTransport / transportAccepted but no longer
              // live in the delivery (stranded by a screen close or link reset) so it would
              // otherwise never recover. A live record is already advancing on its own, so its
              // bounded attempt counter is never reset by a manual Retry press. The retry re-uses
              // [G2dMessageDelivery.retry], which re-sends the SAME logical id; it is bounded and
              // never claims a secure delivery.
              onRetry: (widget.delivery != null &&
                      !_busy &&
                      _isRetryable(widget.delivery!, message))
                  ? () => unawaited(_retryMessage(message))
                  : null,
            );
          },
        ),
        // A pill appears only when new messages arrived while the user was reading history.
        // It never claims delivery/authentication; it just offers a jump to the newest message.
        if (_newMessageCount > 0)
          Positioned(
            left: 0,
            right: 0,
            bottom: 10,
            child: Center(
              child: _NewMessagesPill(
                key: const Key('new-messages-indicator'),
                count: _newMessageCount,
                onTap: _showLatest,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildComposer(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          Expanded(
            child: TextField(
              key: const Key('message-field'),
              controller: _composer,
              minLines: 1,
              maxLines: 4,
              maxLength: G2dMessage.maxBodyLength,
              textInputAction: TextInputAction.newline,
              decoration: InputDecoration(
                labelText: 'Message',
                helperText: widget.delivery == null
                    ? 'Stored on this device only. Nothing is sent.'
                    : 'Saved locally first, then handed to an unverified transport.',
                counterText: '',
              ),
            ),
          ),
          const SizedBox(width: 12),
          // Flexible so the action cluster yields to the field's minimum width at large text
          // scales / narrow viewports instead of overflowing; buttons ellipsize but stay tappable.
          Flexible(
            child: widget.delivery == null
                ? Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.icon(
                      key: const Key('message-save'),
                      onPressed: _busy ? null : () => unawaited(_saveMessage()),
                      icon: const Icon(Icons.save_outlined, size: 18),
                      label: const Text('Save locally',
                          overflow: TextOverflow.ellipsis),
                    ),
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Flexible(
                        child: OutlinedButton.icon(
                          key: const Key('message-save'),
                          onPressed: _busy
                              ? null
                              : () => unawaited(_saveMessage()),
                          icon: const Icon(Icons.save_outlined, size: 18),
                          label: const Text('Save',
                              overflow: TextOverflow.ellipsis),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: FilledButton.icon(
                          key: const Key('message-send'),
                          onPressed: _busy
                              ? null
                              : () => unawaited(_sendMessage()),
                          icon: const Icon(Icons.send_outlined, size: 18),
                          label: const Text('Send',
                              overflow: TextOverflow.ellipsis),
                        ),
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _LocalOnlyBanner extends StatelessWidget {
  const _LocalOnlyBanner({required this.hasTransport});

  /// Whether an application transport is wired for this conversation. When it is, the banner
  /// says what actually happens (saved here, then handed to an unverified link); when it is
  /// not, it keeps the plain local-only statement. Neither wording claims a secure or
  /// confirmed delivery.
  final bool hasTransport;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Container(
      key: hasTransport
          ? const Key('conversation-detail-transport-note')
          : const Key('conversation-detail-local-only'),
      width: double.infinity,
      color: colors.secondaryContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: <Widget>[
          Icon(
            hasTransport ? Icons.wifi_tethering : Icons.phone_iphone,
            size: 18,
            color: colors.onSecondaryContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              hasTransport
                  ? 'Unverified transport: messages are saved on this device, then '
                      'handed to an unauthenticated, unencrypted link. Nothing here is '
                      'encrypted, authenticated or confirmed delivered.'
                  : 'Local only: messages are saved on this device and are never sent.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colors.onSecondaryContainer,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyMessages extends StatelessWidget {
  const _EmptyMessages({required this.hasTransport});

  final bool hasTransport;

  @override
  Widget build(BuildContext context) {
    // Scrollable so the empty-state copy stays fully reachable at large text scales / short
    // viewports instead of overflowing the non-scrolling Center (STEP 46).
    return Center(
      key: const Key('conversation-detail-empty'),
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.chat_bubble_outline,
                size: 40,
                color: Theme.of(context).colorScheme.outline,
              ),
              const SizedBox(height: 12),
              Text(
                'No messages yet',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 6),
              Text(
                hasTransport
                    ? 'No messages on this device yet. Writing one saves it here first; '
                        'Send then hands it to an unverified transport.'
                    : 'Write one below to store it on this device. There is no transport '
                        'yet, so nothing leaves the phone and no delivery state exists.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MissingConversation extends StatelessWidget {
  const _MissingConversation({super.key, required this.reason});

  final String reason;

  @override
  Widget build(BuildContext context) {
    // Scrollable so a long error/missing reason stays fully readable at large text scales /
    // short viewports instead of overflowing (STEP 46).
    return Center(
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.search_off,
                size: 40,
                color: Theme.of(context).colorScheme.outline,
              ),
              const SizedBox(height: 12),
              Text(reason, textAlign: TextAlign.center),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageTile extends StatelessWidget {
  const _MessageTile({
    required this.message,
    this.onCopy,
    this.onDelete,
    this.onRetry,
  });

  final G2dMessage message;

  /// Copies the message body to the clipboard. Always available (copy is harmless and
  /// independent of any in-flight operation), so it is never disabled by [_busy].
  final VoidCallback? onCopy;

  /// Null while an operation is running, so a second delete cannot be queued.
  final VoidCallback? onDelete;

  /// Non-null only for a failed message when a transport is wired and nothing is busy; renders
  /// the Retry affordance. Null otherwise, so a delivered or local-only message shows no retry.
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Card(
      key: Key('message-${message.id}'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // Direction is conveyed by an icon AND a semantic label, so it is not
                // communicated by position or colour alone. The model's [incoming] flag is the
                // sole source; this is a received-from-peer vs composed-here distinction, not a
                // trust or delivery claim.
                Semantics(
                  key: Key('message-direction-${message.id}'),
                  label: message.incoming ? 'Received message' : 'Sent message',
                  child: Icon(
                    message.incoming ? Icons.call_received : Icons.call_made,
                    size: 16,
                    color: Theme.of(context).colorScheme.outline,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(child: Text(message.body)),
                IconButton(
                  key: Key('message-copy-${message.id}'),
                  tooltip: 'Copy message',
                  onPressed: onCopy,
                  icon: const Icon(Icons.copy, size: 18),
                ),
                IconButton(
                  key: Key('message-delete-${message.id}'),
                  tooltip: 'Delete message',
                  onPressed: onDelete,
                  icon: const Icon(Icons.delete_outline, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 2),
            // Only states that are true. A message with no transport attempt says only
            // where the text is. A message handed to the transport reports its honest,
            // explicitly-unverified delivery state and never a read receipt.
            Text(
              _deliveryLabel(context, message),
              key: message.deliveryStatus == G2dDeliveryStatus.none
                  ? null
                  : Key('message-delivery-${message.id}'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            // Only a failed message (with a transport wired) offers a retry.
            if (onRetry != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: Key('message-retry-${message.id}'),
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('Retry'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Maps a message's delivery lifecycle to a truthful label ending in a compact, localized
  /// timestamp. None of these words claim authentication, encryption, delivery, or a read
  /// receipt. The timestamp is derived solely from [G2dMessage.createdAtMillis] — never from a
  /// delivery time, the current time, or a fabricated value.
  static String _deliveryLabel(BuildContext context, G2dMessage message) {
    final String clock = localizedCompactTimestamp(context, message.createdAtMillis);
    return switch (message.deliveryStatus) {
      G2dDeliveryStatus.none => message.localStatus ==
              G2dMessageLocalStatus.storedLocally
          ? 'Saved on this device · $clock'
          : 'Not saved · $clock',
      G2dDeliveryStatus.pendingTransport =>
        'Saved locally · queued for transport · $clock',
      G2dDeliveryStatus.transportAccepted =>
        'Saved locally · handed to transport · awaiting app acknowledgement (unverified) · $clock',
      G2dDeliveryStatus.receivedRemotelyUnverified =>
        'Saved locally · acknowledged by peer app (unverified — not authenticated) · $clock',
      G2dDeliveryStatus.failed =>
        'Saved locally · not delivered (kept on this device) · $clock',
    };
  }
}

/// A small floating pill offering a jump to the newest message. Its wording counts on-device
/// arrivals only and makes no delivery, authentication, or encryption claim.
class _NewMessagesPill extends StatelessWidget {
  const _NewMessagesPill({
    super.key,
    required this.count,
    required this.onTap,
  });

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Semantics(
      // Expose it as a single actionable control that states how many new messages there are
      // and what it does, so screen-reader users are not left with a non-interactive label.
      button: true,
      label: count == 1 ? 'Jump to 1 new message' : 'Jump to $count new messages',
      child: Material(
        color: colors.primaryContainer,
        borderRadius: BorderRadius.circular(24),
        elevation: 2,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(24),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.keyboard_arrow_down,
                  size: 18,
                  color: colors.onPrimaryContainer,
                ),
                const SizedBox(width: 6),
                Text(
                  count == 1 ? '1 new message' : '$count new messages',
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: colors.onPrimaryContainer,
                      ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
