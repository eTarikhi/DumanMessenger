import 'dart:async';

import 'package:flutter/material.dart';

import '../app_routes.dart';
import '../conversations/conversation.dart';
import '../conversations/conversation_repository.dart';
import '../messages/message.dart';
import '../messages/message_repository.dart';
import '../widgets/foundation_notice.dart';
import '../widgets/localized_timestamp.dart';

/// The application's home surface: the user's own conversations.
///
/// Conversations are created and listed through [G2dConversationRepository]; the screen reads
/// [G2dConversationRepository.isPersistent] and says plainly when the store keeps nothing
/// across a restart instead of letting the list imply otherwise. When a [messageRepository] is
/// wired (it is in the running app) each row also shows that conversation's stored activity —
/// the most recent message as a one-line preview, how many messages are on this device, and the
/// time of the latest one — so the home screen reads like an inbox rather than a blank list.
/// A message whose last transport attempt failed is marked honestly as not delivered. None of
/// this claims a message was delivered, authenticated or encrypted: it is a summary of what is
/// stored locally on this device.
class ConversationListScreen extends StatefulWidget {
  const ConversationListScreen({super.key, this.repository, this.messageRepository});

  /// The application's repository, created in `main` so the list survives
  /// navigating away and back. Optional so tests can inject their own; a screen
  /// built without one keeps its conversations for its own lifetime only.
  final G2dConversationRepository? repository;

  /// Messages belonging to a deleted conversation are removed with it.
  ///
  /// Optional so list-only tests need not supply it; when it is absent, deleting a
  /// conversation leaves its messages stored and the screen says nothing about
  /// them rather than claiming a cleanup it did not perform.
  final G2dMessageRepository? messageRepository;

  @override
  State<ConversationListScreen> createState() => _ConversationListScreenState();
}

class _ConversationListScreenState extends State<ConversationListScreen> {
  late final G2dConversationRepository _repository;
  List<G2dConversation>? _conversations;
  String? _loadError;

  /// Stored activity per conversation id, or `null` when no message repository is wired
  /// (the fallback used by list-only tests) or when the activity read itself failed. When
  /// null, rows fall back to the neutral "No messages yet" subtitle rather than guessing.
  Map<String, G2dConversationActivity>? _activity;

  /// Home-screen search. [ _query] is the current term; [_matchedIds] is the set of
  /// conversation ids whose stored message bodies contain it (empty until computed). A
  /// conversation is shown when its title matches the term OR it is in [_matchedIds].
  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  Set<String> _matchedIds = const <String>{};

  /// Monotonic token identifying the latest body-match request. Each new search (and each
  /// clear/empty) advances it; an in-flight match applies its result only if its captured token
  /// is still current. This is what stops an *older* asynchronous match — even for the *same*
  /// query string — from overwriting a newer result.
  int _searchSeq = 0;

  /// Whether a body-match scan is currently in flight, and the newest term requested while it was.
  /// A burst of keystrokes must not each trigger a separate full-document scan (the encrypted
  /// store decrypts the whole messages document per read): while one scan runs, later keystrokes
  /// only record the latest term, and a single trailing scan runs when the current one finishes.
  /// This is a minimal in-flight coalescing guard — no timer, no cache, no new architecture.
  bool _searchRunning = false;
  String? _pendingQuery;

  /// True when the most recent body-match scan FAILED (e.g. a transient message-store read error),
  /// so the visible results reflect TITLE matches only. Surfaced as an honest inline notice so the
  /// user is not misled into thinking no message text matches when the body search could not run.
  /// Reset on a successful scan, on clear, and when the query becomes empty.
  bool _searchDegraded = false;

