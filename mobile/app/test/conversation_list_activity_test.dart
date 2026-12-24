import 'dart:async';

import 'package:duman_messenger/app_routes.dart';
import 'package:duman_messenger/conversations/conversation.dart';
import 'package:duman_messenger/conversations/conversation_repository.dart';
import 'package:duman_messenger/messages/g2d_message_envelope.dart';
import 'package:duman_messenger/messages/message.dart';
import 'package:duman_messenger/messages/message_repository.dart';
import 'package:duman_messenger/messages/message_store.dart';
import 'package:duman_messenger/messaging/g2d_message_delivery.dart';
import 'package:duman_messenger/messaging/g2d_message_transport.dart';
import 'package:duman_messenger/screens/conversation_detail_screen.dart';
import 'package:duman_messenger/screens/conversation_list_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The conversation list as an inbox: per-conversation stored activity from the message
/// repository, surfaced as a preview, a count and a time, with an honest "not delivered"
/// marker. None of these tests assert delivery, authentication or encryption — they assert
/// that what is *stored on this device* is shown truthfully.
void main() {
  G2dMessage message(
    String id,
    String conversationId,
    String body,
    int at, {
    G2dDeliveryStatus delivery = G2dDeliveryStatus.none,
    bool incoming = false,
  }) =>
      G2dMessage(
        id: id,
        conversationId: conversationId,
        body: body,
        createdAtMillis: at,
        localStatus: G2dMessageLocalStatus.storedLocally,
        deliveryStatus: delivery,
        incoming: incoming,
      );

  G2dMessageRepository repo(List<G2dMessage> seeded) => G2dMessageRepository(
        store: G2dInMemoryMessageStore(initial: seeded),
      );

  G2dConversation conversation(String id, String title, {int? lastReadMillis}) =>
      G2dConversation(
        id: id,
        title: title,
        createdAtMillis: 1000,
        lastActivityMillis: 1000,
        lastReadMillis: lastReadMillis,
      );

  // --- repository.activityFor -------------------------------------------------

  test('activityFor returns a none entry for every requested id when empty', () async {
    final repository = repo(<G2dMessage>[]);
    final result = await repository.activityFor(<String>['a', 'b']);
    expect(result.keys.toSet(), <String>{'a', 'b'});
    expect(result['a']!.count, 0);
    expect(result['a']!.last, isNull);
    expect(result['a']!.isEmpty, isTrue);
  });

  test('activityFor counts and picks the most recent message per conversation', () async {
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'first', 100),
      message('m2', 'a', 'newest', 300),
      message('m3', 'a', 'middle', 200),
      message('m4', 'b', 'only b', 150),
    ]);
    final result = await repository.activityFor(<String>['a', 'b']);
    expect(result['a']!.count, 3);
    expect(result['a']!.last!.id, 'm2');
    expect(result['b']!.count, 1);
    expect(result['b']!.last!.body, 'only b');
  });

  test('activityFor breaks a time tie by the greater id', () async {
    final repository = repo(<G2dMessage>[
      message('aa', 'a', 'low id', 200),
      message('zz', 'a', 'high id', 200),
    ]);
    final result = await repository.activityFor(<String>['a']);
    expect(result['a']!.last!.id, 'zz');
  });

  test('activityFor ignores conversations that were not requested', () async {
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'in a', 100),
      message('m2', 'b', 'in b', 200),
    ]);
    final result = await repository.activityFor(<String>['a']);
    expect(result.keys, <String>['a']);
    expect(result['a']!.count, 1);
  });

  test('activityFor with no ids loads nothing and returns an empty map', () async {
    final repository = repo(<G2dMessage>[message('m1', 'a', 'x', 100)]);
    final result = await repository.activityFor(<String>[]);
    expect(result, isEmpty);
  });

  // --- conversation list widget ----------------------------------------------

  Future<void> pumpList(
    WidgetTester tester, {
    required List<G2dConversation> conversations,
    required List<G2dMessage> messages,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(initial: conversations),
          ),
          messageRepository: repo(messages),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a conversation with messages shows a preview, count and time',
      (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[
        message('m1', 'a', 'older text', 1000),
        message('m2', 'a', 'the newest line', 2000),
      ],
    );

    expect(find.byKey(const Key('conversation-preview-a')), findsOneWidget);
    expect(find.text('the newest line'), findsOneWidget);
    // The count is asserted; the timestamp is rendered in the device's local time, so only
    // its presence (not the exact digits) is checked here.
    expect(find.textContaining('2 messages'), findsOneWidget);
    expect(find.byKey(const Key('conversation-time-a')), findsOneWidget);
    expect(find.text('No messages yet'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a conversation with no messages is shown as empty',
      (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[],
    );

    expect(find.text('No messages yet'), findsOneWidget);
    expect(find.byKey(const Key('conversation-preview-a')), findsNothing);
  });

  testWidgets('a failed last message is marked not delivered',
      (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[
        message('m1', 'a', 'did not go', 1000,
            delivery: G2dDeliveryStatus.failed),
      ],
    );

    expect(find.byKey(const Key('conversation-status-a')), findsOneWidget);
    expect(find.text('Not delivered'), findsOneWidget);
  });

  testWidgets('an acknowledged last message is not marked not delivered',
      (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[
        message('m1', 'a', 'went out', 1000,
            delivery: G2dDeliveryStatus.receivedRemotelyUnverified),
      ],
    );

    expect(find.text('Not delivered'), findsNothing);
    expect(find.byKey(const Key('conversation-status-a')), findsNothing);
  });

  testWidgets('conversations are ordered by their most recent message',
      (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[
        conversation('a', 'Alpha'),
        conversation('b', 'Beta'),
      ],
      messages: <G2dMessage>[
        message('m1', 'a', 'older', 1000),
        message('m2', 'b', 'newer', 5000),
      ],
    );

    final double topB =
        tester.getRect(find.byKey(const Key('conversation-preview-b'))).top;
    final double topA =
        tester.getRect(find.byKey(const Key('conversation-preview-a'))).top;
    expect(topB, lessThan(topA));
  });

  testWidgets('the inbox refreshes when returning from a conversation',
      (WidgetTester tester) async {
    final messageRepository = repo(<G2dMessage>[]);
    await tester.pumpWidget(
      MaterialApp(
        initialRoute: AppRoutes.conversations,
        routes: <String, WidgetBuilder>{
          AppRoutes.conversations: (_) => ConversationListScreen(
                repository: G2dConversationRepository(
                  store: G2dInMemoryConversationStore(
                    initial: <G2dConversation>[conversation('a', 'Alpha')],
                  ),
                ),
                messageRepository: messageRepository,
              ),
          AppRoutes.conversationDetail: (_) => _StoringDetailScreen(
                onEnter: () =>
                    messageRepository.insert(message('m1', 'a', 'the reply', 2000)),
              ),
        },
      ),
    );
    await tester.pumpAndSettle();

    // Before opening the thread nothing is stored for it.
    expect(find.text('No messages yet'), findsOneWidget);
    expect(find.byKey(const Key('conversation-preview-a')), findsNothing);

    // Open the conversation: the detail screen stores a message, then pops back to the list.
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();

    // Returning re-reads stored activity, so the row now shows the new preview and count.
    expect(find.byKey(const Key('conversation-preview-a')), findsOneWidget);
    expect(find.text('the reply'), findsOneWidget);
    expect(find.textContaining('1 message'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failing activity read falls back without blanking the list',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository:
              G2dMessageRepository(store: _ThrowingMessageStore()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // The conversation is still shown; only the preview is unknown.
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.text('No messages yet'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // --- search ---------------------------------------------------------------

  test('conversationIdsMatching is case-insensitive, trims, and empty matches none',
      () async {
    final r = repo(<G2dMessage>[
      message('m1', 'a', 'Hello World', 100),
      message('m2', 'b', 'goodbye', 200),
    ]);
    expect(await r.conversationIdsMatching('WORLD'), <String>{'a'});
    expect(await r.conversationIdsMatching('  bye  '), <String>{'b'});
    expect(await r.conversationIdsMatching(''), isEmpty);
    expect(await r.conversationIdsMatching('   '), isEmpty);
  });

  test('conversationIdsMatching returns every conversation with a match',
      () async {
    final r = repo(<G2dMessage>[
      message('m1', 'a', 'apple pie', 100),
      message('m2', 'b', 'banana', 200),
      message('m3', 'a', 'pineapple', 300),
    ]);
    expect(await r.conversationIdsMatching('apple'), <String>{'a'});
  });

  testWidgets('search filters conversations by title', (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[
        conversation('a', 'Alpha'),
        conversation('b', 'Beta'),
      ],
      messages: <G2dMessage>[],
    );
    await tester.enterText(
        find.byKey(const Key('conversation-search')), 'bet');
    await tester.pumpAndSettle();
    expect(find.text('Beta'), findsOneWidget);
    expect(find.text('Alpha'), findsNothing);
  });

  testWidgets('search filters by stored message body', (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[
        conversation('a', 'Alpha'),
        conversation('b', 'Beta'),
      ],
      messages: <G2dMessage>[message('m1', 'a', 'secret token xyz', 100)],
    );
    await tester.enterText(
        find.byKey(const Key('conversation-search')), 'token');
    await tester.pumpAndSettle();
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.text('Beta'), findsNothing);
  });

  testWidgets('a search with no match shows an empty note', (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[],
    );
    await tester.enterText(
        find.byKey(const Key('conversation-search')), 'zzz');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-search-empty')), findsOneWidget);
    expect(find.text('Alpha'), findsNothing);
  });

  testWidgets('clearing the search restores all conversations',
      (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[
        conversation('a', 'Alpha'),
        conversation('b', 'Beta'),
      ],
      messages: <G2dMessage>[],
    );
    await tester.enterText(
        find.byKey(const Key('conversation-search')), 'bet');
    await tester.pumpAndSettle();
    expect(find.text('Alpha'), findsNothing);

    await tester.tap(find.byKey(const Key('conversation-search-clear')));
    await tester.pumpAndSettle();
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.text('Beta'), findsOneWidget);
  });

  testWidgets('a search burst coalesces to one scan and the newest query wins',
      (WidgetTester tester) async {
    final store = _RaceMessageStore();
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[
                conversation('c1', 'One'),
                conversation('c2', 'Two'),
              ],
            ),
          ),
          messageRepository: G2dMessageRepository(store: store),
        ),
      ),
    );
    await tester.pumpAndSettle();
    store.gate = true;
    await tester.enterText(
        find.byKey(const Key('conversation-search')), 'one');
    await tester.pump();
    await tester.enterText(
        find.byKey(const Key('conversation-search')), 'two');
    await tester.pump();
    // Coalescing: at most one body scan is in flight, not one per keystroke.
    expect(store.pending.length, 1);
    // The in-flight 'one' scan resolves; a single trailing scan for the newest term 'two' starts.
    store.pending[0].complete(<G2dMessage>[message('m1', 'c1', 'one', 1)]);
    await tester.pumpAndSettle();
    expect(store.pending.length, 2);
    store.pending[1].complete(<G2dMessage>[message('m2', 'c2', 'two', 1)]);
    await tester.pumpAndSettle();
    // The newest query ('two') decides the result; the stale 'one' match did not win.
    expect(find.text('Two'), findsOneWidget);
    expect(find.text('One'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a same-query search burst coalesces and keeps the newest result',
      (WidgetTester tester) async {
    final store = _RaceMessageStore();
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[
                conversation('c1', 'One'),
                conversation('c2', 'Two'),
              ],
            ),
          ),
          messageRepository: G2dMessageRepository(store: store),
        ),
      ),
    );
    await tester.pumpAndSettle();
    store.gate = true;
    // Type x, then xx, then back to x: the burst must not launch a scan per keystroke.
    await tester.enterText(find.byKey(const Key('conversation-search')), 'x');
    await tester.pump();
    await tester.enterText(find.byKey(const Key('conversation-search')), 'xx');
    await tester.pump();
    await tester.enterText(find.byKey(const Key('conversation-search')), 'x');
    await tester.pump();
    expect(store.pending.length, 1); // coalesced: one scan, not three
    // The 'x' scan resolves (both match); a single trailing scan for the newest 'x' runs.
    store.pending[0].complete(<G2dMessage>[
      message('m1', 'c1', 'x', 1),
      message('m2', 'c2', 'x', 1),
    ]);
    await tester.pumpAndSettle();
    store.pending[1].complete(<G2dMessage>[
      message('m1', 'c1', 'x', 1),
      message('m2', 'c2', 'x', 1),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('One'), findsOneWidget);
    expect(find.text('Two'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'clearing the search while a scan is in flight discards its result',
      (WidgetTester tester) async {
    final store = _RaceMessageStore();
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[
                conversation('c1', 'One'),
                conversation('c2', 'Two'),
              ],
            ),
          ),
          messageRepository: G2dMessageRepository(store: store),
        ),
      ),
    );
    await tester.pumpAndSettle();
    store.gate = true;
    await tester.enterText(
        find.byKey(const Key('conversation-search')), 'two');
    await tester.pump();
    expect(store.pending.length, 1);
    // Clear the search while the 'two' scan is still running.
    await tester.tap(find.byKey(const Key('conversation-search-clear')));
    await tester.pump();
    // The stale in-flight scan resolves now; it must not repopulate a filtered set.
    store.pending[0].complete(<G2dMessage>[message('m2', 'c2', 'two', 1)]);
    await tester.pumpAndSettle();
    // With the search cleared, every conversation is shown again.
    expect(find.text('One'), findsOneWidget);
    expect(find.text('Two'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a large inbox renders lazily without overflow, newest-first',
      (WidgetTester tester) async {
    final conversations = <G2dConversation>[
      for (var i = 0; i < 150; i++) conversation('c$i', 'Conversation $i'),
    ];
    final messages = <G2dMessage>[
      for (var i = 0; i < 150; i++) ...<G2dMessage>[
        message('m${i}a', 'c$i', 'short body $i', 1000 + i),
        message(
          'm${i}b',
          'c$i',
          'A deliberately long preview body meant to exercise truncation and ellipsis '
              'behaviour across many rows in a large conversation list on a narrow screen.',
          2000 + i,
        ),
      ],
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(initial: conversations),
          ),
          messageRepository: repo(messages),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // Lazy building: only a small window of the 150 rows is built, so a large list stays
    // responsive. The newest conversation (c149, latest message time) leads the list.
    final built = find.byType(ListTile).evaluate().length;
    expect(built, greaterThan(0));
    expect(built, lessThan(150));
    expect(find.byKey(const Key('conversation-c149')), findsOneWidget);
  });

  // --- unread tracking --------------------------------------------------------

  test('activityFor counts only incoming messages newer than the watermark', () async {
    final r = repo(<G2dMessage>[
      message('m1', 'a', 'outgoing', 1000), // outgoing → never unread
      message('m2', 'a', 'old incoming', 1500, incoming: true), // <= watermark
      message('m3', 'a', 'new incoming', 2500, incoming: true), // > watermark
      message('m4', 'a', 'newer incoming', 3000, incoming: true), // > watermark
    ]);
    final result = await r.activityFor(<String>['a'], lastReadMillis: {'a': 2000});
    expect(result['a']!.count, 4);
    expect(result['a']!.unread, 2);
    expect(result['a']!.hasUnread, isTrue);
  });

  test('activityFor with no watermark treats every incoming message as unread', () async {
    final r = repo(<G2dMessage>[
      message('m1', 'a', 'a', 1000, incoming: true),
      message('m2', 'a', 'b', 2000, incoming: true),
      message('m3', 'a', 'c', 3000), // outgoing
    ]);
    final result = await r.activityFor(<String>['a']);
    expect(result['a']!.unread, 2);
  });

  test('a conversation record without a read field decodes as fully read (no migration)', () {
    final map = <String, Object?>{
      'version': 1,
      'id': 'a',
      'title': 'Alpha',
      'createdAtMillis': 1000,
      'lastActivityMillis': 1000,
    };
    final c = G2dConversation.fromMap(map);
    expect(c.lastReadMillis, 1000); // defaults to last activity
    expect(c.withLastRead(500), same(c)); // never moves backwards
    expect(c.withLastRead(2000).lastReadMillis, 2000);
  });

  test('a message record without an incoming field decodes as outgoing', () {
    final map = <String, Object?>{
      'version': 1,
      'id': 'm1',
      'conversationId': 'a',
      'body': 'hi',
      'createdAtMillis': 1000,
      'localStatus': 'stored_locally',
    };
    final m = G2dMessage.fromMap(map);
    expect(m.incoming, isFalse);
  });

  testWidgets('a conversation with unread incoming shows a badge and a bold title',
      (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[
        message('in1', 'a', 'hello there', 2000, incoming: true),
        message('in2', 'a', 'and again', 3000, incoming: true),
      ],
    );
    expect(find.byKey(const Key('conversation-unread-a')), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    // Bold title signals unread.
    final Text title = tester.widget(find.byKey(const Key('conversation-title-a')));
    expect((title.style?.fontWeight ?? FontWeight.normal) != FontWeight.normal, isTrue);
  });

  testWidgets('a fully-read conversation shows no unread badge',
      (WidgetTester tester) async {
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha', lastReadMillis: 3000)],
      messages: <G2dMessage>[
        message('in1', 'a', 'hello there', 2000, incoming: true),
      ],
    );
    expect(find.byKey(const Key('conversation-unread-a')), findsNothing);
    final Text title = tester.widget(find.byKey(const Key('conversation-title-a')));
    expect(title.style?.fontWeight, isNot(FontWeight.bold));
  });

  testWidgets('opening a conversation clears its unread badge on return',
      (WidgetTester tester) async {
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[conversation('a', 'Alpha')],
      ),
    );
    final msgRepo = repo(<G2dMessage>[
      message('in1', 'a', 'hello there', 2000, incoming: true),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        initialRoute: AppRoutes.conversations,
        routes: <String, WidgetBuilder>{
          AppRoutes.conversations: (_) => ConversationListScreen(
                repository: convRepo,
                messageRepository: msgRepo,
              ),
          AppRoutes.conversationDetail: (BuildContext context) {
            final String id =
                ModalRoute.of(context)!.settings.arguments! as String;
            return ConversationDetailScreen(
              conversationId: id,
              conversationRepository: convRepo,
              messageRepository: msgRepo,
            );
          },
        },
      ),
    );
    await tester.pumpAndSettle();

    // Unread before opening.
    expect(find.byKey(const Key('conversation-unread-a')), findsOneWidget);

    // Open the thread (marks its existing messages read), then go back.
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Returning reflects the updated read state.
    expect(find.byKey(const Key('conversation-unread-a')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('body-search results refresh after returning from a conversation',
      (WidgetTester tester) async {
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[conversation('a', 'Alpha')],
      ),
    );
    final msgRepo = repo(<G2dMessage>[
      message('m1', 'a', 'secret token', 100),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        initialRoute: AppRoutes.conversations,
        routes: <String, WidgetBuilder>{
          AppRoutes.conversations: (_) => ConversationListScreen(
                repository: convRepo,
                messageRepository: msgRepo,
              ),
          AppRoutes.conversationDetail: (BuildContext context) {
            final String id =
                ModalRoute.of(context)!.settings.arguments! as String;
            return ConversationDetailScreen(
              conversationId: id,
              conversationRepository: convRepo,
              messageRepository: msgRepo,
            );
          },
        },
      ),
    );
    await tester.pumpAndSettle();

    // 'token' matches Alpha only via its message body.
    await tester.enterText(
        find.byKey(const Key('conversation-search')), 'token');
    await tester.pumpAndSettle();
    expect(find.text('Alpha'), findsOneWidget);

    // Open Alpha and delete the matching message.
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('message-delete-m1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('message-delete-confirm')));
    await tester.pumpAndSettle();

    // Returning must recompute the body match against the updated store: with 'token' gone,
    // Alpha is no longer a result and the empty note shows (previously it stayed listed).
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Alpha'), findsNothing);
    expect(find.byKey(const Key('conversation-search-empty')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // --- accessibility semantics ------------------------------------------------

  testWidgets('unread count is announced meaningfully to assistive technology',
      (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    await pumpList(
      tester,
      conversations: <G2dConversation>[
        conversation('a', 'Alpha', lastReadMillis: 1000),
      ],
      messages: <G2dMessage>[
        message('in1', 'a', 'hello', 3000, incoming: true),
        message('in2', 'a', 'there', 4000, incoming: true),
      ],
    );
    // The row's merged semantics must say "2 unread messages", not a bare ambiguous "2".
    final label = tester.getSemantics(find.byKey(const Key('conversation-a'))).label;
    expect(label, contains('2 unread messages'));
    handle.dispose();
  });

  testWidgets('clear-search control exposes an accessible name',
      (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[],
    );
    await tester.enterText(find.byKey(const Key('conversation-search')), 'zzz');
    await tester.pumpAndSettle();
    // Previously the icon button had no semantic label at all (announced as an unlabeled button).
    final node = tester.getSemantics(find.byKey(const Key('conversation-search-clear')));
    expect(node.tooltip, 'Clear search');
    handle.dispose();
  });

  // --- detail screen honesty --------------------------------------------------

  test('deleting a message recounts unread and refreshes the preview', () async {
    final r = repo(<G2dMessage>[
      message('in1', 'a', 'first', 2000, incoming: true),
      message('in2', 'a', 'second', 3000, incoming: true),
    ]);
    var act = await r.activityFor(<String>['a'], lastReadMillis: {'a': 1000});
    expect(act['a']!.unread, 2);
    expect(act['a']!.last!.id, 'in2');

    await r.delete('in2');
    act = await r.activityFor(<String>['a'], lastReadMillis: {'a': 1000});
    expect(act['a']!.count, 1);
    expect(act['a']!.unread, 1);
    expect(act['a']!.last!.id, 'in1'); // preview uses the remaining message
  });

  test('cancel drops a pending send so a later ack does not recreate a deleted message',
      () async {
    final repository = repo(<G2dMessage>[]);
    final transport = _StreamTransport(); // ready; send -> accepted
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
      ackTimeout: const Duration(seconds: 20),
      retryDelay: Duration.zero,
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });

    final G2dMessage stored = await delivery.send('hello');
    expect(
      (await repository.listFor('a')).single.deliveryStatus,
      G2dDeliveryStatus.transportAccepted,
    );
    final int sendsBefore = transport.sendCalls;

    // User deletes it locally; the in-flight send is dropped.
    await repository.delete(stored.id);
    delivery.cancel(stored.id);

    // A late ack for the deleted, cancelled message arrives.
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeAck(
        messageId: stored.id,
        conversationId: 'a',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(await repository.listFor('a'), isEmpty); // never recreated
    expect(transport.sendCalls, sendsBefore); // never resubmitted
  });

  testWidgets('deleting the newest message keeps the remaining order',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'older', 1000),
      message('m2', 'a', 'newest', 2000),
    ]);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.unavailable),
      conversationId: 'a',
    );
    addTearDown(delivery.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('older'), findsOneWidget);
    expect(find.text('newest'), findsOneWidget);

    await tester.tap(find.byKey(const Key('message-delete-m2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('message-delete-confirm')));
    await tester.pumpAndSettle();

    expect(find.text('newest'), findsNothing);
    expect(find.text('older'), findsOneWidget);
    final remaining = await repository.listFor('a');
    expect(remaining, hasLength(1));
    expect(remaining.single.id, 'm1');
    expect(tester.takeException(), isNull);
  });

  // --- copy to clipboard (STEP 7) --------------------------------------------

  Future<void> pumpDetailOnly(
    WidgetTester tester,
    G2dMessageRepository repository,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  // Installs a clipboard mock and returns a getter for the last text copied. Without a mock
  // handler, Clipboard.setData/getData never resolve in flutter_test.
  String Function() mockClipboard(WidgetTester tester) {
    String last = '';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          last =
              ((call.arguments as Map<Object?, Object?>)['text'] ?? '') as String;
        }
        return null;
      },
    );
    return () => last;
  }

  testWidgets('a Copy action is available for both incoming and outgoing messages',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      message('out1', 'a', 'mine', 1000),
      message('in1', 'a', 'theirs', 2000, incoming: true),
    ]);
    await pumpDetailOnly(tester, repository);
    expect(find.byKey(const Key('message-copy-out1')), findsOneWidget);
    expect(find.byKey(const Key('message-copy-in1')), findsOneWidget);
  });

  testWidgets('copying puts the exact body on the clipboard and confirms',
      (WidgetTester tester) async {
    final copied = mockClipboard(tester);
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'سلام 🌟 line1\nline2', 1000),
    ]);
    await pumpDetailOnly(tester, repository);

    await tester.tap(find.byKey(const Key('message-copy-m1')));
    await tester.pumpAndSettle();

    expect(copied(), 'سلام 🌟 line1\nline2'); // Unicode + emoji + multiline preserved
    expect(find.text('Message copied'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('copying does not delete the message or change its delivery status',
      (WidgetTester tester) async {
    final copied = mockClipboard(tester);
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'keep me', 1000,
          delivery: G2dDeliveryStatus.transportAccepted),
    ]);
    await pumpDetailOnly(tester, repository);

    await tester.tap(find.byKey(const Key('message-copy-m1')));
    await tester.pumpAndSettle();

    expect(copied(), 'keep me');
    expect(find.text('keep me'), findsOneWidget); // still shown
    final after = await repository.listFor('a');
    expect(after, hasLength(1));
    expect(after.single.deliveryStatus, G2dDeliveryStatus.transportAccepted);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a clipboard failure shows an honest notice, never a false success',
      (WidgetTester tester) async {
    // A platform clipboard write can fail. The copy action must not throw an uncaught async
    // error nor claim success — it reports the failure honestly. (STEP 44)
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'unavailable', message: 'clipboard failed');
        }
        return null;
      },
    );
    final repository = repo(<G2dMessage>[message('m1', 'a', 'copy me', 1000)]);
    await pumpDetailOnly(tester, repository);

    await tester.tap(find.byKey(const Key('message-copy-m1')));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('Message copied'), findsNothing); // no false success
    expect(find.textContaining('Could not copy the message'), findsOneWidget); // honest failure
    expect(find.text('copy me'), findsOneWidget); // message untouched
    expect(tester.takeException(), isNull); // no uncaught async error
  });

  // --- timestamp readability (STEP 8) ----------------------------------------

  Future<void> pumpDetailWithTime(
    WidgetTester tester,
    G2dMessageRepository repository, {
    bool use24 = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (BuildContext context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: use24),
            child: ConversationDetailScreen(
              conversationId: 'a',
              conversationRepository: G2dConversationRepository(
                store: G2dInMemoryConversationStore(
                  initial: <G2dConversation>[conversation('a', 'Alpha')],
                ),
              ),
              messageRepository: repository,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('an earlier message shows a localized date and a 24-hour time',
      (WidgetTester tester) async {
    final when = DateTime(2020, 1, 2, 15, 30);
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'body', when.millisecondsSinceEpoch),
    ]);
    await pumpDetailWithTime(tester, repository, use24: true);
    final label = tester.widget<Text>(find.textContaining('Saved on this device'));
    expect(label.data, contains('2020')); // date shown for an earlier message
    expect(label.data, contains('15:30')); // 24-hour time honoured
  });

  testWidgets('an earlier message honours the 12-hour preference',
      (WidgetTester tester) async {
    final when = DateTime(2020, 1, 2, 15, 30);
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'body', when.millisecondsSinceEpoch),
    ]);
    await pumpDetailWithTime(tester, repository, use24: false);
    final label = tester.widget<Text>(find.textContaining('Saved on this device'));
    expect(label.data, contains('3:30'));
    expect(label.data, contains('PM')); // 12-hour AM/PM honoured
  });

  testWidgets('a message created today shows the time without a date',
      (WidgetTester tester) async {
    final now = DateTime.now();
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'body', now.millisecondsSinceEpoch),
    ]);
    await pumpDetailWithTime(tester, repository, use24: true);
    final label = tester.widget<Text>(find.textContaining('Saved on this device'));
    expect(label.data, contains(':')); // a time is shown
    expect(label.data, isNot(contains(now.year.toString()))); // no date for today
  });

  testWidgets('both incoming and outgoing messages display a timestamp',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      message('out1', 'a', 'mine', DateTime(2020, 1, 2, 9, 0).millisecondsSinceEpoch),
      message('in1', 'a', 'theirs',
          DateTime(2020, 1, 3, 9, 0).millisecondsSinceEpoch, incoming: true),
    ]);
    await pumpDetailWithTime(tester, repository, use24: true);
    // Both earlier messages render their stored date.
    expect(find.textContaining('2020'), findsNWidgets(2));
  });

  // --- inbox timestamp consistency (STEP 9) ----------------------------------

  Future<void> pumpListWithTime(
    WidgetTester tester, {
    required List<G2dConversation> conversations,
    required List<G2dMessage> messages,
    bool use24 = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: use24),
          child: child!,
        ),
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(initial: conversations),
          ),
          messageRepository: repo(messages),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('inbox row shows a localized date and 24-hour time for an earlier message',
      (WidgetTester tester) async {
    final when = DateTime(2020, 1, 2, 15, 30);
    await pumpListWithTime(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[message('m1', 'a', 'body', when.millisecondsSinceEpoch)],
      use24: true,
    );
    final row = tester.widget<Text>(find.byKey(const Key('conversation-time-a')));
    expect(row.data, contains('2020')); // date shown for earlier
    expect(row.data, contains('15:30')); // 24-hour time honoured
  });

  testWidgets('inbox row honours the 12-hour preference', (WidgetTester tester) async {
    final when = DateTime(2020, 1, 2, 15, 30);
    await pumpListWithTime(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[message('m1', 'a', 'body', when.millisecondsSinceEpoch)],
      use24: false,
    );
    final row = tester.widget<Text>(find.byKey(const Key('conversation-time-a')));
    expect(row.data, contains('3:30'));
    expect(row.data, contains('PM'));
  });

  testWidgets('inbox row shows time without a date for a today message',
      (WidgetTester tester) async {
    final now = DateTime.now();
    await pumpListWithTime(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[message('m1', 'a', 'body', now.millisecondsSinceEpoch)],
      use24: true,
    );
    final row = tester.widget<Text>(find.byKey(const Key('conversation-time-a')));
    expect(row.data, contains(':'));
    expect(row.data, isNot(contains(now.year.toString())));
  });

  // --- accessibility semantics (STEP 12) -------------------------------------

  bool semanticsMatches(Widget w, {String? label, bool? button}) {
    if (w is! Semantics) return false;
    if (label != null && w.properties.label != label) return false;
    if (button != null && w.properties.button != button) return false;
    return true;
  }

  testWidgets('incoming and outgoing messages expose distinct direction semantics',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      message('out1', 'a', 'mine', 1000),
      message('in1', 'a', 'theirs', 2000, incoming: true),
    ]);
    await pumpDetailOnly(tester, repository);
    expect(
      find.byWidgetPredicate((Widget w) => semanticsMatches(w, label: 'Sent message')),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
          (Widget w) => semanticsMatches(w, label: 'Received message')),
      findsOneWidget,
    );
  });

  testWidgets('copy and delete expose distinct action labels', (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[message('m1', 'a', 'body', 1000)]);
    await pumpDetailOnly(tester, repository);
    expect(find.byTooltip('Copy message'), findsOneWidget);
    expect(find.byTooltip('Delete message'), findsOneWidget);
  });

  testWidgets('the new-message pill is an actionable button announcing its count',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      for (var i = 0; i < 30; i++) message('m$i', 'a', 'body $i', 1000 + i),
    ]);
    final transport = _StreamTransport();
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 2000));
    await tester.pumpAndSettle();
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'in1',
        conversationId: 'a',
        body: 'a new arrival',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('new-messages-indicator')), findsOneWidget);
    expect(
      find.byWidgetPredicate((Widget w) => semanticsMatches(
            w,
            label: 'Jump to 1 new message',
            button: true,
          )),
      findsOneWidget,
    );
  });

  // --- layout resilience under accessibility settings (STEP 14) --------------

  testWidgets('detail layout survives 2x text scale on a narrow phone viewport',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final repository = repo(<G2dMessage>[
      message('m1', 'a',
          'a fairly long outgoing message body that should wrap and stay readable at large scale',
          1000),
      message('in1', 'a', 'received text سلام', 2000, incoming: true),
    ]);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.unavailable),
      conversationId: 'a',
    );
    addTearDown(delivery.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(2.0)),
          child: child!,
        ),
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'detail layout survives 3x text scale with the keyboard open on a short viewport',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final repository = repo(<G2dMessage>[
      message('m1', 'a',
          'outgoing body that is quite long so it must wrap and stay readable at very large scale',
          1000,
          delivery: G2dDeliveryStatus.failed),
      message('in1', 'a', 'دریافتی متن incoming rtl', 2000,
          incoming: true, delivery: G2dDeliveryStatus.receivedRemotelyUnverified),
    ]);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.accepted),
      conversationId: 'a',
    );
    addTearDown(delivery.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(3.0)),
          child: child!,
        ),
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[
                conversation(
                    'a', 'A very long conversation title that must fit the app bar'),
              ],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // Scroll the message tiles fully into view so layout is actually exercised, not skipped.
    for (var i = 0;
        i < 4 && find.byKey(const Key('message-m1')).evaluate().isEmpty;
        i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -120));
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
    // Open the keyboard on the short viewport: the composer must stay usable and the body
    // Column must not overflow (previously a 48px vertical RenderFlex overflow pushed the
    // Save/Send controls off-screen).
    tester.view.viewInsets = FakeViewPadding(bottom: 260);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // The composer input and both action controls remain present and reachable.
    expect(find.byKey(const Key('message-field')), findsOneWidget);
    expect(find.byKey(const Key('message-save')), findsOneWidget);
    expect(find.byKey(const Key('message-send')), findsOneWidget);
  });

  testWidgets('rapid repeated Save taps submit exactly one message',
      (WidgetTester tester) async {
    final store = _GatedMessageStore();
    final repository = G2dMessageRepository(store: store);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
        ),
      ),
    );
    await tester.pumpAndSettle();
    store.gate = Completer<void>();
    await tester.enterText(find.byKey(const Key('message-field')), 'Hello');
    await tester.tap(find.byKey(const Key('message-save')));
    await tester.pump(); // first append now pending on the gated write
    await tester.tap(find.byKey(const Key('message-save'))); // rapid second tap
    await tester.pump();
    store.gate!.complete();
    await tester.pumpAndSettle();
    final stored = await repository.listFor('a');
    expect(stored.length, 1);
    expect(stored.single.body, 'Hello');
    expect(store.saveCount, 1);
  });

  testWidgets('text typed while a save is pending is not discarded',
      (WidgetTester tester) async {
    final store = _GatedMessageStore();
    final repository = G2dMessageRepository(store: store);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
        ),
      ),
    );
    await tester.pumpAndSettle();
    store.gate = Completer<void>();
    await tester.enterText(find.byKey(const Key('message-field')), 'Hello');
    await tester.tap(find.byKey(const Key('message-save')));
    await tester.pump(); // append pending on the gated write
    // The user keeps typing while the write is in flight.
    await tester.enterText(find.byKey(const Key('message-field')), 'Hello World');
    store.gate!.complete();
    await tester.pumpAndSettle();
    final stored = await repository.listFor('a');
    expect(stored.single.body, 'Hello'); // only the submitted text was stored
    final field = tester.widget<TextField>(find.byKey(const Key('message-field')));
    expect(field.controller?.text, ' World'); // text typed during the write is preserved
  });

  testWidgets('empty conversation detail does not overflow at 1x on a narrow phone',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repo(<G2dMessage>[]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // The empty state is actually visible and the body Column does not overflow (previously
    // the local-only note and the message area split the free space equally, starving the
    // empty state and overflowing it by ~28px).
    expect(find.byKey(const Key('conversation-detail-empty')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'a very long unbroken message body at 3x does not overflow the detail screen',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final long = 'a' * 800; // single unbroken token, forces wrapping
    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(3.0)),
          child: child!,
        ),
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repo(<G2dMessage>[message('mb', 'a', long, 1000)]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // The message renders and nothing overflows: the shrinkable note is weighted below the
    // list so an extreme text scale cannot push the body Column past its bounds.
    expect(find.byKey(const Key('message-mb')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'inbox survives 2x text scale on a narrow viewport with unread + failed last message',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(2.0)),
          child: child!,
        ),
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[
                conversation('a', 'A very long conversation title that must wrap cleanly'),
              ],
            ),
          ),
          messageRepository: repo(<G2dMessage>[
            message('m1', 'a', 'older incoming line', 2000, incoming: true),
            message('m2', 'a',
                'پیش‌نمایش طولی 1234 with additional text to force wrapping at large scale',
                3000,
                incoming: true,
                delivery: G2dDeliveryStatus.failed),
          ]),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // No layout exception at 2x on a narrow phone viewport.
    expect(tester.takeException(), isNull);
    // Bring the conversation row into view (at 2x it may sit below the fold).
    for (var i = 0;
        i < 6 && find.byKey(const Key('conversation-a')).evaluate().isEmpty;
        i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -140));
      await tester.pumpAndSettle();
    }
    await tester.drag(find.byType(ListView), const Offset(0, -140));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // The conversation is still rendered and its row (tap target) present.
    expect(find.byKey(const Key('conversation-title-a')), findsOneWidget);
    expect(find.byKey(const Key('conversation-a')), findsOneWidget);
    // Unread state is represented.
    expect(find.byKey(const Key('conversation-unread-a')), findsOneWidget);
    // Failed delivery state is represented.
    expect(find.text('Not delivered'), findsOneWidget);
    // Search field remains rendered/usable.
    expect(find.byKey(const Key('conversation-search')), findsOneWidget);
  });

  // --- detail screen honesty --------------------------------------------------

  testWidgets('detail screen with a transport wired does not claim "never sent"',
      (WidgetTester tester) async {
    final delivery = G2dMessageDelivery(
      repository: repo(<G2dMessage>[]),
      transport: _FakeTransport(),
      conversationId: 'a',
    );
    addTearDown(delivery.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repo(<G2dMessage>[]),
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('conversation-detail-transport-note')),
        findsOneWidget);
    expect(find.byKey(const Key('conversation-detail-local-only')),
        findsNothing);
    expect(find.textContaining('never sent'), findsNothing);
    // Still honest: no secure/confirmed claim.
    expect(find.textContaining('encrypted'), findsWidgets);
  });

  testWidgets('detail screen without a transport keeps the local-only banner',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repo(<G2dMessage>[]),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('conversation-detail-local-only')),
        findsOneWidget);
    expect(find.byKey(const Key('conversation-detail-transport-note')),
        findsNothing);
  });

  // --- retry a failed message (wires the existing G2dMessageDelivery.retry) --

  Future<void> pumpDetailWithDelivery(
    WidgetTester tester, {
    required G2dMessageRepository repository,
    required G2dMessageTransport transport,
  }) async {
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
    );
    addTearDown(delivery.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a failed message offers Retry and re-sends under the same id',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'did not go', 1000,
          delivery: G2dDeliveryStatus.failed),
    ]);
    // A transport that stays unavailable, with the bounded retry reduced to a single
    // immediate attempt, so the retry path runs to a terminal state and leaves no live
    // timer behind at test teardown.
    final transport = _ControlledTransport(
      ready: true,
      result: G2dSendResult.unavailable,
    );
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
      maxSendAttempts: 1,
      retryDelay: Duration.zero,
    );
    addTearDown(delivery.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // A failed message surfaces the retry affordance.
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget);

    await tester.tap(find.byKey(const Key('message-retry-m1')));
    await tester.pumpAndSettle();

    // Retry re-submitted the SAME logical id through the transport, and created no second
    // message: the local copy is preserved and deduplicated on the original id.
    expect(transport.sendCalls, greaterThanOrEqualTo(1));
    final after = await repository.listFor('a');
    expect(after.length, 1);
    expect(after.single.id, 'm1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a delivered message shows no Retry affordance',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'went out', 1000,
          delivery: G2dDeliveryStatus.receivedRemotelyUnverified),
    ]);
    await pumpDetailWithDelivery(
      tester,
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.accepted),
    );

    expect(find.byKey(const Key('message-retry-m1')), findsNothing);
  });

  testWidgets('a local-only (no transport) failed message shows no Retry',
      (WidgetTester tester) async {
    // No delivery wired: nothing can be retried, so the affordance must not appear even
    // for a message carried a failed status.
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repo(<G2dMessage>[
            message('m1', 'a', 'did not go', 1000,
                delivery: G2dDeliveryStatus.failed),
          ]),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('message-retry-m1')), findsNothing);
  });

  // --- STEP 98: stranded pendingTransport / transportAccepted recovery --------

  testWidgets('a stranded pendingTransport message offers Retry (no live record)',
      (WidgetTester tester) async {
    // Persisted pendingTransport but the freshly built delivery never adopted it (screen was
    // reopened): it is stranded with no live timer, so the gate must offer Retry.
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'queued', 1000,
          delivery: G2dDeliveryStatus.pendingTransport),
    ]);
    await pumpDetailWithDelivery(
      tester,
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.accepted),
    );
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget);
  });

  testWidgets('a stranded transportAccepted message offers Retry (no live record)',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'handed off, ack lost', 1000,
          delivery: G2dDeliveryStatus.transportAccepted),
    ]);
    await pumpDetailWithDelivery(
      tester,
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.accepted),
    );
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget);
  });

  testWidgets('a stranded transportAccepted Retry tap re-sends the same id+conversation with no duplicate',
      (WidgetTester tester) async {
    // STEP 100: exercise the ACTUAL click path (a visible button is not enough). Tapping Retry on a
    // stranded transportAccepted record must invoke the retry flow, emit an envelope carrying the
    // SAME message id and conversation id, and create no second stored row.
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'handed off, ack lost', 1000,
          delivery: G2dDeliveryStatus.transportAccepted),
    ]);
    final transport = _ControlledTransport(
        ready: true, result: G2dSendResult.accepted);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
      ackTimeout: const Duration(seconds: 30), // stays live after the re-send
    );
    var disposed = false;
    addTearDown(() {
      if (!disposed) delivery.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget); // stranded -> button shown

    await tester.tap(find.byKey(const Key('message-retry-m1'))); // exercise the action
    await tester.pumpAndSettle();

    expect(transport.sendCalls, greaterThanOrEqualTo(1)); // retry flow ran
    final messageFrames = transport.sent
        .map(G2dMessageEnvelopeCodec.decode)
        .where((e) => !e.isAck)
        .toList();
    expect(
      messageFrames.any((e) => e.messageId == 'm1' && e.conversationId == 'a'),
      isTrue, // same id AND same conversation on the re-sent envelope
    );
    final after = await repository.listFor('a');
    expect(after.length, 1); // no second stored message
    expect(after.single.id, 'm1');
    expect(tester.takeException(), isNull);
    delivery.dispose();
    disposed = true;
  });

  testWidgets('a LIVE transportAccepted record shows no Retry (attempt-cap guard)',
      (WidgetTester tester) async {
    // A record this delivery is actively tracking (in _pending, awaiting ack) must NOT offer a
    // manual Retry, so a press can never reset its bounded attempt counter.
    final repository = repo(<G2dMessage>[]);
    final transport =
        _ControlledTransport(ready: true, result: G2dSendResult.accepted);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
      ackTimeout: const Duration(seconds: 30), // stays live awaiting ack
    );
    var disposed = false;
    addTearDown(() {
      if (!disposed) delivery.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final stored = await delivery.send('live awaiting ack');
    await tester.pumpAndSettle();
    final m =
        (await repository.listFor('a')).firstWhere((x) => x.id == stored.id);
    expect(m.deliveryStatus, G2dDeliveryStatus.transportAccepted);
    expect(delivery.isLive(stored.id), isTrue);
    expect(find.byKey(Key('message-retry-${stored.id}')), findsNothing);
    delivery.dispose(); // cancel the live ack timer before the framework's timer check
    disposed = true;
  });

  testWidgets('Retry on a stranded pendingTransport re-sends the same id with no duplicate',
      (WidgetTester tester) async {
    // Recovery path: tapping Retry drives delivery.retry(id) -> _submitNew, which re-sends the
    // SAME logical id. Receiver-side dedup (identity-based) means no second row is created.
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'queued', 1000,
          delivery: G2dDeliveryStatus.pendingTransport),
    ]);
    final transport = _ControlledTransport(
        ready: true, result: G2dSendResult.accepted);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
      ackTimeout: const Duration(seconds: 30),
    );
    var disposed = false;
    addTearDown(() {
      if (!disposed) delivery.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget);
    await tester.tap(find.byKey(const Key('message-retry-m1')));
    await tester.pumpAndSettle();
    expect(transport.sendCalls, greaterThanOrEqualTo(1)); // re-submitted
    final after = await repository.listFor('a');
    expect(after.length, 1); // no duplicate row
    expect(after.single.id, 'm1'); // same id preserved
    expect(tester.takeException(), isNull);
    delivery.dispose(); // cancel the live ack timer before the framework's timer check
    disposed = true;
  });

  testWidgets('a stale Retry tap on a now-live record is ignored (click-time guard)',
      (WidgetTester tester) async {
    // STEP 99: the render gate hides Retry for a live record, but a frame can be stale. Prove the
    // CLICK path itself re-checks liveness: if the record became live after the button was painted,
    // tapping it must NOT call delivery.retry again (which would reset the bounded attempt counter).
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'queued', 1000,
          delivery: G2dDeliveryStatus.pendingTransport),
    ]);
    final transport = _ControlledTransport(
        ready: true, result: G2dSendResult.accepted);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
      ackTimeout: const Duration(seconds: 30), // stays live awaiting ack
    );
    var disposed = false;
    addTearDown(() {
      if (!disposed) delivery.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget); // stranded -> painted

    // Make the record live WITHOUT rebuilding the tree: adopt it via a direct retry (one send), so
    // the painted button is now stale.
    await delivery.retry('m1');
    expect(delivery.isLive('m1'), isTrue); // now live in _pending (transportAccepted, ack timer)
    final callsAfterAdopt = transport.sendCalls; // 1 send already happened (the direct retry)

    // A real tap on the stale button must be ignored by the click-time isLive re-check.
    await tester.tap(find.byKey(const Key('message-retry-m1')));
    await tester.pump(); // process the tap's _retryMessage start (no settle, tree not rebuilt yet)
    expect(transport.sendCalls, callsAfterAdopt); // unchanged: the stale press was a no-op
    final m = (await repository.listFor('a')).firstWhere((x) => x.id == 'm1');
    expect(m.deliveryStatus, G2dDeliveryStatus.transportAccepted); // not re-driven/reset
    delivery.dispose();
    disposed = true;
  });

  // --- STEP 104: direction accessibility + end-to-end reopen stranded retry ----

  testWidgets('message direction is exposed to accessibility as Received/Sent',
      (WidgetTester tester) async {
    // Assert the labels are present in the SEMANTICS TREE (not just source strings), via the
    // existing message-direction-<id> identifier.
    final repository = repo(<G2dMessage>[
      message('in1', 'a', 'from a peer', 1000, incoming: true),
      message('out1', 'a', 'from me', 1001, incoming: false),
    ]);
    final handle = tester.ensureSemantics();
    await pumpDetailWithDelivery(
      tester,
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.accepted),
    );
    expect(
      tester.getSemantics(find.byKey(const Key('message-direction-in1'))).label,
      contains('Received message'),
    );
    expect(
      tester.getSemantics(find.byKey(const Key('message-direction-out1'))).label,
      contains('Sent message'),
    );
    handle.dispose();
  });

  testWidgets('a stranded message survives close+reopen and Retry reuses id+conversation with no duplicate',
      (WidgetTester tester) async {
    // Exercises the practical recovery journey through real navigation: open -> see Retry ->
    // back to the list -> reopen -> still present + Retry -> tap -> same id/conversation, 1 row.
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[conversation('a', 'Alpha')],
      ),
    );
    final msgRepo = repo(<G2dMessage>[
      message('m1', 'a', 'queued', 1000,
          delivery: G2dDeliveryStatus.pendingTransport),
    ]);
    final transport = _ControlledTransport(
        ready: true, result: G2dSendResult.accepted);
    G2dMessageDelivery? currentDelivery; // the delivery of the currently-open detail screen
    await tester.pumpWidget(
      MaterialApp(
        initialRoute: AppRoutes.conversations,
        routes: <String, WidgetBuilder>{
          AppRoutes.conversations: (_) => ConversationListScreen(
                repository: convRepo,
                messageRepository: msgRepo,
              ),
          AppRoutes.conversationDetail: (BuildContext context) {
            final String id =
                ModalRoute.of(context)!.settings.arguments! as String;
            // A fresh delivery per open (models the per-screen scope with an empty _pending).
            final delivery = G2dMessageDelivery(
              repository: msgRepo,
              transport: transport,
              conversationId: id,
              ackTimeout: const Duration(seconds: 30),
            );
            currentDelivery = delivery;
            return ConversationDetailScreen(
              conversationId: id,
              conversationRepository: convRepo,
              messageRepository: msgRepo,
              delivery: delivery,
            );
          },
        },
      ),
    );
    await tester.pumpAndSettle();

    // Open Alpha: the stranded pendingTransport message exposes Retry.
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget);

    // Close back to the list, then reopen the same conversation.
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();

    // The persisted message is still present and still retryable after reopen.
    expect(find.byKey(const Key('message-m1')), findsOneWidget);
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget);

    // Tap Retry on the reopened screen: reuses the same id/conversation, creates no duplicate.
    await tester.tap(find.byKey(const Key('message-retry-m1')));
    await tester.pumpAndSettle();
    expect(transport.sendCalls, greaterThanOrEqualTo(1));
    final frames = transport.sent
        .map(G2dMessageEnvelopeCodec.decode)
        .where((e) => !e.isAck)
        .toList();
    expect(
      frames.any((e) => e.messageId == 'm1' && e.conversationId == 'a'),
      isTrue, // same id + same conversation on the re-sent envelope
    );
    final after = await msgRepo.listFor('a');
    expect(after.length, 1); // no second stored row
    expect(after.single.id, 'm1');
    expect(tester.takeException(), isNull);
    currentDelivery?.dispose();
  });

  testWidgets('detail screen opens scrolled to the newest message',
      (WidgetTester tester) async {
    final msgs = <G2dMessage>[
      for (var i = 0; i < 30; i++) message('m$i', 'a', 'body $i', 1000 + i),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repo(msgs),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // The newest message is on screen; the oldest has scrolled out of the built window,
    // so opening a thread lands at the latest message like a messenger should.
    expect(find.text('body 29'), findsOneWidget);
    expect(find.text('body 0'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('new inbound while reading history shows a pill without jumping',
      (WidgetTester tester) async {
    final msgs = <G2dMessage>[
      for (var i = 0; i < 30; i++) message('m$i', 'a', 'body $i', 1000 + i),
    ];
    final repository = repo(msgs);
    final transport = _StreamTransport();
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Opens at the newest message; the initial load never raises the pill.
    expect(find.byKey(const Key('new-messages-indicator')), findsNothing);
    expect(find.text('body 29'), findsOneWidget);

    // Scroll up into history, so the user is no longer following the bottom.
    await tester.drag(find.byType(ListView), const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(find.text('body 29'), findsNothing);

    // A duplicate of an already-seen message (same id) arrives: this is a delivery/ack-style
    // refresh, not a new message, so it must NOT raise the pill.
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'm5',
        conversationId: 'a',
        body: 'body 5',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new-messages-indicator')), findsNothing);

    // A genuinely new message arrives while the user is reading history.
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'in1',
        conversationId: 'a',
        body: 'arrived while reading',
      ),
    );
    await tester.pumpAndSettle();

    // The pill appears with a count and the view is NOT yanked to the new message.
    expect(find.byKey(const Key('new-messages-indicator')), findsOneWidget);
    expect(find.text('1 new message'), findsOneWidget);
    expect(find.text('arrived while reading'), findsNothing);

    // Tapping the pill jumps to the newest message and clears the count.
    await tester.tap(find.byKey(const Key('new-messages-indicator')));
    await tester.pumpAndSettle();
    expect(find.text('arrived while reading'), findsOneWidget);
    expect(find.byKey(const Key('new-messages-indicator')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'tapping the new-message pill advances the read watermark so the inbox badge clears on return',
      (WidgetTester tester) async {
    // STEP 69 regression. The new-messages pill is dismissed by _showLatest, which relies on the
    // synchronous scroll notification from jumpTo to run _onScroll's markRead. This test pins the
    // CONSEQUENCE, not just the dismissal: after tapping the pill the conversation's read watermark
    // must have advanced past the inbound, so returning to the inbox shows no unread badge. It
    // FAILS if the pill-tap path does not mark the conversation read (watermark would stay behind
    // the inbound and the badge would remain). Test-only; no production behavior is changed.
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[conversation('a', 'Alpha')],
      ),
    );
    final msgs = <G2dMessage>[
      for (var i = 0; i < 30; i++) message('m$i', 'a', 'body $i', 1000 + i),
    ];
    final msgRepo = repo(msgs);
    final transport = _StreamTransport();
    // Deterministic inbound arrival time, well after the seeded history (which ends at 1029), so
    // the inbound is unambiguously the newest message with no wall-clock dependence.
    final delivery = G2dMessageDelivery(
      repository: msgRepo,
      transport: transport,
      conversationId: 'a',
      nowMillis: () => 5000,
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        initialRoute: AppRoutes.conversations,
        routes: <String, WidgetBuilder>{
          AppRoutes.conversations: (_) => ConversationListScreen(
                repository: convRepo,
                messageRepository: msgRepo,
              ),
          AppRoutes.conversationDetail: (BuildContext context) {
            final String id =
                ModalRoute.of(context)!.settings.arguments! as String;
            return ConversationDetailScreen(
              conversationId: id,
              conversationRepository: convRepo,
              messageRepository: msgRepo,
              delivery: delivery,
            );
          },
        },
      ),
    );
    await tester.pumpAndSettle();

    // No unread badge yet: the seeded messages are outgoing and never count as unread.
    expect(find.byKey(const Key('conversation-unread-a')), findsNothing);

    // Open the thread; the initial load lands at the bottom and marks the seeded newest read.
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    expect(find.text('body 29'), findsOneWidget);
    expect(find.byKey(const Key('new-messages-indicator')), findsNothing);
    expect((await convRepo.findById('a'))!.lastReadMillis, 1029);

    // Scroll up into history so the user is no longer following the bottom. The detail route's
    // ListView is the topmost (last) one; the list route beneath stays mounted but is not the
    // scroll target.
    await tester.drag(find.byType(ListView).last, const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(find.text('body 29'), findsNothing);

    // A genuinely new inbound arrives while reading history: the pill appears, the view is not
    // yanked down, and the watermark has NOT advanced (the inbound is genuinely unread).
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'in1',
        conversationId: 'a',
        body: 'arrived while reading',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new-messages-indicator')), findsOneWidget);
    expect(find.text('1 new message'), findsOneWidget);
    expect(find.text('arrived while reading'), findsNothing);
    expect((await convRepo.findById('a'))!.lastReadMillis, 1029);

    // Tap the pill: jump to the newest message, dismiss the pill, and — the point of this test —
    // advance the read watermark to the inbound's arrival time.
    await tester.tap(find.byKey(const Key('new-messages-indicator')));
    await tester.pumpAndSettle();
    expect(find.text('arrived while reading'), findsOneWidget);
    expect(find.byKey(const Key('new-messages-indicator')), findsNothing);
    expect((await convRepo.findById('a'))!.lastReadMillis, 5000);

    // Return to the inbox: the unread badge is gone because the pill-tap marked the conversation
    // read up to the inbound. Without that markRead the badge would still be present.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-unread-a')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // --- async lifecycle & load-race resilience (STEP 29) ----------------------

  Future<void> pumpDetailWithStore(
    WidgetTester tester,
    G2dMessageRepository repository, {
    G2dMessageDelivery? delivery,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
  }

  testWidgets('two overlapping delivery-triggered reloads keep the newest snapshot',
      (WidgetTester tester) async {
    // Reachable overlap: the initial load completes (so the screen is live), then two delivery
    // notifications arrive back-to-back (e.g. an inbound persist and an ack), each starting a
    // _load() while the previous is still awaiting its (now gated) read. The newest result must
    // win even though the older in-flight reload resolves afterwards. The screen reads a gated
    // store; the delivery persists to a separate plain store so its writes do not consume the
    // screen's gated reads.
    final store = _RaceMessageStore();
    final screenRepo = G2dMessageRepository(store: store);
    final deliveryRepo = repo(<G2dMessage>[message('m1', 'a', 'older', 1000)]);
    final transport = _StreamTransport();
    final delivery = G2dMessageDelivery(
      repository: deliveryRepo,
      transport: transport,
      conversationId: 'a',
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });
    await pumpDetailWithStore(tester, screenRepo, delivery: delivery);
    await tester.pumpAndSettle(); // initial (ungated) load completes; screen is live.

    store.gate = true; // hold every subsequent screen read.
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'in1',
        conversationId: 'a',
        body: 'mid',
      ),
    );
    await tester.pump();
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'in2',
        conversationId: 'a',
        body: 'newest',
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(store.pending.length, 2); // two reloads in flight

    // The newer reload resolves first with all three messages.
    store.pending[1].complete(<G2dMessage>[
      message('m1', 'a', 'older', 1000),
      message('in1', 'a', 'mid', 2000),
      message('in2', 'a', 'newest', 3000),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('newest'), findsOneWidget);

    // The older in-flight reload completes afterwards WITHOUT 'newest'; it must be discarded.
    store.pending[0].complete(<G2dMessage>[
      message('m1', 'a', 'older', 1000),
      message('in1', 'a', 'mid', 2000),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('newest'), findsOneWidget); // newest preserved
    expect(tester.takeException(), isNull);
  });

  testWidgets('a delivery-triggered reload cannot be overwritten by an older in-flight load',
      (WidgetTester tester) async {
    // The screen reads a gated store; the delivery persists to a separate plain store so its
    // own writes do not consume the screen's gated reads. A delivery notification starts a
    // second _load() while the initial one is still pending; the newer result must win.
    final store = _RaceMessageStore()..gate = true;
    final screenRepo = G2dMessageRepository(store: store);
    final deliveryRepo = repo(<G2dMessage>[message('m1', 'a', 'older', 1000)]);
    final transport = _StreamTransport();
    final delivery = G2dMessageDelivery(
      repository: deliveryRepo,
      transport: transport,
      conversationId: 'a',
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });
    await pumpDetailWithStore(tester, screenRepo, delivery: delivery);
    await tester.pump(); // _load() #1 pending.
    expect(store.pending.length, 1);

    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'in1',
        conversationId: 'a',
        body: 'NEWEST',
      ),
    );
    await tester.pump();
    await tester.pump(); // delivery notifies; _load() #2 pending.
    expect(store.pending.length, 2);

    // Newer load resolves first with the two-message snapshot.
    store.pending[1].complete(<G2dMessage>[
      message('m1', 'a', 'older', 1000),
      message('in1', 'a', 'NEWEST', 2000),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('NEWEST'), findsOneWidget);

    // The stale initial load completes afterwards with only the older message.
    store.pending[0].complete(<G2dMessage>[message('m1', 'a', 'older', 1000)]);
    await tester.pumpAndSettle();
    expect(find.text('NEWEST'), findsOneWidget); // newest preserved
    expect(tester.takeException(), isNull);
  });

  testWidgets('completing a pending load after the screen is disposed is safe',
      (WidgetTester tester) async {
    final store = _RaceMessageStore()..gate = true;
    final repository = G2dMessageRepository(store: store);
    await pumpDetailWithStore(tester, repository);
    await tester.pump();
    expect(store.pending.length, 1);

    // Navigate the screen away while its initial load is still in flight.
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    await tester.pump();
    // The abandoned load now resolves; it must not mutate a disposed State or throw.
    store.pending[0].complete(<G2dMessage>[message('m1', 'a', 'older', 1000)]);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a save completing after the screen is disposed does not touch a dead State',
      (WidgetTester tester) async {
    final store = _GatedMessageStore();
    final repository = G2dMessageRepository(store: store);
    await pumpDetailWithStore(tester, repository);
    await tester.pumpAndSettle();
    store.gate = Completer<void>();
    await tester.enterText(find.byKey(const Key('message-field')), 'Hello');
    await tester.tap(find.byKey(const Key('message-save')));
    await tester.pump(); // append pending on the gated write.

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    await tester.pump();
    store.gate!.complete(); // write finishes after the screen is gone.
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a delivery notification arriving after disposal raises no error',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[message('m1', 'a', 'older', 1000)]);
    final transport = _StreamTransport();
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });
    await pumpDetailWithStore(tester, repository, delivery: delivery);
    await tester.pumpAndSettle();

    // Dispose the screen (its delivery listener is removed in dispose), then a notification
    // arrives. The removed listener means the dead State is never touched.
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    await tester.pump();
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'in1',
        conversationId: 'a',
        body: 'after dispose',
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // --- error recovery & feedback consistency (STEP 31) -----------------------

  testWidgets('an initial load failure shows an honest error, not a stuck or blank screen',
      (WidgetTester tester) async {
    final store = _FailingLoadStore(<G2dMessage>[])..failLoad = true;
    final repository = G2dMessageRepository(store: store);
    await pumpDetailWithStore(tester, repository);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-detail-load-error')), findsOneWidget);
    expect(find.textContaining('could not be read'), findsOneWidget);
    expect(find.text('Loading messages…'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a reload failure after a good load keeps the loaded messages visible',
      (WidgetTester tester) async {
    // The screen reads a store that succeeds at first then fails on reload; the delivery uses a
    // separate plain store so its own writes do not consume the failing screen reads. A failed
    // refresh must NOT blank the already-loaded, still-valid content.
    final store = _FailingLoadStore(<G2dMessage>[
      message('m1', 'a', 'kept message', 1000),
    ]);
    final screenRepo = G2dMessageRepository(store: store);
    final deliveryRepo = repo(<G2dMessage>[message('m1', 'a', 'kept message', 1000)]);
    final transport = _StreamTransport();
    final delivery = G2dMessageDelivery(
      repository: deliveryRepo,
      transport: transport,
      conversationId: 'a',
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });
    await pumpDetailWithStore(tester, screenRepo, delivery: delivery);
    await tester.pumpAndSettle();
    expect(find.text('kept message'), findsOneWidget); // initial load OK

    store.failLoad = true; // subsequent screen reads now throw.
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'inx',
        conversationId: 'a',
        body: 'fresh',
      ),
    );
    await tester.pump();
    await tester.pump(); // delivery notifies; screen reload fails.
    // The already-loaded content remains; an honest non-destructive notice is shown; the
    // full-screen error is NOT triggered.
    expect(find.text('kept message'), findsOneWidget);
    expect(find.byKey(const Key('conversation-detail-load-error')), findsNothing);
    expect(find.textContaining('Could not refresh'), findsOneWidget);
    await tester.pumpAndSettle(); // drain the transient SnackBar timer.
    expect(tester.takeException(), isNull);
  });

  testWidgets('a send write failure keeps the composed text and never reports success',
      (WidgetTester tester) async {
    final store = _FailingLoadStore(<G2dMessage>[])..failSave = true;
    final repository = G2dMessageRepository(store: store);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.accepted),
      conversationId: 'a',
    );
    addTearDown(delivery.dispose);
    await pumpDetailWithStore(tester, repository, delivery: delivery);
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('message-field')), 'important text');
    await tester.tap(find.byKey(const Key('message-send')));
    await tester.pump(); // append's write throws; failure surfaces.
    final field = tester.widget<TextField>(find.byKey(const Key('message-field')));
    expect(field.controller?.text, 'important text'); // text preserved
    expect(find.textContaining('handed to the transport'), findsNothing); // never false success
    // Busy recovered: the send action is available again for a legitimate retry.
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('message-send'))).onPressed,
      isNotNull,
    );
    await tester.pumpAndSettle(); // drain the failure SnackBar timer.
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed retry keeps the message and does not advance its delivery state',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[
      message('m1', 'a', 'did not go', 1000, delivery: G2dDeliveryStatus.failed),
    ]);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.unavailable),
      conversationId: 'a',
      maxSendAttempts: 1,
      retryDelay: Duration.zero,
    );
    addTearDown(delivery.dispose);
    await pumpDetailWithStore(tester, repository, delivery: delivery);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('message-retry-m1')), findsOneWidget);

    await tester.tap(find.byKey(const Key('message-retry-m1')));
    await tester.pumpAndSettle();

    final after = await repository.listFor('a');
    expect(after, hasLength(1)); // message not lost
    expect(after.single.deliveryStatus, G2dDeliveryStatus.failed); // not falsely advanced
    expect(find.text('did not go'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a load that fails after the screen is disposed is safe',
      (WidgetTester tester) async {
    final store = _RaceMessageStore()..gate = true;
    final repository = G2dMessageRepository(store: store);
    await pumpDetailWithStore(tester, repository);
    await tester.pump();
    expect(store.pending.length, 1);

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    await tester.pump();
    store.pending[0].completeError(const G2dMessageException('boom'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // --- permanent composer & lifecycle regression coverage (STEP 33) ----------

  // Wires a detail screen whose reads come from a caller-gated store, plus a delivery backed by a
  // SEPARATE plain store so the delivery's own persistence never consumes the screen's gated
  // reads. Each emitInbound triggers exactly one delivery notification -> one _load().
  Future<_RaceHarness> pumpRace(WidgetTester tester) async {
    final store = _RaceMessageStore()..gate = true;
    final screenRepo = G2dMessageRepository(store: store);
    final deliveryRepo = repo(<G2dMessage>[]);
    final transport = _StreamTransport();
    final delivery = G2dMessageDelivery(
      repository: deliveryRepo,
      transport: transport,
      conversationId: 'a',
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });
    await pumpDetailWithStore(tester, screenRepo, delivery: delivery);
    await tester.pump(); // initial _load() reaches its gated read.
    return _RaceHarness(store, transport);
  }

  testWidgets('empty and whitespace-only Send creates no message and preserves the text',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[]);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.accepted),
      conversationId: 'a',
    );
    addTearDown(delivery.dispose);
    await pumpDetailWithStore(tester, repository, delivery: delivery);
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('message-field')), '   ');
    await tester.tap(find.byKey(const Key('message-send')));
    await tester.pump(); // rejected; honest feedback shown
    expect(await repository.listFor('a'), isEmpty); // nothing created
    expect(find.textContaining('A message needs some text'), findsOneWidget);
    final field = tester.widget<TextField>(find.byKey(const Key('message-field')));
    expect(field.controller?.text, '   '); // composed text preserved, not silently cleared
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('message-send'))).onPressed,
      isNotNull,
    ); // busy recovered after the rejection
    await tester.pumpAndSettle(); // drain the feedback SnackBar timer
    expect(tester.takeException(), isNull);
  });

  testWidgets('a completed send clears the composer only after persisting',
      (WidgetTester tester) async {
    final repository = repo(<G2dMessage>[]);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.unavailable),
      conversationId: 'a',
      maxSendAttempts: 1,
      retryDelay: Duration.zero,
    );
    addTearDown(delivery.dispose);
    await pumpDetailWithStore(tester, repository, delivery: delivery);
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('message-field')), 'Hello there');
    await tester.tap(find.byKey(const Key('message-send')));
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(find.byKey(const Key('message-field')));
    expect(field.controller?.text, isEmpty); // cleared only after the operation completes
    final stored = await repository.listFor('a');
    expect(stored, hasLength(1));
    expect(stored.single.body, 'Hello there');
    expect(tester.takeException(), isNull);
  });

  testWidgets('the send action is announced and disabled while a send is in flight',
      (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    final store = _GatedMessageStore();
    final repository = G2dMessageRepository(store: store);
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: _ControlledTransport(
          ready: true, result: G2dSendResult.unavailable),
      conversationId: 'a',
      maxSendAttempts: 1,
      retryDelay: Duration.zero,
    );
    addTearDown(delivery.dispose);
    await pumpDetailWithStore(tester, repository, delivery: delivery);
    await tester.pumpAndSettle();

    expect(tester.getSemantics(find.byKey(const Key('message-send'))).label,
        contains('Send'));
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('message-send'))).onPressed,
      isNotNull,
    );

    store.gate = Completer<void>();
    await tester.enterText(find.byKey(const Key('message-field')), 'Hello');
    await tester.tap(find.byKey(const Key('message-send')));
    await tester.pump();
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('message-send'))).onPressed,
      isNull,
    );

    store.gate!.complete();
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('message-send'))).onPressed,
      isNotNull,
    );
    handle.dispose();
  });

  testWidgets('success -> failed refresh -> successful refresh keeps content until replaced',
      (WidgetTester tester) async {
    final h = await pumpRace(tester);
    h.store.pending[0].complete(<G2dMessage>[message('m1', 'a', 'first', 1000)]);
    await tester.pumpAndSettle();
    expect(find.text('first'), findsOneWidget);

    h.transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'ina', conversationId: 'a', body: 'x'),
    );
    await tester.pump();
    await tester.pump();
    h.store.pending[1].completeError(const G2dMessageException('read failed'));
    await tester.pump();
    await tester.pump();
    expect(find.text('first'), findsOneWidget); // preserved through the failure
    expect(find.byKey(const Key('conversation-detail-load-error')), findsNothing);
    expect(find.textContaining('Could not refresh'), findsOneWidget);
    await tester.pumpAndSettle();

    h.transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'inb', conversationId: 'a', body: 'y'),
    );
    await tester.pump();
    await tester.pump();
    h.store.pending[2].complete(<G2dMessage>[
      message('m1', 'a', 'first', 1000),
      message('m2', 'a', 'recovered', 2000),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('recovered'), findsOneWidget); // replaced only on success
    expect(find.text('first'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a newer failed reload preserves content while an older successful reload is discarded',
      (WidgetTester tester) async {
    final h = await pumpRace(tester);
    h.store.pending[0].complete(<G2dMessage>[message('m1', 'a', 'first', 1000)]);
    await tester.pumpAndSettle();
    expect(find.text('first'), findsOneWidget);

    h.transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'inc', conversationId: 'a', body: 'c'),
    );
    await tester.pump();
    await tester.pump();
    h.transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'ind', conversationId: 'a', body: 'd'),
    );
    await tester.pump();
    await tester.pump();
    expect(h.store.pending.length, 3);
    // Newer reload fails first -> preserves the shown content.
    h.store.pending[2].completeError(const G2dMessageException('read failed'));
    await tester.pump();
    await tester.pump();
    // Older reload succeeds afterwards -> must be discarded by the load token, not overwrite.
    h.store.pending[1].complete(<G2dMessage>[
      message('m1', 'a', 'first', 1000),
      message('mx', 'a', 'older-stale', 1500),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('first'), findsOneWidget); // preserved
    expect(find.text('older-stale'), findsNothing); // older snapshot discarded
    expect(tester.takeException(), isNull);
  });

  testWidgets('composer text survives an unrelated refresh failure and content stays visible',
      (WidgetTester tester) async {
    final h = await pumpRace(tester);
    h.store.pending[0].complete(<G2dMessage>[message('m1', 'a', 'first', 1000)]);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('message-field')), 'typing a reply');

    h.transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
          messageId: 'ine', conversationId: 'a', body: 'e'),
    );
    await tester.pump();
    await tester.pump();
    h.store.pending[1].completeError(const G2dMessageException('read failed'));
    await tester.pump();
    await tester.pump();

    final field = tester.widget<TextField>(find.byKey(const Key('message-field')));
    expect(field.controller?.text, 'typing a reply'); // composer untouched by refresh
    expect(find.text('first'), findsOneWidget); // content preserved
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // --- conversation list load-race resilience (STEP 34) ----------------------

  testWidgets('an overlapping older list/activity reload cannot clobber a newer one',
      (WidgetTester tester) async {
    // The activity read is gated, so two _load() calls (the initial load and a create-triggered
    // reload) are in flight at once. The newer reload must win; an older snapshot completing
    // afterwards must not drop the newly created conversation or regress the list.
    final msgStore = _RaceMessageStore()..gate = true;
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[conversation('c1', 'One')],
      ),
    );
    final msgRepo = G2dMessageRepository(store: msgStore);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: convRepo,
          messageRepository: msgRepo,
        ),
      ),
    );
    await tester.pump(); // _load()#1: list() resolved, activityFor gated -> pending[0].
    expect(msgStore.pending.length, 1);

    // Create a conversation while #1 is still awaiting its activity read -> _load()#2.
    await tester.tap(find.byKey(const Key('conversation-create-fab')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('conversation-title-field')), 'Two');
    await tester.tap(find.byKey(const Key('conversation-create-confirm')));
    await tester.pump(); // create completes; _load()#2 -> activityFor gated -> pending[1].
    expect(msgStore.pending.length, 2);

    // Newer (#2, post-create) resolves first; older (#1, pre-create) resolves afterwards.
    msgStore.pending[1].complete(<G2dMessage>[
      message('m1', 'c1', 'a', 1000),
    ]);
    await tester.pump();
    msgStore.pending[0].complete(<G2dMessage>[
      message('m1', 'c1', 'a', 1000),
    ]); // stale older snapshot (knows only c1)
    await tester.pumpAndSettle();

    // The newer reload's result stands: the created conversation is present, not clobbered.
    expect(find.text('Two'), findsOneWidget);
    expect(find.text('One'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // --- conversation list error recovery (STEP 35) ----------------------------

  testWidgets('a refresh-on-return failure preserves the loaded conversation list',
      (WidgetTester tester) async {
    final convStore = _FailingConvStore(<G2dConversation>[
      conversation('c1', 'One'),
    ]);
    final convRepo = G2dConversationRepository(store: convStore);
    await tester.pumpWidget(
      MaterialApp(
        initialRoute: AppRoutes.conversations,
        routes: <String, WidgetBuilder>{
          AppRoutes.conversations: (_) =>
              ConversationListScreen(repository: convRepo),
          AppRoutes.conversationDetail: (_) => const _SelfPopDetail(),
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('One'), findsOneWidget); // initial list loaded

    convStore.failList = true; // subsequent list() reads now throw
    await tester.tap(find.text('One')); // open -> return -> refresh _load() fails
    await tester.pumpAndSettle();

    // The failed refresh must NOT blank the loaded list or show the full-screen error.
    expect(find.text('One'), findsOneWidget); // valid content preserved
    expect(find.byKey(const Key('conversations-load-error')), findsNothing);
    expect(
      find.textContaining('Could not refresh the conversation list'),
      findsOneWidget,
    );
    await tester.pumpAndSettle(); // drain the notice SnackBar timer
    expect(tester.takeException(), isNull);
  });

  testWidgets('an initial list read failure shows a recoverable error state',
      (WidgetTester tester) async {
    final convStore = _FailingConvStore(<G2dConversation>[
      conversation('c1', 'One'),
    ])
      ..failList = true;
    final convRepo = G2dConversationRepository(store: convStore);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(repository: convRepo),
      ),
    );
    await tester.pumpAndSettle();
    // Nothing was loaded yet, so the initial failure legitimately shows the error state.
    expect(find.byKey(const Key('conversations-load-error')), findsOneWidget);
    expect(find.text('One'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // --- conversation list activity-refresh resilience (STEP 38) -----------------

  testWidgets('a failed activity refresh preserves the last-good previews and unread',
      (WidgetTester tester) async {
    // The conversation list read succeeds during a refresh but the message-activity read
    // fails. The messages are still stored, so the previews, unread badges and ordering the
    // user was looking at must be preserved — not blanked to a false "No messages yet".
    final msgStore = _FailingLoadStore(<G2dMessage>[
      message('m1', 'c1', 'older', 1000),
      message('m2', 'c1', 'the preview line', 2000, incoming: true),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('c1', 'One')],
            ),
          ),
          messageRepository: G2dMessageRepository(store: msgStore),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('the preview line'), findsOneWidget);
    expect(find.byKey(const Key('conversation-unread-c1')), findsOneWidget);

    msgStore.failLoad = true; // the next activity re-read throws
    await tester.tap(find.byKey(const Key('conversation-create-fab')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('conversation-title-field')), 'Two');
    await tester.tap(find.byKey(const Key('conversation-create-confirm')));
    await tester.pumpAndSettle();

    // List refresh succeeded (both conversations shown); activity failed but was preserved.
    expect(find.text('One'), findsOneWidget);
    expect(find.text('Two'), findsOneWidget);
    expect(find.text('the preview line'), findsOneWidget); // c1 preview preserved
    expect(find.byKey(const Key('conversation-unread-c1')), findsOneWidget); // unread preserved
    expect(find.textContaining('Could not refresh message previews'), findsOneWidget);
    await tester.pumpAndSettle(); // drain the notice SnackBar timer
    expect(tester.takeException(), isNull);
  });

  testWidgets('a successful activity read after a failed one restores fresh data',
      (WidgetTester tester) async {
    // Recovery: after a failed activity refresh preserved the last-good copy, a later
    // successful read replaces it with the truly-current preview.
    final msgStore = _FailingLoadStore(<G2dMessage>[
      message('m1', 'c1', 'old preview', 1000),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('c1', 'One')],
            ),
          ),
          messageRepository: G2dMessageRepository(store: msgStore),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('old preview'), findsOneWidget);

    msgStore.failLoad = true; // a refresh whose activity read fails preserves the old preview
    await tester.tap(find.byKey(const Key('conversation-create-fab')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('conversation-title-field')), 'Two');
    await tester.tap(find.byKey(const Key('conversation-create-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('old preview'), findsOneWidget); // preserved through the failure
    await tester.pumpAndSettle(); // drain the notice SnackBar timer

    msgStore.failLoad = false; // the read recovers with newer data
    msgStore.backing = <G2dMessage>[
      message('m1', 'c1', 'old preview', 1000),
      message('m2', 'c1', 'newest preview', 3000),
    ];
    await tester.tap(find.byKey(const Key('conversation-create-fab')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('conversation-title-field')), 'Three');
    await tester.tap(find.byKey(const Key('conversation-create-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('newest preview'), findsOneWidget); // recovered fresh activity
    expect(tester.takeException(), isNull);
  });

  // --- retained-activity snapshot consistency (STEP 39) ------------------------

  testWidgets('a read whose activity refresh fails does not leave a stale unread badge',
      (WidgetTester tester) async {
    // The user opens a thread (its read watermark advances in the conversation store) and the
    // message-activity read fails on the return refresh. The retained last-good preview must
    // stay, but the unread badge must clear: the fresh watermark provably covers the retained
    // newest message, so claiming unread would be false.
    final convStore = _ReadTogglingConvStore(<G2dConversation>[
      G2dConversation(
        id: 'c1',
        title: 'One',
        createdAtMillis: 1000,
        lastActivityMillis: 1000,
        lastReadMillis: 1000,
      ),
    ]);
    final msgStore = _FailingLoadStore(<G2dMessage>[
      message('m1', 'c1', 'incoming body', 2000, incoming: true),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(store: convStore),
          messageRepository: G2dMessageRepository(store: msgStore),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-unread-c1')), findsOneWidget); // unread initially

    convStore.readC1 = true; // a read advanced the watermark to cover the newest message
    msgStore.failLoad = true; // the activity read now fails on the next refresh
    await tester.tap(find.byKey(const Key('conversation-create-fab')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('conversation-title-field')), 'Two');
    await tester.tap(find.byKey(const Key('conversation-create-confirm')));
    await tester.pumpAndSettle();

    // Preview preserved (non-destructive), but the stale unread badge is cleared.
    expect(find.text('incoming body'), findsOneWidget);
    expect(find.byKey(const Key('conversation-unread-c1')), findsNothing);
    expect(find.textContaining('Could not refresh message previews'), findsOneWidget);
    await tester.pumpAndSettle(); // drain the notice SnackBar timer
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed activity refresh keeps the unread badge when the newest message is still unread',
      (WidgetTester tester) async {
    // The watermark (1000) is BELOW the retained newest message (2000): the message is genuinely
    // unread, so the retained badge must NOT be cleared — clearing it would hide a real unread.
    final convStore = _ReadTogglingConvStore(<G2dConversation>[
      G2dConversation(
        id: 'c1',
        title: 'One',
        createdAtMillis: 1000,
        lastActivityMillis: 1000,
        lastReadMillis: 1000,
      ),
    ]);
    final msgStore = _FailingLoadStore(<G2dMessage>[
      message('m1', 'c1', 'incoming body', 2000, incoming: true),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(store: convStore),
          messageRepository: G2dMessageRepository(store: msgStore),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-unread-c1')), findsOneWidget);

    // No read happened (watermark 1000 < message 2000); the activity read fails on a refresh.
    msgStore.failLoad = true;
    await tester.tap(find.byKey(const Key('conversation-create-fab')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('conversation-title-field')), 'Two');
    await tester.tap(find.byKey(const Key('conversation-create-confirm')));
    await tester.pumpAndSettle();

    // Still genuinely unread -> retained badge preserved (not falsely cleared).
    expect(find.byKey(const Key('conversation-unread-c1')), findsOneWidget);
    expect(find.text('incoming body'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // --- detail scroll / read-state / new-message interaction (STEP 42) ----------

  testWidgets('scrolling back to the bottom marks the newly-seen messages read',
      (WidgetTester tester) async {
    // A message that arrives while the user is scrolled up raises the pill and is NOT marked
    // read. When the user then scrolls back to the bottom (clearing the pill, i.e. they have now
    // seen it), the read watermark must advance too — otherwise the inbox still shows the thread
    // unread even though the user just read it.
    final msgs = <G2dMessage>[
      for (var i = 0; i < 30; i++) message('m$i', 'a', 'body $i', 1000 + i),
    ];
    final repository = repo(msgs);
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[
          G2dConversation(
            id: 'a',
            title: 'Alpha',
            createdAtMillis: 1000,
            lastActivityMillis: 1000,
            lastReadMillis: 1000,
          ),
        ],
      ),
    );
    final transport = _StreamTransport();
    final delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: 'a',
    );
    delivery.start();
    addTearDown(() async {
      await transport.close();
      delivery.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: convRepo,
          messageRepository: repository,
          delivery: delivery,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Opening at the bottom marks read up to the newest existing message (m29 @1029).
    expect((await convRepo.findById('a'))!.lastReadMillis, 1029);

    // Scroll up into history.
    await tester.drag(find.byType(ListView), const Offset(0, 2000));
    await tester.pumpAndSettle();

    // A new message arrives while scrolled up: pill appears, watermark unchanged.
    transport.emitInbound(
      G2dMessageEnvelopeCodec.encodeMessage(
        messageId: 'in1',
        conversationId: 'a',
        body: 'arrived while up',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new-messages-indicator')), findsOneWidget);
    expect((await convRepo.findById('a'))!.lastReadMillis, 1029); // not marked while up

    // Scroll back to the bottom: pill clears AND the watermark advances to the seen message.
    await tester.drag(find.byType(ListView), const Offset(0, -2000));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new-messages-indicator')), findsNothing);
    expect(
      (await convRepo.findById('a'))!.lastReadMillis,
      greaterThan(1029), // advanced to the newest (arrival-stamped) message
    );
    expect(tester.takeException(), isNull);
  });

  // --- detail empty/error state layout resilience (STEP 46) --------------------

  testWidgets('detail empty state stays reachable (no overflow) at 3x on a short viewport',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(3.0)),
          child: child!,
        ),
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: repo(<G2dMessage>[]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-detail-empty')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('detail error state stays reachable (no overflow) at 3x on a short viewport',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = _FailingLoadStore(<G2dMessage>[])..failLoad = true;
    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(3.0)),
          child: child!,
        ),
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('a', 'Alpha')],
            ),
          ),
          messageRepository: G2dMessageRepository(store: store),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-detail-load-error')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // --- conversation list search fallback honesty (STEP 51) ---------------------

  testWidgets('a failed message-text search honestly reports the title-only fallback',
      (WidgetTester tester) async {
    // When the body-match read fails, the list fell back to title matches silently and the
    // no-match note falsely implied "no messages contain this". Now an inline notice and an
    // honest empty-state wording communicate that only titles were checked.
    final msgStore = _FailingLoadStore(<G2dMessage>[
      message('m1', 'c1', 'the secret token', 1000),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationListScreen(
          repository: G2dConversationRepository(
            store: G2dInMemoryConversationStore(
              initial: <G2dConversation>[conversation('c1', 'One')],
            ),
          ),
          messageRepository: G2dMessageRepository(store: msgStore),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Baseline: a body-only query matches via stored message text (title 'One' lacks 'token').
    await tester.enterText(find.byKey(const Key('conversation-search')), 'token');
    await tester.pumpAndSettle();
    expect(find.text('One'), findsOneWidget);
    expect(find.byKey(const Key('conversation-search-degraded')), findsNothing);

    // The message read now fails; 'nothing' matches no title and the body search cannot run.
    msgStore.failLoad = true;
    await tester.enterText(find.byKey(const Key('conversation-search')), 'nothing');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-search-degraded')), findsOneWidget);
    final empty = tester.widget<Text>(find.byKey(const Key('conversation-search-empty')));
    expect((empty.data ?? ''), contains('Message-text search is unavailable'));

    // Clearing the query removes the degraded notice.
    await tester.tap(find.byKey(const Key('conversation-search-clear')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation-search-degraded')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // --- cross-conversation isolation (STEP 75) --------------------------------

  test(
      'reading one conversation leaves another conversation watermark and unread unchanged',
      () async {
    // markRead is scoped to the given conversation id, so advancing A must not move B's
    // watermark or change B's derived unread/activity.
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[
          conversation('a', 'Alpha'),
          conversation('b', 'Beta'),
        ],
      ),
    );
    final msgRepo = repo(<G2dMessage>[
      message('a1', 'a', 'alpha incoming', 2000, incoming: true),
      message('b1', 'b', 'beta incoming', 3000, incoming: true),
    ]);
    Future<Map<String, int>> watermarks() async {
      final List<G2dConversation> all = await convRepo.list();
      return <String, int>{
        for (final G2dConversation c in all) c.id: c.lastReadMillis,
      };
    }

    final Map<String, int> before = await watermarks();
    expect(before['a'], 1000);
    expect(before['b'], 1000);
    final beforeActivity =
        await msgRepo.activityFor(<String>['a', 'b'], lastReadMillis: before);
    expect(beforeActivity['a']!.unread, 1);
    expect(beforeActivity['b']!.unread, 1);

    await convRepo.markRead('a', 2000);

    final Map<String, int> after = await watermarks();
    expect(after['a'], 2000); // A advanced to the read point
    expect(after['b'], 1000); // B untouched
    final afterActivity =
        await msgRepo.activityFor(<String>['a', 'b'], lastReadMillis: after);
    expect(afterActivity['a']!.unread, 0); // A now read
    expect(afterActivity['b']!.unread, 1); // B still unread

    final bRecord = await convRepo.findById('b');
    expect(bRecord!.lastReadMillis, 1000);
    expect(bRecord.lastActivityMillis, 1000);
  });

  testWidgets(
      'a delayed load from a previous conversation does not leak into the next one',
      (WidgetTester tester) async {
    // Navigation-race isolation. Opening conversation A, navigating to B before A's load
    // resolves, then completing A's load afterwards must never place A's messages in B's UI:
    // each conversation is an independent per-route State and its stale load is discarded.
    final store = _RaceMessageStore()
      ..backing = <G2dMessage>[
        message('a1', 'conva', 'A-only message', 2000),
        message('b1', 'convb', 'B-only message', 3000),
      ]
      ..gate = true;
    final repository = G2dMessageRepository(store: store);
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[
          conversation('conva', 'Alpha'),
          conversation('convb', 'Beta'),
        ],
      ),
    );

    // Open A; its list read is held by the gate.
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          key: const ValueKey<String>('conva'),
          conversationId: 'conva',
          conversationRepository: convRepo,
          messageRepository: repository,
        ),
      ),
    );
    await tester.pump();
    expect(store.pending.length, 1);

    // Navigate to B before A resolves (this disposes A's State); B's read is then held too.
    // A distinct key forces a fresh per-route State, mirroring real Navigator.pushNamed
    // navigation (a same-type home without a key would otherwise reuse the State).
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          key: const ValueKey<String>('convb'),
          conversationId: 'convb',
          conversationRepository: convRepo,
          messageRepository: repository,
        ),
      ),
    );
    await tester.pump();
    expect(store.pending.length, 2);

    // A's stale load resolves first with the full backing list; it must be discarded (A is gone).
    store.pending[0].complete(store.backing);
    await tester.pump();
    // B's load resolves; B must show only B's message.
    store.pending[1].complete(store.backing);
    await tester.pumpAndSettle();

    expect(find.text('B-only message'), findsOneWidget);
    expect(find.text('A-only message'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'detail timeline renders out-of-order arrivals in ascending timestamp order',
      (WidgetTester tester) async {
    // STEP 76 rendered-order contract: messages persisted in an arrival order that differs from
    // their createdAtMillis must render top-to-bottom in ascending (createdAtMillis, id) order,
    // and the newest message is the final item the detail opens at and marks read to.
    final convRepo = G2dConversationRepository(
      store: G2dInMemoryConversationStore(
        initial: <G2dConversation>[conversation('a', 'Alpha')],
      ),
    );
    final msgRepo = repo(<G2dMessage>[
      message('early', 'a', 'newest content', 3000), // arrived first, newest time
      message('middle', 'a', 'middle content', 2000),
      message('late', 'a', 'oldest content', 1000), // arrived last, oldest time
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: ConversationDetailScreen(
          conversationId: 'a',
          conversationRepository: convRepo,
          messageRepository: msgRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final double topLate = tester.getTopLeft(find.byKey(const Key('message-late'))).dy;
    final double topMiddle =
        tester.getTopLeft(find.byKey(const Key('message-middle'))).dy;
    final double topEarly =
        tester.getTopLeft(find.byKey(const Key('message-early'))).dy;
    expect(topLate, lessThan(topMiddle));
    expect(topMiddle, lessThan(topEarly));

    // The newest message (early@3000) is present and the read watermark advanced to it.
    expect(find.text('newest content'), findsOneWidget);
    expect((await convRepo.findById('a'))!.lastReadMillis, 3000);
    expect(tester.takeException(), isNull);
  });

  test(
      'a same-millisecond late inbound is treated as read; one millisecond later is unread',
      () async {
    // STEP 77 inclusive-watermark boundary. Unread requires createdAtMillis STRICTLY greater
    // than the read watermark (activityFor: message.incoming && createdAtMillis > watermark),
    // and markRead sets the watermark to messages.last.createdAtMillis. So an inbound stamped in
    // the SAME millisecond as the watermark is treated as already read, while one millisecond
    // later is unread. Strict > is the correct choice: a >= rule would wrongly re-flag the very
    // message whose time set the watermark. The boundary is per-conversation.
    const int watermark = 1000;

    final sameMs = repo(<G2dMessage>[
      message('m1', 'a', 'seen', 1000, incoming: true),
      message('m2', 'a', 'same millisecond', 1000, incoming: true),
    ]);
    final rSame = await sameMs.activityFor(
      <String>['a'],
      lastReadMillis: <String, int>{'a': watermark},
    );
    expect(rSame['a']!.count, 2);
    expect(rSame['a']!.unread, 0); // m2 at == watermark is not > it -> read (documented boundary)

    final laterMs = repo(<G2dMessage>[
      message('m1', 'a', 'seen', 1000, incoming: true),
      message('m2', 'a', 'one ms later', 1001, incoming: true),
    ]);
    final rLater = await laterMs.activityFor(
      <String>['a'],
      lastReadMillis: <String, int>{'a': watermark},
    );
    expect(rLater['a']!.unread, 1); // m2 at watermark+1 -> unread

    // Per-conversation: A's equal-ms inbound stays read while B's later inbound is unread.
    final two = repo(<G2dMessage>[
      message('a1', 'a', 'a same ms', 1000, incoming: true),
      message('b1', 'b', 'b later', 1001, incoming: true),
    ]);
    final rTwo = await two.activityFor(
      <String>['a', 'b'],
      lastReadMillis: <String, int>{'a': 1000, 'b': 1000},
    );
    expect(rTwo['a']!.unread, 0);
    expect(rTwo['b']!.unread, 1);
  });

  // --- read-state persistence-to-activity integration (STEP 80) --------------

  test(
      'read watermark survives repository reconstruction and drives consistent unread',
      () async {
    // markRead -> persisted -> a FRESH repository over the same store (process-restart proxy)
    // -> activityFor consumes the reloaded watermark and produces the same read/unread result.
    final convStore = G2dInMemoryConversationStore(
      initial: <G2dConversation>[
        conversation('a', 'Alpha'),
        conversation('b', 'Beta'),
      ],
    );
    final msgRepo = repo(<G2dMessage>[
      message('a1', 'a', 'seen incoming', 1500, incoming: true),
      message('a2', 'a', 'seen outgoing', 1800),
      message('b1', 'b', 'b incoming', 1600, incoming: true),
    ]);
    await G2dConversationRepository(store: convStore).markRead('a', 1800);

    final reloaded = await G2dConversationRepository(store: convStore).list();
    final watermarks = <String, int>{
      for (final G2dConversation c in reloaded) c.id: c.lastReadMillis,
    };
    expect(watermarks['a'], 1800); // persisted watermark survived reconstruction
    expect(watermarks['b'], 1000); // B untouched

    final act = await msgRepo.activityFor(
      <String>['a', 'b'],
      lastReadMillis: watermarks,
    );
    expect(act['a']!.unread, 0); // a1@1500 <= 1800 read; a2 outgoing
    expect(act['b']!.unread, 1); // b1@1600 > 1000 unread
  });

  test(
      'a newer inbound after the watermark stays unread across reconstruction', () async {
    final convStore = G2dInMemoryConversationStore(
      initial: <G2dConversation>[conversation('a', 'Alpha')],
    );
    final msgRepo = repo(<G2dMessage>[
      message('a1', 'a', 'first', 1000, incoming: true),
    ]);
    final convRepo = G2dConversationRepository(store: convStore);
    await convRepo.markRead('a', 1000); // read up to a1
    await msgRepo.insert(message('a2', 'a', 'newer inbound', 2000, incoming: true));

    final reloaded = await G2dConversationRepository(store: convStore).list();
    final watermarks = <String, int>{
      for (final G2dConversation c in reloaded) c.id: c.lastReadMillis,
    };
    expect(watermarks['a'], 1000); // watermark unchanged by the later inbound
    final act = await msgRepo.activityFor(
      <String>['a'],
      lastReadMillis: watermarks,
    );
    expect(act['a']!.count, 2);
    expect(act['a']!.unread, 1); // a2@2000 > 1000 -> still unread after reconstruction
  });

  test(
      'reconstruction preserves per-conversation read state independently', () async {
    final convStore = G2dInMemoryConversationStore(
      initial: <G2dConversation>[
        conversation('a', 'Alpha'),
        conversation('b', 'Beta'),
      ],
    );
    final msgRepo = repo(<G2dMessage>[
      message('a1', 'a', 'a incoming', 2000, incoming: true),
      message('b1', 'b', 'b incoming', 2000, incoming: true),
    ]);
    await G2dConversationRepository(store: convStore).markRead('a', 2000);

    final reloaded = await G2dConversationRepository(store: convStore).list();
    final watermarks = <String, int>{
      for (final G2dConversation c in reloaded) c.id: c.lastReadMillis,
    };
    expect(watermarks['a'], 2000);
    expect(watermarks['b'], 1000); // B's watermark untouched by A's read, even post-restart
    final act = await msgRepo.activityFor(
      <String>['a', 'b'],
      lastReadMillis: watermarks,
    );
    expect(act['a']!.unread, 0);
    expect(act['b']!.unread, 1);
  });

  test('activityFor and listFor agree on the newest message for equal timestamps', () async {
    // STEP 81 distinct property: with identical createdAtMillis, the conversation preview's
    // selected "last" message must be the SAME message the ordered timeline places last, and
    // tie-breaking must not change the unread count (which uses the strict watermark rule).
    final repository = repo(<G2dMessage>[
      message('mmm', 'a', 'middle id', 1000),
      message('aaa', 'a', 'lowest id', 1000),
      message('zzz', 'a', 'highest id', 1000),
    ]);
    final ordered = await repository.listFor('a');
    final activity = await repository.activityFor(<String>['a']);

    // Both treat the highest id as the newest among equal timestamps.
    expect(ordered.last.id, 'zzz');
    expect(activity['a']!.last!.id, 'zzz');
    // The activity preview message and its timestamp match the final timeline item.
    expect(activity['a']!.last!.id, ordered.last.id);
    expect(activity['a']!.last!.createdAtMillis, ordered.last.createdAtMillis);
    expect(activity['a']!.last!.body, 'highest id');

    // Tie-breaking does not drop either equal-timestamp incoming message from unread.
    final mixed = repo(<G2dMessage>[
      message('b2', 'a', 'second', 2000, incoming: true),
      message('b1', 'a', 'first', 2000, incoming: true),
      message('b0', 'a', 'seen', 1000, incoming: true),
    ]);
    final mixedActivity = await mixed.activityFor(
      <String>['a'],
      lastReadMillis: <String, int>{'a': 1000},
    );
    expect(mixedActivity['a']!.last!.id, 'b2'); // highest id among the 2000s
    expect(mixedActivity['a']!.unread, 2); // both @2000 > 1000; tie-break keeps both unread
  });

  testWidgets(
      'equal latest-message timestamps order conversations by id, not input order',
      (WidgetTester tester) async {
    // STEP 82 gap: the existing ordering test uses distinct timestamps only. This proves the
    // conversation-LIST tie-break resolves equal activity ranks deterministically by id,
    // independent of the order the repository returns them (distinct from STEP 81, which
    // covered newest-MESSAGE selection *within* one conversation).
    await pumpList(
      tester,
      conversations: <G2dConversation>[
        conversation('b', 'Beta'),
        conversation('a', 'Alpha'),
      ],
      messages: <G2dMessage>[
        message('m1', 'a', 'a newest', 2000),
        message('m2', 'b', 'b newest', 2000),
      ],
    );
    final double topA = tester.getRect(find.text('Alpha')).top;
    final double topB = tester.getRect(find.text('Beta')).top;
    expect(topA, lessThan(topB)); // tie at 2000 -> id 'a' before 'b' despite Beta listed first
  });

  testWidgets(
      'active and empty conversations interleave by rank with an id tie-break',
      (WidgetTester tester) async {
    // Conversations with no messages rank by lastActivityMillis (fixture 1000); active ones by
    // their newest message. Proves empties are neither forced to the top nor the bottom, that
    // an active conversation below the empties' rank sorts after them, and that empty-vs-empty
    // ties break deterministically by id.
    await pumpList(
      tester,
      conversations: <G2dConversation>[
        conversation('hi', 'HighEmpty'),
        conversation('lo', 'LowActive'),
        conversation('mid', 'MidEmpty'),
        conversation('top', 'TopActive'),
      ],
      messages: <G2dMessage>[
        message('m1', 'lo', 'low message', 500),
        message('m2', 'top', 'top message', 5000),
      ],
    );
    final double top = tester.getRect(find.text('TopActive')).top;
    final double hi = tester.getRect(find.text('HighEmpty')).top;
    final double mid = tester.getRect(find.text('MidEmpty')).top;
    final double lo = tester.getRect(find.text('LowActive')).top;
    expect(top, lessThan(hi)); // 5000 ranks above the empties (1000)
    expect(hi, lessThan(mid)); // empty-vs-empty tie at 1000 -> id 'hi' before 'mid'
    expect(mid, lessThan(lo)); // empties (1000) rank above the only-500 active conversation
  });

  testWidgets(
      'a conversation whose activity becomes newer moves up without corrupting others',
      (WidgetTester tester) async {
    // A reload that reads changed activity: 'b' gains a newer message than 'a'. Initial order
    // a(2000) > c(1500) > b(1000); after the change b(3000) > a(2000) > c(1500). The relative
    // order of the untouched conversations (a above c) must be preserved, proving the reorder
    // moves only the changed entry. Distinct keys force a fresh load (re-pumping the same widget
    // type would reuse its State and skip _load).
    final conversations = <G2dConversation>[
      conversation('a', 'Alpha'),
      conversation('b', 'Beta'),
      conversation('c', 'Gamma'),
    ];
    Future<void> pumpPhase(
      String key,
      List<G2dMessage> messages,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ConversationListScreen(
            key: ValueKey<String>(key),
            repository: G2dConversationRepository(
              store: G2dInMemoryConversationStore(initial: conversations),
            ),
            messageRepository: repo(messages),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pumpPhase('phase1', <G2dMessage>[
      message('m1', 'a', 'a', 2000),
      message('m2', 'b', 'b old', 1000),
      message('m3', 'c', 'c', 1500),
    ]);
    expect(
      tester.getRect(find.text('Alpha')).top,
      lessThan(tester.getRect(find.text('Beta')).top),
    );
    expect(
      tester.getRect(find.text('Gamma')).top,
      lessThan(tester.getRect(find.text('Beta')).top),
    );

    await pumpPhase('phase2', <G2dMessage>[
      message('m1', 'a', 'a', 2000),
      message('m2', 'b', 'b old', 1000),
      message('m3', 'c', 'c', 1500),
      message('m4', 'b', 'b new', 3000),
    ]);
    final double topA = tester.getRect(find.text('Alpha')).top;
    final double topB = tester.getRect(find.text('Beta')).top;
    final double topC = tester.getRect(find.text('Gamma')).top;
    expect(topB, lessThan(topA)); // b now newest (3000) -> moves to the top
    expect(topA, lessThan(topC)); // a still above c (2000 > 1500): untouched order preserved
  });

  testWidgets(
      'row previews the newest outgoing message while unread counts only incoming',
      (WidgetTester tester) async {
    // STEP 83 presentation consistency: the newest message is OUTGOING and an older one is an
    // unread INCOMING. The row must preview the (time,id)-selected newest body regardless of
    // direction, while the unread badge reflects ONLY incoming-above-watermark and the outgoing
    // newest message neither inflates it nor replaces the preview.
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[
        message('i1', 'a', 'older incoming', 1500, incoming: true),
        message('o1', 'a', 'newest outgoing', 2000),
      ],
    );
    expect(find.text('newest outgoing'), findsOneWidget); // preview = newest, despite outgoing
    expect(find.text('older incoming'), findsNothing); // older message not previewed
    expect(find.textContaining('2 messages'), findsOneWidget); // count is total
    expect(find.byKey(const Key('conversation-time-a')), findsOneWidget);
    expect(find.byKey(const Key('conversation-unread-a')), findsOneWidget);
    expect(find.text('1'), findsOneWidget); // unread = the single incoming, not the outgoing
  });

  testWidgets(
      'row preview selects the equal-timestamp message with the greatest id',
      (WidgetTester tester) async {
    // Ties the (createdAtMillis, id) selection contract (STEP 81) to the rendered preview: among
    // same-timestamp messages the row must show the greatest-id one.
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[
        message('aaa', 'a', 'low id body', 2000),
        message('zzz', 'a', 'high id body', 2000),
      ],
    );
    expect(find.text('high id body'), findsOneWidget); // preview = greatest id on a time tie
    expect(find.text('low id body'), findsNothing);
  });

  testWidgets(
      'a conversation with only outgoing activity shows a preview but no unread badge',
      (WidgetTester tester) async {
    // Existing activity with zero unread: outgoing messages are never unread, so the row keeps
    // its preview and count but must not show a misleading unread indicator or bold title.
    await pumpList(
      tester,
      conversations: <G2dConversation>[conversation('a', 'Alpha')],
      messages: <G2dMessage>[
        message('o1', 'a', 'sent line', 2000),
        message('o2', 'a', 'sent again', 3000),
      ],
    );
    expect(find.text('sent again'), findsOneWidget); // newest outgoing previewed
    expect(find.textContaining('2 messages'), findsOneWidget);
    expect(find.byKey(const Key('conversation-unread-a')), findsNothing);
    final Text title =
        tester.widget(find.byKey(const Key('conversation-title-a')));
    expect(title.style?.fontWeight, isNot(FontWeight.bold));
  });
}

class _ControlledTransport implements G2dMessageTransport {
  _ControlledTransport({required this.ready, required this.result});

  bool ready;
  G2dSendResult result;
  int sendCalls = 0;
  final List<Uint8List> sent = <Uint8List>[];

  @override
  bool get isReady => ready;

  @override
  Future<G2dSendResult> send(Uint8List envelope) async {
    sendCalls += 1;
    sent.add(envelope);
    return result;
  }

  @override
  Stream<Uint8List> get inboundEnvelopes => const Stream<Uint8List>.empty();

  @override
  Stream<bool> get linkUp => const Stream<bool>.empty();
}

class _ThrowingMessageStore implements G2dMessageStore {
  @override
  String get storeKind => 'throwing';

  @override
  bool get isPersistent => true;

  @override
  Future<List<G2dMessage>> load() async {
    throw const G2dMessageException('unreadable slot');
  }

  @override
  Future<void> save(List<G2dMessage> messages) async {}
}

/// A store whose reads and/or writes can be made to fail on demand, so error-handling paths
/// (initial-load failure, reload failure after a good load, send/save write failure) can be
/// exercised deterministically against the real widget.
class _FailingLoadStore implements G2dMessageStore {
  _FailingLoadStore(this.backing);

  List<G2dMessage> backing;
  bool failLoad = false;
  bool failSave = false;

  @override
  String get storeKind => 'failing';

  @override
  bool get isPersistent => false;

  @override
  Future<List<G2dMessage>> load() async {
    if (failLoad) {
      throw const G2dMessageException('read failed');
    }
    return List<G2dMessage>.unmodifiable(backing);
  }

  @override
  Future<void> save(List<G2dMessage> messages) async {
    if (failSave) {
      throw const G2dMessageException('write failed');
    }
    backing = <G2dMessage>[...messages];
  }
}

/// A message store whose [save] can be held pending via [gate], so tests can exercise
/// composer behaviour while an asynchronous write is still in flight.
class _GatedMessageStore implements G2dMessageStore {
  List<G2dMessage> _messages = <G2dMessage>[];
  int saveCount = 0;
  Completer<void>? gate;

  @override
  String get storeKind => 'gated';

  @override
  bool get isPersistent => false;

  @override
  Future<List<G2dMessage>> load() async => List<G2dMessage>.unmodifiable(_messages);

  @override
  Future<void> save(List<G2dMessage> messages) async {
    saveCount++;
    if (gate != null) {
      await gate!.future;
    }
    _messages = <G2dMessage>[...messages];
  }
}

/// A message store that can hold [load] calls pending on caller-controlled Completers, so a
/// test can complete concurrent search reads in an arbitrary order and observe which result
/// the UI keeps.
class _RaceMessageStore implements G2dMessageStore {
  List<G2dMessage> backing = <G2dMessage>[];
  bool gate = false;
  final List<Completer<List<G2dMessage>>> pending =
      <Completer<List<G2dMessage>>>[];

  @override
  String get storeKind => 'race';

  @override
  bool get isPersistent => false;

  @override
  Future<List<G2dMessage>> load() async {
    if (gate) {
      final Completer<List<G2dMessage>> c = Completer<List<G2dMessage>>();
      pending.add(c);
      return c.future;
    }
    return List<G2dMessage>.unmodifiable(backing);
  }

  @override
  Future<void> save(List<G2dMessage> messages) async {
    backing = <G2dMessage>[...messages];
  }
}

class _FakeTransport implements G2dMessageTransport {
  @override
  bool get isReady => false;

  @override
  Future<G2dSendResult> send(Uint8List envelope) async =>
      G2dSendResult.unavailable;

  @override
  Stream<Uint8List> get inboundEnvelopes => const Stream<Uint8List>.empty();

  @override
  Stream<bool> get linkUp => const Stream<bool>.empty();
}

/// Pairs a gated screen store with the transport used to trigger reloads, so a lifecycle test can
/// complete concurrent _load() reads (success or error) in a chosen order.
class _RaceHarness {
  _RaceHarness(this.store, this.transport);

  final _RaceMessageStore store;
  final _StreamTransport transport;
}

/// A conversation store whose [load] can be made to fail on demand, to exercise the list screen's
/// refresh-failure and initial-load-failure recovery paths against the real widget.
class _FailingConvStore implements G2dConversationStore {
  _FailingConvStore(this._conversations);

  List<G2dConversation> _conversations;
  bool failList = false;

  @override
  String get storeKind => 'failing-conv';

  @override
  bool get isPersistent => false;

  @override
  Future<List<G2dConversation>> load() async {
    if (failList) {
      throw const G2dConversationException('read failed');
    }
    return List<G2dConversation>.unmodifiable(_conversations);
  }

  @override
  Future<void> save(List<G2dConversation> conversations) async {
    _conversations = <G2dConversation>[...conversations];
  }
}

/// A conversation store whose [load] can advance c1's read watermark on demand, so a test can
/// exercise the retained-activity unread handling when a read succeeds but the activity refresh
/// fails (STEP 39).
class _ReadTogglingConvStore implements G2dConversationStore {
  _ReadTogglingConvStore(this._conversations);

  List<G2dConversation> _conversations;
  bool readC1 = false;

  @override
  String get storeKind => 'read-toggle-conv';

  @override
  bool get isPersistent => false;

  @override
  Future<List<G2dConversation>> load() async {
    return List<G2dConversation>.unmodifiable(_conversations.map(
      (G2dConversation c) {
        if (readC1 && c.id == 'c1') {
          return c.withLastRead(2000);
        }
        return c;
      },
    ).toList());
  }

  @override
  Future<void> save(List<G2dConversation> conversations) async {
    _conversations = <G2dConversation>[...conversations];
  }
}

/// Stand-in for the detail route that pops itself on its first frame, so a test can drive
/// Conversation List -> detail -> return (the refresh-on-return path) without a real thread.
class _SelfPopDetail extends StatefulWidget {
  const _SelfPopDetail();

  @override
  State<_SelfPopDetail> createState() => _SelfPopDetailState();
}

class _SelfPopDetailState extends State<_SelfPopDetail> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        Navigator.of(context).pop();
      }
    });
  }

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: Text('detail')));
}

/// A transport whose inbound stream the test can push real encoded envelopes into, so the
/// delivery service's full receive → persist → notify path runs against the detail screen.
class _StreamTransport implements G2dMessageTransport {
  _StreamTransport();

  final StreamController<Uint8List> _inbound =
      StreamController<Uint8List>.broadcast();

  int sendCalls = 0;

  void emitInbound(Uint8List envelope) => _inbound.add(envelope);

  Future<void> close() => _inbound.close();

  @override
  bool get isReady => true;

  @override
  Future<G2dSendResult> send(Uint8List envelope) async {
    sendCalls += 1;
    return G2dSendResult.accepted;
  }

  @override
  Stream<Uint8List> get inboundEnvelopes => _inbound.stream;

  @override
  Stream<bool> get linkUp => const Stream<bool>.empty();
}

/// Stand-in for the detail route: on its first frame it runs [onEnter] (which mutates the
/// shared message store) and then pops itself, so the test can observe the conversation list
/// refreshing after a real navigation round-trip.
class _StoringDetailScreen extends StatefulWidget {
  const _StoringDetailScreen({required this.onEnter});

  final Future<void> Function() onEnter;

  @override
  State<_StoringDetailScreen> createState() => _StoringDetailScreenState();
}

class _StoringDetailScreenState extends State<_StoringDetailScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await widget.onEnter();
      if (mounted) {
        Navigator.of(context).pop();
      }
    });
  }

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: Text('detail')));
}
