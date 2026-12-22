import 'package:duman_messenger/conversations/conversation.dart';
import 'package:duman_messenger/conversations/conversation_repository.dart';
import 'package:flutter_test/flutter_test.dart';

/// Conversation domain and repository behaviour.
///
/// These tests do not touch storage because there is no durable storage yet: the
/// only store is in memory and reports `isPersistent == false`. What they do prove
/// is that titles are validated before anything is written, that ordering is
/// deterministic, and that the codec fails closed.
void main() {
  int now = 1000;
  int nextId = 0;

  G2dConversationRepository repositoryOver(G2dConversationStore store) =>
      G2dConversationRepository(
        store: store,
        nowMillis: () => now++,
        newId: () => 'id${(nextId++).toString().padLeft(4, '0')}',
      );

  setUp(() {
    now = 1000;
    nextId = 0;
  });

  test('starts empty and admits it persists nothing', () async {
    final store = G2dInMemoryConversationStore();
    final repository = repositoryOver(store);

    expect(await repository.list(), isEmpty);
    expect(repository.isPersistent, isFalse);
    expect(store.storeKind, 'memory');
  });

  test('creates a conversation with a trimmed title', () async {
    final repository = repositoryOver(G2dInMemoryConversationStore());

    final G2dConversation created = await repository.create('  Alice  ');

    expect(created.title, 'Alice');
    expect(created.createdAtMillis, created.lastActivityMillis);
    final List<G2dConversation> listed = await repository.list();
    expect(listed, <G2dConversation>[created]);
  });

  test('rejects an unusable title without writing anything', () async {
    final store = G2dInMemoryConversationStore();
    final repository = repositoryOver(store);

    await expectLater(
      repository.create('   '),
      throwsA(isA<G2dConversationException>()),
    );
    await expectLater(
      repository.create('x' * (G2dConversation.maxTitleLength + 1)),
      throwsA(isA<G2dConversationException>()),
    );
    expect(await repository.list(), isEmpty);
  });

  test('lists the most recent activity first', () async {
    final repository = repositoryOver(G2dInMemoryConversationStore());

    final G2dConversation first = await repository.create('First');
    final G2dConversation second = await repository.create('Second');
    final G2dConversation third = await repository.create('Third');

    final List<G2dConversation> listed = await repository.list();
    expect(
      listed.map((G2dConversation conversation) => conversation.title),
      <String>['Third', 'Second', 'First'],
    );
    expect(listed.first, third);
    expect(listed.last, first);
    expect(listed.contains(second), isTrue);
  });

  test('conversations live in the store, not the repository', () async {
    final store = G2dInMemoryConversationStore();
    final first = repositoryOver(store);
    await first.create('Survives a new repository object');

    final second = repositoryOver(store);
    final List<G2dConversation> listed = await second.list();

    expect(listed, hasLength(1));
    expect(listed.single.title, 'Survives a new repository object');
  });

  test('refuses a duplicate identifier instead of silently replacing', () async {
    final store = G2dInMemoryConversationStore();
    final repository = G2dConversationRepository(
      store: store,
      nowMillis: () => now++,
      newId: () => 'fixedid01',
    );

    await repository.create('First');
    await expectLater(
      repository.create('Second'),
      throwsA(isA<G2dConversationException>()),
    );
    final List<G2dConversation> listed = await repository.list();
    expect(listed, hasLength(1));
    expect(listed.single.title, 'First');
  });

  test('codec round-trips and rejects anything inconsistent', () {
    final conversation = G2dConversation(
      id: 'abcdef0123456789',
      title: 'Codec',
      createdAtMillis: 10,
      lastActivityMillis: 20,
    );

    expect(G2dConversation.fromMap(conversation.toMap()), conversation);

    expect(
      () => G2dConversation.fromMap(
        <String, Object?>{...conversation.toMap(), 'version': 2},
      ),
      throwsFormatException,
    );
    expect(
      () => G2dConversation.fromMap(
        <String, Object?>{...conversation.toMap(), 'title': ''},
      ),
      throwsFormatException,
    );
    expect(
      () => G2dConversation.fromMap(
        <String, Object?>{...conversation.toMap(), 'lastActivityMillis': 5},
      ),
      throwsFormatException,
    );
    expect(
      () => G2dConversation.fromMap(
        <String, Object?>{...conversation.toMap(), 'id': 'not a valid id!'},
      ),
      throwsFormatException,
    );
  });

  test('renames a conversation without changing its identity', () async {
    final repository = repositoryOver(G2dInMemoryConversationStore());
    final G2dConversation created = await repository.create('Old name');

    final G2dConversation renamed =
        await repository.rename(created.id, '  New name  ');

    expect(renamed.id, created.id);
    expect(renamed.createdAtMillis, created.createdAtMillis);
    expect(renamed.title, 'New name');
    expect(
      renamed.lastActivityMillis,
      greaterThanOrEqualTo(created.lastActivityMillis),
    );
    expect(await repository.list(), <G2dConversation>[renamed]);
  });

  test('refuses to rename or delete an unknown conversation', () async {
    final repository = repositoryOver(G2dInMemoryConversationStore());
    await repository.create('Present');

    await expectLater(
      repository.rename('missing', 'anything'),
      throwsA(isA<G2dConversationException>()),
    );
    await expectLater(
      repository.delete('missing'),
      throwsA(isA<G2dConversationException>()),
    );
    expect((await repository.list()).single.title, 'Present');
  });

  test('refuses an unusable rename title and writes nothing', () async {
    final repository = repositoryOver(G2dInMemoryConversationStore());
    final G2dConversation created = await repository.create('Keep me');

    await expectLater(
      repository.rename(created.id, '   '),
      throwsA(isA<G2dConversationException>()),
    );
    await expectLater(
      repository.rename(
        created.id,
        'x' * (G2dConversation.maxTitleLength + 1),
      ),
      throwsA(isA<G2dConversationException>()),
    );
    expect((await repository.list()).single.title, 'Keep me');
  });

  test('deletes only the requested conversation', () async {
    final repository = repositoryOver(G2dInMemoryConversationStore());
    final G2dConversation first = await repository.create('A');
    final G2dConversation second = await repository.create('B');

    await repository.delete(first.id);

    expect(await repository.list(), <G2dConversation>[second]);
  });

  // --- read-watermark monotonicity (STEP 78) ---------------------------------

  test('markRead never moves the watermark backwards and skips equal updates', () async {
    // Repository-level (not just the model clamp): an older timestamp after a newer one must
    // not regress the persisted watermark, and an equal timestamp is a no-op.
    final repository = repositoryOver(G2dInMemoryConversationStore());
    final G2dConversation a = await repository.create('A');

    await repository.markRead(a.id, 5000);
    expect((await repository.findById(a.id))!.lastReadMillis, 5000);

    await repository.markRead(a.id, 2000); // older -> ignored
    expect((await repository.findById(a.id))!.lastReadMillis, 5000);

    await repository.markRead(a.id, 5000); // equal -> no-op
    expect((await repository.findById(a.id))!.lastReadMillis, 5000);
  });

  test('interleaved markRead calls commit a monotonic watermark', () async {
    // Within the single-instance serialized contract, markRead reads the committed state inside
    // the critical section, so an older call issued after a newer one cannot regress the result.
    final repository = repositoryOver(G2dInMemoryConversationStore());
    final G2dConversation a = await repository.create('A');

    final Future<void> newer = repository.markRead(a.id, 7000);
    final Future<void> older = repository.markRead(a.id, 3000);
    await Future.wait<void>(<Future<void>>[older, newer]);

    expect((await repository.findById(a.id))!.lastReadMillis, 7000);

    // A later older call still cannot lower it.
    await repository.markRead(a.id, 1000);
    expect((await repository.findById(a.id))!.lastReadMillis, 7000);
  });

  test('a failed markRead persistence does not advance the watermark; a later valid one does',
      () async {
    // A save failure must not report success or leave a half-advanced watermark; the next valid
    // update applies cleanly against the unchanged store.
    final store = _FailingSaveConversationStore(
      <G2dConversation>[
        G2dConversation(
          id: 'a',
          title: 'A',
          createdAtMillis: 1000,
          lastActivityMillis: 1000,
        ),
      ],
      1,
    );
    final repository = G2dConversationRepository(store: store);

    await expectLater(
      repository.markRead('a', 5000),
      throwsA(isA<StateError>()),
    );
    expect((await repository.findById('a'))!.lastReadMillis, 1000); // unchanged after failure

    await repository.markRead('a', 6000); // store now accepts the write
    expect((await repository.findById('a'))!.lastReadMillis, 6000);
  });
}

/// Conversation store that fails its first [save] so the markRead persistence-failure path can
/// be observed without pretending the store is healthy.
class _FailingSaveConversationStore implements G2dConversationStore {
  _FailingSaveConversationStore(this._conversations, this.failuresRemaining);

  List<G2dConversation> _conversations;
  int failuresRemaining;

  @override
  String get storeKind => 'failing-save';

  @override
  bool get isPersistent => true;

  @override
  Future<List<G2dConversation>> load() async =>
      List<G2dConversation>.unmodifiable(_conversations);

  @override
  Future<void> save(List<G2dConversation> conversations) async {
    if (failuresRemaining > 0) {
      failuresRemaining -= 1;
      throw StateError('the conversation store refused the write');
    }
    _conversations = <G2dConversation>[...conversations];
  }
}