  /// Monotonic token for the latest [_load()]. The conversation list and its activity/unread
  /// summary are read asynchronously (and the activity read is not serialized), so two [_load()]
  /// calls — for example a refresh-on-return from a thread overlapping a create/rename/delete
  /// reload — can finish out of order. A load applies its snapshot only while it is still the
  /// newest one; a superseded load is discarded so an older list/activity read cannot clobber
  /// more recent state (stale preview, count, ordering or unread badge).
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ??
        G2dConversationRepository(store: G2dInMemoryConversationStore());
    unawaited(_load());
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final int seq = ++_loadSeq;
    try {
      final List<G2dConversation> loaded = await _repository.list();
      Map<String, G2dConversationActivity>? activity;
      bool activityRefreshFailed = false;
      final G2dMessageRepository? messages = widget.messageRepository;
      if (messages != null) {
        try {
          activity = await messages.activityFor(
            loaded.map((G2dConversation conversation) => conversation.id),
            lastReadMillis: <String, int>{
              for (final G2dConversation conversation in loaded)
                conversation.id: conversation.lastReadMillis,
            },
          );
        } catch (_) {
          // A failed activity re-read must not destroy the previews, unread badges and
          // ordering we already showed: the messages are still stored, only this refresh's
          // read failed. Keep the last-good activity, but re-derive it against the FRESH
          // conversation list so the retained data can never mislead:
          //  * drop entries for conversations no longer present (deleted);
          //  * leave a brand-new conversation absent from the retained map with no preview —
          //    the honest "unknown / empty" answer;
          //  * clear the unread count for any conversation whose fresh read watermark already
          //    covers the retained newest message (lastReadMillis >= last.createdAtMillis):
          //    the user has read everything we know about, so a lingering badge would claim
          //    unread messages that provably do not exist. This uses only data already in
          //    hand (the fresh watermark and the retained last message) — no re-read, no cache.
          // Only when nothing was ever loaded (the initial load) is there nothing to preserve,
          // so activity stays null and the neutral subtitle is the honest answer.
          activityRefreshFailed = true;
          final Map<String, G2dConversationActivity>? previous = _activity;
          if (previous != null) {
            final Map<String, G2dConversationActivity> retained =
                <String, G2dConversationActivity>{};
            for (final G2dConversation conversation in loaded) {
              final G2dConversationActivity? entry = previous[conversation.id];
              if (entry == null) {
                continue; // brand-new conversation: no known activity, neutral subtitle
              }
              final bool provablyRead = entry.last != null &&
                  conversation.lastReadMillis >= entry.last!.createdAtMillis;
              retained[conversation.id] =
                  (provablyRead && entry.unread > 0)
                      ? G2dConversationActivity(
                          count: entry.count,
                          last: entry.last,
                          unread: 0,
                        )
                      : entry;
            }
            activity = retained;
          }
        }
      }
      if (!mounted || seq != _loadSeq) {
        // Superseded by a newer load: the current view already reflects the newest started
        // load, so discard this older snapshot instead of clobbering it (or re-rendering).
        return;
      }
      setState(() {
        _conversations = _orderedByActivity(loaded, activity);
        _activity = activity;
        _loadError = null;
      });
      if (activityRefreshFailed && activity != null && activity.isNotEmpty) {
        // Honest, non-destructive notice: the threads and their previews are the last good
        // copy, not a claim that they are empty. A later successful read replaces them.
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not refresh message previews. Showing the last loaded activity.',
            ),
          ),
        );
      }
    } catch (error) {
      if (!mounted || seq != _loadSeq) {
        return;
      }
      // The production conversation store is Keystore-backed and a read can transiently fail.
      // A refresh (return-from-thread, or a create/rename reload) that fails AFTER the list was
      // already shown must not blank the valid, still-stored conversations the user is looking
      // at — a failed read is not "there are no conversations". Keep the loaded list and give an
      // honest, non-destructive notice; a later successful load recovers. Only a failure with
      // nothing loaded yet (the initial load) falls through to the recoverable error state.
      if (_conversations != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not refresh the conversation list. Showing the last loaded copy.',
            ),
          ),
        );
        return;
      }
      setState(() {
        _conversations = const <G2dConversation>[];
        _loadError = error.toString();
      });
    }
  }

  /// Newest stored message first; conversations with no messages keep their existing
  /// (repository-supplied) order after them. When [activity] is unavailable the input order
  /// is preserved untouched.
  List<G2dConversation> _orderedByActivity(
    List<G2dConversation> conversations,
    Map<String, G2dConversationActivity>? activity,
  ) {
    if (activity == null) {
      return conversations;
    }
    final List<G2dConversation> ordered = List<G2dConversation>.of(conversations);
    int rank(G2dConversation conversation) =>
        activity[conversation.id]?.last?.createdAtMillis ??
        conversation.lastActivityMillis;
    ordered.sort((G2dConversation a, G2dConversation b) {
      final int byActivity = rank(b).compareTo(rank(a));
      return byActivity != 0 ? byActivity : a.id.compareTo(b.id);
    });
    return ordered;
  }

  /// Opens a conversation and refreshes the inbox once the user returns to the list.
  ///
  /// The list route stays mounted beneath the detail route, so [initState] does not run again
  /// when the thread is popped. Without this, a message sent or received while the conversation
  /// was open would leave a stale preview, count and time on its row — the common case in a
  /// messenger, where you open a thread, write, and go back. Awaiting the push and reloading on
  /// return is the least invasive way to keep the home screen truthful: it still reads only what
  /// is stored locally and asserts nothing about delivery, authentication or encryption.
  Future<void> _openConversation(String conversationId) async {
    await Navigator.of(context).pushNamed(
      AppRoutes.conversationDetail,
      arguments: conversationId,
    );
    if (mounted) {
      await _load();
      // A body search may still be active while the thread was open. [_load] refreshes the
      // conversations and their previews, but the message-body match set is computed separately;
      // re-request it so the filtered results stay consistent with what is actually stored after
      // returning (e.g. a matching message added, edited or deleted inside the thread). The
      // coalescing guard means this never overlaps a scan already in flight.
      if (_query.trim().isNotEmpty) {
        _requestMatches(_query);
      }
    }
  }

  void _onQueryChanged(String query) {
    setState(() {
      _query = query;
      if (query.trim().isEmpty) {
        _searchSeq++; // invalidate any in-flight body-match so it cannot repopulate results
        _matchedIds = const <String>{};
        _pendingQuery = null; // nothing should run once the in-flight scan finishes
        _searchDegraded = false; // no active query -> no degraded-search notice
      }
    });
    if (query.trim().isNotEmpty) {
      _requestMatches(query);
    }
  }

  /// Best-effort message-body match, coalesced so a burst of keystrokes never runs more than one
  /// scan at a time. If a scan is already running, [query] is remembered as the newest pending
  /// term (run once when the current scan finishes) instead of launching a second full-document
  /// read. If a read fails, matching falls back to titles only (the list stays usable); search
  /// never blanks the threads or claims anything about them.
  void _requestMatches(String query) {
    if (_searchRunning) {
      _pendingQuery = query; // the running scan picks this up as a single trailing refresh
      return;
    }
    unawaited(_runMatches(query));
  }

  Future<void> _runMatches(String query) async {
    final G2dMessageRepository? messages = widget.messageRepository;
    if (messages == null) {
      return;
    }
    _searchRunning = true;
    String current = query;
    try {
      while (true) {
        final int seq = ++_searchSeq; // this scan is now the latest
        Set<String> ids;
        bool degraded = false;
        try {
          ids = await messages.conversationIdsMatching(current);
        } catch (_) {
          ids = const <String>{};
          degraded = true; // body-text search could not run; only title matches remain valid
        }
        if (!mounted || seq != _searchSeq) {
          return; // a newer search (or a clear) superseded this scan — discard it
        }
        setState(() {
          _matchedIds = ids;
          _searchDegraded = degraded;
        });
        final String? next = _pendingQuery;
        if (next == null) {
          return;
        }
        _pendingQuery = null;
        current = next;
      }
    } finally {
      _searchRunning = false;
    }
  }

  void _clearSearch() {
    _searchController.clear();
    setState(() {
      _query = '';
      _searchSeq++; // invalidate any in-flight body-match
      _matchedIds = const <String>{};
      _pendingQuery = null;
      _searchDegraded = false;
    });
  }

  /// The rows to show for the current query: all conversations when the search is empty,
  /// otherwise those whose title contains the term (case-insensitive) or that have a stored
  /// message body matching it. Ordering from [_orderedByActivity] is preserved.
  List<G2dConversation> _visibleConversations(List<G2dConversation> all) {
    final String needle = _query.trim().toLowerCase();
    if (needle.isEmpty) {
      return all;
    }
    return all
        .where((G2dConversation conversation) =>
            conversation.title.toLowerCase().contains(needle) ||
            _matchedIds.contains(conversation.id))
        .toList(growable: false);
  }

  Future<void> _createConversation() async {
    String draft = '';
    final String? title = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('New conversation'),
        content: TextField(
          key: const Key('conversation-title-field'),
          autofocus: true,
          maxLength: G2dConversation.maxTitleLength,
          decoration: const InputDecoration(
            labelText: 'Title',
            helperText: 'A local name only. Nothing is sent anywhere.',
          ),
          onChanged: (String value) => draft = value,
          onSubmitted: (String value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('conversation-create-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('conversation-create-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(draft),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    if (title == null || !mounted) {
      return;
    }
    String? message;
    try {
      await _repository.create(title);
      await _load();
      message = 'Conversation created.';
    } on G2dConversationException catch (error) {
      message = error.message;
    } catch (error) {
      message = 'Conversation was not created: $error';
    }
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _renameConversation(G2dConversation conversation) async {
    String draft = conversation.title;
    final String? title = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('Rename conversation'),
        content: TextFormField(
          key: const Key('conversation-rename-field'),
          initialValue: conversation.title,
          autofocus: true,
          maxLength: G2dConversation.maxTitleLength,
          decoration: const InputDecoration(labelText: 'Title'),
          onChanged: (String value) => draft = value,
          onFieldSubmitted: (String value) =>
              Navigator.of(dialogContext).pop(value),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('conversation-rename-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('conversation-rename-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(draft),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (title == null || !mounted) {
      return;
    }
    String message;
    try {
      await _repository.rename(conversation.id, title);
      await _load();
      message = 'Conversation renamed.';
    } on G2dConversationException catch (error) {
      message = error.message;
    } catch (error) {
      message = 'Conversation was not renamed: $error';
    }
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _deleteConversation(G2dConversation conversation) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('Delete conversation?'),
        content: Text(
          '"${conversation.title}" and its stored entry are removed. This '
          'cannot be undone, and nothing else is affected.',
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('conversation-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('conversation-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    String message;
    try {
      await _repository.delete(conversation.id);
      // Messages belong to the conversation: purge them, and never report the
      // deletion as clean if the purge failed.
      final G2dMessageRepository? messages = widget.messageRepository;
      if (messages != null) {
        try {
          await messages.deleteFor(conversation.id);
        } catch (error) {
          message = 'Conversation deleted, but its messages remain: $error';
          await _load();
          if (!mounted) {
            return;
          }
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(message)));
          return;
        }
      }
      await _load();
      message = 'Conversation deleted.';
    } on G2dConversationException catch (error) {
      message = error.message;
    } catch (error) {
      message = 'Conversation was not deleted: $error';
    }
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Conversations'),
        actions: <Widget>[
          IconButton(
            key: const Key('open-identity'),
            tooltip: 'My identity',
            onPressed: () =>
                Navigator.of(context).pushNamed(AppRoutes.identity),
            icon: const Icon(Icons.badge_outlined),
          ),
          IconButton(
            key: const Key('open-diagnostics'),
            tooltip: 'Diagnostics',
            onPressed: () =>
                Navigator.of(context).pushNamed(AppRoutes.diagnostics),
            icon: const Icon(Icons.info_outline),
          ),
          IconButton(
            key: const Key('open-settings'),
            tooltip: 'Settings',
            onPressed: () =>
                Navigator.of(context).pushNamed(AppRoutes.settings),
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('conversation-create-fab'),
        onPressed: _createConversation,
        icon: const Icon(Icons.add_comment_outlined),
        label: const Text('New conversation'),
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final List<G2dConversation>? conversations = _conversations;
    if (conversations == null) {
      return const Center(child: Text('Loading conversations…'));
    }
    if (conversations.isEmpty) {
      return _EmptyState(
        onCreate: _createConversation,
        notPersisted: !_repository.isPersistent,
        loadError: _loadError,
      );
    }
    final List<G2dConversation> visible = _visibleConversations(conversations);
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: TextField(
            key: const Key('conversation-search'),
            controller: _searchController,
            onChanged: _onQueryChanged,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: 'Search conversations and messages',
              isDense: true,
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      key: const Key('conversation-search-clear'),
                      tooltip: 'Clear search',
                      icon: const Icon(Icons.close),
                      onPressed: _clearSearch,
                    ),
              border: const OutlineInputBorder(),
            ),
          ),
        ),
        // Honest notice when the message-text search could not run: the rows below reflect title
        // matches only, so the user is not misled into thinking no message contains the term.
        if (_query.trim().isNotEmpty && _searchDegraded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Row(
              key: const Key('conversation-search-degraded'),
              children: <Widget>[
                Icon(
                  Icons.info_outline,
                  size: 16,
                  color: Theme.of(context).colorScheme.error,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    "Couldn't search message text right now. Showing title matches only.",
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        if (_query.trim().isNotEmpty && visible.isEmpty)
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _searchDegraded
                      ? 'No title matches "${_query.trim()}". '
                          '(Message-text search is unavailable right now.)'
                      : 'No conversations match "${_query.trim()}".',
                  key: const Key('conversation-search-empty'),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          )
        else
          Expanded(
            child: ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
              itemCount: visible.length + 1,
              separatorBuilder: (BuildContext context, int index) => const SizedBox(height: 8),
              itemBuilder: (BuildContext context, int index) {
                if (index == 0) {
                  return _PersistenceNotice(notPersisted: !_repository.isPersistent);
                }
                final G2dConversation conversation = visible[index - 1];
                return Card(
                  key: Key('conversation-${conversation.id}'),
                  child: ListTile(
                    leading: const Icon(Icons.chat_bubble_outline),
                    title: Text(
                      conversation.title,
                      key: Key('conversation-title-${conversation.id}'),
                      // A thread with unread incoming messages reads as bold, like a
                      // messenger. This is a local signal only, never a delivery claim.
                      style: (_activity?[conversation.id]?.unread ?? 0) > 0
                          ? const TextStyle(fontWeight: FontWeight.bold)
                          : null,
                    ),
                    subtitle: _buildSubtitle(conversation),
                    onTap: () => unawaited(_openConversation(conversation.id)),
                    trailing: PopupMenuButton<String>(
                      key: Key('conversation-menu-${conversation.id}'),
                      tooltip: 'Conversation actions',
                      onSelected: (String action) {
                        if (action == 'rename') {
                          unawaited(_renameConversation(conversation));
                        } else if (action == 'delete') {
                          unawaited(_deleteConversation(conversation));
                        }
                      },
                      itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                        const PopupMenuItem<String>(
                          value: 'rename',
                          child: Text('Rename'),
                        ),
                        const PopupMenuItem<String>(
                          value: 'delete',
                          child: Text('Delete'),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  /// The row's second and third lines: a one-line preview of the most recent stored
  /// message, its time, and — only when that message's last transport attempt failed — an
  /// honest "not delivered" marker. With no message repository wired, or a conversation with
  /// no stored messages, this is the neutral "No messages yet". It never claims a message was
  /// delivered, authenticated or encrypted.
  Widget _buildSubtitle(G2dConversation conversation) {
    final G2dConversationActivity? activity = _activity?[conversation.id];
    if (activity == null || activity.isEmpty) {
      return const Text('No messages yet');
    }
    final G2dMessage last = activity.last!;
    final bool notDelivered =
        last.deliveryStatus == G2dDeliveryStatus.failed;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          _previewText(last.body),
          key: Key('conversation-preview-${conversation.id}'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 2),
        // Wrap (not Row) so the count/time, unread badge and Not-delivered marker flow to a
        // second line at large text scales / narrow widths instead of overflowing — no state is
        // truncated or hidden. At normal sizes it renders on a single line as before.
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: <Widget>[
            Text(
              '${activity.count} ${activity.count == 1 ? 'message' : 'messages'} '
              '· ${localizedCompactTimestamp(context, last.createdAtMillis)}',
              key: Key('conversation-time-${conversation.id}'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (activity.unread > 0)
              _UnreadBadge(
                key: Key('conversation-unread-${conversation.id}'),
                count: activity.unread,
              ),
            if (notDelivered)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    Icons.error_outline,
                    size: 14,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  const SizedBox(width: 2),
                  Flexible(
                    child: Text(
                      'Not delivered',
                      key: Key('conversation-status-${conversation.id}'),
                      maxLines: 2,
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: Theme.of(context).colorScheme.error),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ],
    );
  }
}

/// Collapses internal whitespace and clips a stored body to a single preview line.
///
/// The stored text is never mutated — this only shapes what the list shows. A body that is
/// already short is returned unchanged (so a test can match it exactly); a long body is cut at
/// [maxLength] and marked with an ellipsis.
String _previewText(String body, {int maxLength = 80}) {
  final String singleLine = body.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (singleLine.length <= maxLength) {
    return singleLine;
  }
  return '${singleLine.substring(0, maxLength).trimRight()}…';
}

/// A small, unobtrusive pill showing how many incoming messages on this device are unread.
/// It is a local UI signal only — it is not a read receipt and asserts nothing about delivery,
/// authentication or encryption.
class _UnreadBadge extends StatelessWidget {
  const _UnreadBadge({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    // Announce the count as unread messages rather than a bare digit, which a screen reader
    // would otherwise merge into the row ambiguously (it already reads the total message count).
    // ExcludeSemantics on the visual number prevents a duplicate "2" announcement.
    return Semantics(
      label: count == 1 ? '1 unread message' : '$count unread messages',
      child: ExcludeSemantics(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: colors.primary,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            count > 99 ? '99+' : '$count',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: colors.onPrimary,
                  fontWeight: FontWeight.bold,
                ),
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.onCreate,
    required this.notPersisted,
    this.loadError,
  });

  final VoidCallback onCreate;
  final bool notPersisted;
  final String? loadError;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 88,
                height: 88,
                decoration: BoxDecoration(
                  color: colors.primaryContainer,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.chat_bubble_outline,
                  size: 38,
                  color: colors.onPrimaryContainer,
                ),
              ),
              const SizedBox(height: 24),
              Text(
                'No conversations yet',
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .headlineSmall
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 10),
              Text(
                'No messages or contacts are available in this build.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyLarge,
              ),
              const SizedBox(height: 8),
              Text(
                'A conversation here is a local name for a thread. Nothing is '
                'sent, received or encrypted.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              if (loadError != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  'Conversations could not be listed: $loadError',
                  key: const Key('conversations-load-error'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: colors.error),
                ),
              ],
              const SizedBox(height: 20),
              FilledButton.icon(
                key: const Key('conversation-create'),
                onPressed: onCreate,
                icon: const Icon(Icons.add_comment_outlined),
                label: const Text('Start a conversation'),
              ),
              if (notPersisted) ...<Widget>[
                const SizedBox(height: 16),
                const _PersistenceNotice(notPersisted: true),
              ],
              const SizedBox(height: 24),
              const FoundationNotice(),
            ],
          ),
        ),
      ),
    );
  }
}

/// Says what the store does, in the store's own terms.
class _PersistenceNotice extends StatelessWidget {
  const _PersistenceNotice({required this.notPersisted});

  final bool notPersisted;

  @override
  Widget build(BuildContext context) {
    if (!notPersisted) {
      return const SizedBox.shrink();
    }
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Card(
      key: const Key('conversations-not-persisted'),
      color: colors.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(Icons.save_outlined, color: colors.onSurfaceVariant, size: 20),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                'Not saved yet: conversations live in memory and disappear when '
                'the app is restarted. Durable storage is the next milestone.',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
