import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/channel/channel_picture.dart';
import 'package:littlelove/conversation/composer_draft.dart';
import 'package:littlelove/conversation/link_preview.dart';
import 'package:littlelove/conversation/message_content.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/conversation/reply_ref.dart';
import 'package:littlelove/wire/message.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  Future<MessageDb> freshDb() async {
    final db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: MessageDb.schemaVersion,
        onCreate: MessageDb.onCreate,
        onUpgrade: MessageDb.onUpgrade,
      ),
    );
    addTearDown(db.close);
    return MessageDb.test(db);
  }

  Msg msg(String id, {String body = 'hello', String from = 'alice'}) => Msg(
    id: id,
    from: from,
    to: 'room1',
    body: body,
    ts: DateTime.utc(2026, 6, 24, 12),
  );

  test('upsert then read back, ordered by id ascending', () async {
    final db = await freshDb();
    await db.upsert(msg('01A', body: 'first'), roomId: 'room1');
    await db.upsert(msg('01B', body: 'second'), roomId: 'room1');
    final rows = await db.messagesFor('room1');
    expect(rows.map((m) => m.body), ['first', 'second']);
  });

  test('upsert is idempotent on id', () async {
    final db = await freshDb();
    await db.upsert(msg('01A', body: 'v1'), roomId: 'room1');
    await db.upsert(msg('01A', body: 'v2'), roomId: 'room1');
    final rows = await db.messagesFor('room1');
    expect(rows.length, 1);
  });

  test('messagesFor scopes by room', () async {
    final db = await freshDb();
    await db.upsert(msg('01A'), roomId: 'room1');
    await db.upsert(msg('01B'), roomId: 'room2');
    expect((await db.messagesFor('room1')).length, 1);
    expect((await db.messagesFor('room2')).length, 1);
  });

  test('reconcile swaps the optimistic row for the server id, keeping '
      'clientMsgId', () async {
    final db = await freshDb();
    await db.upsert(
      Msg(
        id: 'cmid-1',
        from: 'alice',
        to: 'room1',
        body: 'hi',
        ts: DateTime.utc(2026),
        clientMsgId: 'cmid-1',
        sendStatus: SendStatus.sending,
      ),
      roomId: 'room1',
    );
    await db.reconcile(
      'cmid-1',
      Msg(
        id: '01SERVER',
        from: 'alice',
        to: 'room1',
        body: 'hi',
        ts: DateTime.utc(2026),
      ),
    );
    final rows = await db.messagesFor('room1');
    expect(rows.single.id, '01SERVER');
    expect(rows.single.clientMsgId, 'cmid-1');
  });

  test('applyDelete soft-deletes and stays sticky for an out-of-order '
      'target', () async {
    final db = await freshDb();
    // Delete arrives first (target not yet stored).
    await db.applyDelete('01X', requestedBy: 'alice');
    // Target arrives later, authored by alice — must stay suppressed.
    await db.upsert(
      Msg(
        id: '01X',
        from: 'alice',
        to: 'room1',
        body: 'gone',
        ts: DateTime.utc(2026),
      ),
      roomId: 'room1',
    );
    expect(await db.messagesFor('room1'), isEmpty);
  });

  test(
    'applyDelete rejects a spoofed delete (requestedBy != author)',
    () async {
      final db = await freshDb();
      await db.upsert(
        Msg(
          id: '01Y',
          from: 'alice',
          to: 'room1',
          body: 'mine',
          ts: DateTime.utc(2026),
        ),
        roomId: 'room1',
      );
      await db.applyDelete(
        '01Y',
        requestedBy: 'bob',
      ); // bob can't unsend alice's
      expect((await db.messagesFor('room1')).length, 1);
    },
  );

  test('markRead promotes send_status to read', () async {
    final db = await freshDb();
    await db.upsert(
      Msg(
        id: '01Z',
        from: 'me',
        to: 'room1',
        body: 'seen?',
        ts: DateTime.utc(2026),
      ),
      roomId: 'room1',
    );
    await db.markRead(['01Z']);
    expect((await db.messagesFor('room1')).single.sendStatus, SendStatus.read);
  });

  test('applyReaction stores and toggles off', () async {
    final db = await freshDb();
    await db.upsert(
      Msg(
        id: '01R',
        from: 'alice',
        to: 'room1',
        body: 'react me',
        ts: DateTime.utc(2026),
      ),
      roomId: 'room1',
    );
    await db.applyReaction('01R', 'bob', '❤️');
    expect((await db.messagesFor('room1')).single.reactions, {'bob': '❤️'});
    await db.applyReaction('01R', 'bob', '');
    expect((await db.messagesFor('room1')).single.reactions, isEmpty);
  });

  test('applyEdit rewrites the body and marks it edited', () async {
    final db = await freshDb();
    await db.upsert(msg('01E', body: 'teh typo'), roomId: 'room1');

    await db.applyEdit('01E', requestedBy: 'alice', text: 'the typo');

    final out = (await db.messagesFor('room1')).single;
    expect(out.body, 'the typo');
    expect(out.edited, isTrue);
  });

  test('applyEdit sets and clears the link preview', () async {
    final db = await freshDb();
    await db.upsert(msg('01E', body: 'plain'), roomId: 'room1');

    const preview = LinkPreview(
      url: 'https://example.com',
      title: 'T',
      description: 'D',
      siteName: 'S',
      imageB64: null,
      imageWidth: null,
      imageHeight: null,
    );
    await db.applyEdit(
      '01E',
      requestedBy: 'alice',
      text: 'see https://example.com',
      preview: preview,
    );
    expect((await db.messagesFor('room1')).single.linkPreview?.title, 'T');

    await db.applyEdit('01E', requestedBy: 'alice', text: 'never mind');
    expect((await db.messagesFor('room1')).single.linkPreview, isNull);
  });

  test('applyEdit rejects a spoofed edit (requestedBy != author)', () async {
    final db = await freshDb();
    await db.upsert(
      msg('01E', body: 'mine', from: 'alice'),
      roomId: 'room1',
    );

    await db.applyEdit('01E', requestedBy: 'bob', text: 'hijacked');

    final out = (await db.messagesFor('room1')).single;
    expect(out.body, 'mine');
    expect(out.edited, isFalse);
  });

  test('an edit that arrives before its target applies on upsert', () async {
    final db = await freshDb();
    // Edit lands first (target not yet stored).
    await db.applyEdit('01G', requestedBy: 'alice', text: 'the fix');
    expect(await db.messagesFor('room1'), isEmpty);

    // Target arrives later, authored by alice — the edit must apply.
    await db.upsert(
      msg('01G', body: 'teh fix', from: 'alice'),
      roomId: 'room1',
    );
    final out = (await db.messagesFor('room1')).single;
    expect(out.body, 'the fix');
    expect(out.edited, isTrue);
  });

  test('a spoofed edit before its target is dropped when it lands', () async {
    final db = await freshDb();
    // Edit names bob as editor, but the target is authored by alice.
    await db.applyEdit('01H', requestedBy: 'bob', text: 'hijacked');
    await db.upsert(
      msg('01H', body: 'mine', from: 'alice'),
      roomId: 'room1',
    );

    final out = (await db.messagesFor('room1')).single;
    expect(out.body, 'mine');
    expect(out.edited, isFalse);
  });

  test('the edited flag survives an upsert round-trip', () async {
    final db = await freshDb();
    await db.upsert(
      Msg(
        id: '01F',
        from: 'alice',
        to: 'room1',
        body: 'already fixed',
        ts: DateTime.utc(2026),
        edited: true,
      ),
      roomId: 'room1',
    );
    expect((await db.messagesFor('room1')).single.edited, isTrue);
  });

  test('highWaterMark returns the max stored id per room, null when '
      'empty', () async {
    final db = await freshDb();
    expect(await db.highWaterMark('room1'), isNull);
    await db.upsert(msg('01A'), roomId: 'room1');
    await db.upsert(msg('01C'), roomId: 'room1');
    await db.upsert(msg('01B'), roomId: 'room1');
    expect(await db.highWaterMark('room1'), '01C');
  });

  test('persists and reloads replyTo', () async {
    final db = await freshDb();
    await db.upsert(
      Msg(
        id: '01A',
        from: 'court',
        to: 'room1',
        body: 'hi',
        ts: DateTime.utc(2026, 6, 24, 12),
        replyTo: const ReplyRef(id: 'orig', author: 'kaitlyn', kind: 'photo'),
      ),
      roomId: 'room1',
    );
    final rows = await db.messagesFor('room1');
    expect(rows.single.replyTo!.id, 'orig');
    expect(rows.single.replyTo!.kind, 'photo');
  });

  test('a row without replyTo reloads as null', () async {
    final db = await freshDb();
    await db.upsert(msg('01A'), roomId: 'room1');
    expect((await db.messagesFor('room1')).single.replyTo, isNull);
  });

  group('composer drafts', () {
    const reply = ReplyRef(
      id: '01Q',
      author: 'kaitlyn',
      kind: 'text',
      text: 'dinner?',
    );

    test('a room with no saved draft reads back null', () async {
      final db = await freshDb();
      expect(await db.draftFor('room1'), isNull);
    });

    test('saveDraft round-trips text and the quoted reply', () async {
      final db = await freshDb();
      await db.saveDraft(
        'room1',
        const ComposerDraft(text: 'yes, 7pm', replyTo: reply),
      );
      final d = await db.draftFor('room1');
      expect(d!.text, 'yes, 7pm');
      expect(d.replyTo!.id, '01Q');
      expect(d.replyTo!.text, 'dinner?');
    });

    test('saveDraft overwrites the previous draft for the room', () async {
      final db = await freshDb();
      await db.saveDraft('room1', const ComposerDraft(text: 'first'));
      await db.saveDraft('room1', const ComposerDraft(text: 'second'));
      final d = await db.draftFor('room1');
      expect(d!.text, 'second');
      expect(d.replyTo, isNull);
    });

    test('drafts are scoped per room', () async {
      final db = await freshDb();
      await db.saveDraft('room1', const ComposerDraft(text: 'one'));
      await db.saveDraft('room2', const ComposerDraft(text: 'two'));
      expect((await db.draftFor('room1'))!.text, 'one');
      expect((await db.draftFor('room2'))!.text, 'two');
    });

    test('saving an empty draft deletes the stored one', () async {
      final db = await freshDb();
      await db.saveDraft('room1', const ComposerDraft(text: 'typing'));
      await db.saveDraft('room1', const ComposerDraft(text: '   '));
      expect(await db.draftFor('room1'), isNull);
    });

    test('a reply with no text is still a draft worth keeping', () async {
      final db = await freshDb();
      await db.saveDraft(
        'room1',
        const ComposerDraft(text: '', replyTo: reply),
      );
      expect((await db.draftFor('room1'))!.replyTo!.id, '01Q');
    });

    test(
      'a downgrade then re-upgrade reopens cleanly (drafts table kept)',
      () async {
        final raw = await databaseFactory.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            version: MessageDb.schemaVersion,
            onCreate: MessageDb.onCreate,
          ),
        );
        addTearDown(raw.close);
        await MessageDb.test(
          raw,
        ).saveDraft('room1', const ComposerDraft(text: 'kept'));
        // An older build opening the store only rewinds user_version.
        await raw.setVersion(4);
        await MessageDb.onUpgrade(raw, 4, MessageDb.schemaVersion);
        expect((await MessageDb.test(raw).draftFor('room1'))!.text, 'kept');
      },
    );

    test('a restored draft drops its reply chip once the quoted message was '
        'unsent by its author', () async {
      final db = await freshDb();
      await db.upsert(
        msg('01Q', body: 'dinner?', from: 'kaitlyn'),
        roomId: 'room1',
      );
      await db.saveDraft(
        'room1',
        const ComposerDraft(text: 'yes', replyTo: reply),
      );
      await db.applyDelete('01Q', requestedBy: 'kaitlyn');
      final d = await db.draftFor('room1');
      expect(d!.text, 'yes');
      expect(d.replyTo, isNull);
    });

    test('a reply chip quoting my own not-yet-echoed send (its clientMsgId) '
        'is dropped once that message is unsent', () async {
      final db = await freshDb();
      // The quoted row landed under its server id, keeping its clientMsgId.
      await db.upsert(
        Msg(
          id: '01S',
          from: 'court',
          to: 'room1',
          body: 'oops',
          ts: DateTime.utc(2026, 6, 24, 12),
          clientMsgId: 'cli-9',
        ),
        roomId: 'room1',
      );
      await db.saveDraft(
        'room1',
        const ComposerDraft(
          text: 'wait',
          replyTo: ReplyRef(id: 'cli-9', author: 'court', kind: 'text'),
        ),
      );
      await db.applyDelete('01S', requestedBy: 'court');
      expect((await db.draftFor('room1'))!.replyTo, isNull);
    });

    test('a spoofed tombstone (not the author) does not drop the reply '
        'chip', () async {
      final db = await freshDb();
      await db.saveDraft(
        'room1',
        const ComposerDraft(text: 'yes', replyTo: reply),
      );
      // Target not stored locally, so the tombstone is recorded; its
      // requester is not the quoted message's author.
      await db.applyDelete('01Q', requestedBy: 'mallory');
      expect((await db.draftFor('room1'))!.replyTo!.id, '01Q');
    });

    test('a reply-only draft whose target was unsent reads back as no '
        'draft', () async {
      final db = await freshDb();
      await db.saveDraft(
        'room1',
        const ComposerDraft(text: '', replyTo: reply),
      );
      await db.applyDelete('01Q', requestedBy: 'kaitlyn');
      expect(await db.draftFor('room1'), isNull);
    });

    test('reconcile drops the sending copy when a replay brought the message '
        'first', () async {
      final db = await freshDb();
      await db.upsert(msg('uuid-echo'), roomId: 'room1');
      await db.upsert(msg('01A'), roomId: 'room1');
      await db.reconcile('uuid-echo', msg('01A'));
      expect((await db.messagesFor('room1')).single.id, '01A');
    });

    test('clear wipes reads waiting to be confirmed (sign-out)', () async {
      final db = await freshDb();
      await db.savePendingRead('room1', '01A');
      expect(await db.pendingReads(), {'room1': '01A'});
      await db.clear();
      expect(await db.pendingReads(), isEmpty);
    });

    test('a v9 store upgrades and can save a read', () async {
      final raw = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: MessageDb.schemaVersion,
          onCreate: MessageDb.onCreate,
          singleInstance: false,
        ),
      );
      addTearDown(raw.close);
      await raw.execute('DROP TABLE pending_reads');
      await MessageDb.onUpgrade(raw, 9, MessageDb.schemaVersion);
      final db = MessageDb.test(raw);
      await db.savePendingRead('room1', '01A');
      expect(await db.pendingReads(), {'room1': '01A'});
    });

    test('clear wipes drafts (sign-out)', () async {
      final db = await freshDb();
      await db.saveDraft('room1', const ComposerDraft(text: 'secret'));
      await db.clear();
      expect(await db.draftFor('room1'), isNull);
    });
  });

  group('channel updates and hidden rows', () {
    test('a channel_update row round-trips through the cache', () async {
      final db = await freshDb();
      await db.upsert(
        Msg(
          id: '01C',
          from: 'court',
          to: 'room1',
          body: '',
          ts: DateTime.utc(2026, 6, 24, 12),
          channelUpdate: const ChannelUpdateContent(
            picture: SymbolPicture(ChannelSymbol.heart, ChannelColor.rose),
          ),
        ),
        roomId: 'room1',
      );
      final row = (await db.messagesFor('room1')).single;
      final pic = row.channelUpdate!.picture! as SymbolPicture;
      expect(pic.symbol, ChannelSymbol.heart);
      expect(pic.color, ChannelColor.rose);
      expect(row.isTimelineEvent, isTrue);
    });

    test(
      'a hidden row keeps its raw plaintext and is not searchable',
      () async {
        final db = await freshDb();
        const raw = '{"v":1,"kind":"poll"}';
        await db.upsert(
          Msg(
            id: '01H',
            from: 'court',
            to: 'room1',
            body: '',
            ts: DateTime.utc(2026, 6, 24, 12),
            unsupportedBody: raw,
          ),
          roomId: 'room1',
        );
        final row = (await db.messagesFor('room1')).single;
        expect(row.unsupportedBody, raw);
        expect(row.isHidden, isTrue);
        expect(await db.search('poll', roomId: 'room1'), isEmpty);
      },
    );

    test(
      'upgrading a v5 cache adds the new columns and keeps old rows',
      () async {
        final raw = await databaseFactory.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            version: MessageDb.schemaVersion,
            onCreate: MessageDb.onCreate,
          ),
        );
        addTearDown(raw.close);
        final db = MessageDb.test(raw);
        await db.upsert(msg('01A', body: 'old'), roomId: 'room1');
        // Rewind to the v5 shape: no channel_update / raw_body columns.
        await raw.execute('ALTER TABLE messages DROP COLUMN channel_update');
        await raw.execute('ALTER TABLE messages DROP COLUMN raw_body');
        await raw.setVersion(5);
        await MessageDb.onUpgrade(raw, 5, 6);
        final row = (await db.messagesFor('room1')).single;
        expect(row.body, 'old');
        expect(row.channelUpdate, isNull);
        expect(row.unsupportedBody, isNull);
      },
    );
  });

  group('the search index stays consistent with unsent messages', () {
    // The index holds only live rows. Removing a row it no longer holds damages
    // it, and SQLite then reports "database disk image is malformed" on writes.
    Future<(Database, MessageDb)> openRaw() async {
      final raw = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: MessageDb.schemaVersion,
          onCreate: MessageDb.onCreate,
          onUpgrade: MessageDb.onUpgrade,
          singleInstance: false,
        ),
      );
      addTearDown(raw.close);
      return (raw, MessageDb.test(raw));
    }

    // Structure only: for an external-content table this doesn't compare the
    // index with `messages`, so tests also check what search returns.
    Future<void> expectIndexIntact(Database raw) => raw.execute(
      "INSERT INTO messages_fts(messages_fts) VALUES('integrity-check')",
    );

    test('a read receipt for an unsent message leaves it intact', () async {
      final (raw, db) = await openRaw();
      await db.upsert(msg('01A', body: 'unsent words'), roomId: 'room1');
      await db.upsert(msg('01B', body: 'kept words'), roomId: 'room1');
      await db.applyDelete('01A', requestedBy: 'alice');

      // Reconnects keep re-sending the read state of my own sent messages,
      // including ones I later unsent.
      for (var i = 0; i < 5; i++) {
        await db.markRead(['01A', '01B']);
      }

      await expectIndexIntact(raw);
      final hits = await db.search('words');
      expect(hits.map((h) => h.messageId), ['01B']);
    });

    test('an unsend replayed on reconnect leaves it intact', () async {
      final (raw, db) = await openRaw();
      await db.upsert(msg('01A', body: 'unsent words'), roomId: 'room1');
      // Several, since the old trigger's first redundant update could succeed
      // and only a later one failed.
      for (var i = 0; i < 4; i++) {
        await db.applyDelete('01A', requestedBy: 'alice');
      }

      await expectIndexIntact(raw);
      expect(await db.search('unsent'), isEmpty);
    });

    test('deleting an unsent message for me leaves it intact', () async {
      final (raw, db) = await openRaw();
      await db.upsert(msg('01A', body: 'unsent words'), roomId: 'room1');
      await db.applyDelete('01A', requestedBy: 'alice');
      await db.deleteForMe('01A');

      await expectIndexIntact(raw);
    });

    test('live messages still index, edit and search as before', () async {
      final (raw, db) = await openRaw();
      await db.upsert(msg('01A', body: 'before'), roomId: 'room1');
      await db.applyEdit('01A', requestedBy: 'alice', text: 'after');
      await db.markRead(['01A']);

      await expectIndexIntact(raw);
      expect((await db.search('after')).map((h) => h.messageId), ['01A']);
      expect(await db.search('before'), isEmpty);
    });

    test('upgrading from v7 fixes a store with an unsent message', () async {
      final (raw, db) = await openRaw();
      // A v7 store: the triggers removed a row from the index on every update.
      await raw.execute('DROP TRIGGER messages_ad');
      await raw.execute('DROP TRIGGER messages_au');
      await raw.execute('''
        CREATE TRIGGER messages_ad AFTER DELETE ON messages BEGIN
          INSERT INTO messages_fts(messages_fts, rowid, body)
            VALUES('delete', old.rowid, old.body);
        END
      ''');
      await raw.execute('''
        CREATE TRIGGER messages_au AFTER UPDATE ON messages BEGIN
          INSERT INTO messages_fts(messages_fts, rowid, body)
            VALUES('delete', old.rowid, old.body);
          INSERT INTO messages_fts(rowid, body)
            SELECT new.rowid, new.body WHERE new.deleted = 0;
        END
      ''');
      await db.upsert(msg('01A', body: 'unsent words'), roomId: 'room1');
      await db.upsert(msg('01B', body: 'kept words'), roomId: 'room1');
      await db.saveDraft('room1', const ComposerDraft(text: 'my draft'));
      await db.applyDelete('01A', requestedBy: 'alice');
      await expectLater(
        db.markRead(['01A', '01B']),
        throwsA(anything),
        reason: 'the bug this upgrade fixes',
      );

      await MessageDb.onUpgrade(raw, 7, MessageDb.schemaVersion);

      await db.markRead(['01A', '01B']);
      await db.deleteForMe('01A');
      await expectIndexIntact(raw);
      // Nothing else is touched: no wipe, no replay.
      expect((await db.search('words')).map((h) => h.messageId), ['01B']);
      final kept = await db.messagesFor('room1');
      expect(kept.map((m) => m.id), ['01B']);
      expect(kept.single.sendStatus, SendStatus.read);
      expect((await db.draftFor('room1'))?.text, 'my draft');
    });

    test('upgrading from v7 rebuilds the index from live rows only', () async {
      final (raw, db) = await openRaw();
      await db.upsert(msg('01A', body: 'unsent words'), roomId: 'room1');
      await db.upsert(msg('01B', body: 'kept words'), roomId: 'room1');
      await db.saveDraft('room1', const ComposerDraft(text: 'my draft'));
      await db.applyDelete('01A', requestedBy: 'alice');
      // The old triggers could leave the index out of step without failing.
      // Put it out of step both ways: an entry for the unsent row, none for
      // a live one.
      await raw.execute(
        'INSERT INTO messages_fts(rowid, body) '
        "SELECT rowid, 'ghost' FROM messages WHERE id = '01A'",
      );
      await raw.execute(
        "INSERT INTO messages_fts(messages_fts, rowid, body) "
        "SELECT 'delete', rowid, body FROM messages WHERE id = '01B'",
      );

      await MessageDb.onUpgrade(raw, 7, MessageDb.schemaVersion);

      Future<int> indexed(String term) async => (await raw.rawQuery(
        'SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?',
        [term],
      )).length;
      expect(await indexed('ghost'), 0);
      expect(await indexed('unsent'), 0, reason: 'unsent text stays out');
      expect(await indexed('kept'), 1);
      expect((await db.search('kept')).map((h) => h.messageId), ['01B']);
      // Only the index is rebuilt.
      expect((await db.draftFor('room1'))?.text, 'my draft');
      expect((await db.messagesFor('room1')).map((m) => m.id), ['01B']);
    });

    test(
      'upgrading twice is safe, as a downgrade rewinds the version',
      () async {
        final (raw, db) = await openRaw();
        await MessageDb.onUpgrade(raw, 7, MessageDb.schemaVersion);
        await MessageDb.onUpgrade(raw, 7, MessageDb.schemaVersion);

        await db.upsert(msg('01A', body: 'words'), roomId: 'room1');
        await expectIndexIntact(raw);
        expect(await db.search('words'), hasLength(1));
      },
    );
  });

  group('delete for me', () {
    test('deleteForMe hides any message from messagesFor, including the '
        'partner\'s', () async {
      final db = await freshDb();
      await db.upsert(msg('01A', from: 'alice'), roomId: 'room1');
      await db.upsert(msg('01B', from: 'bob'), roomId: 'room1');
      await db.upsert(msg('01C', from: 'bob'), roomId: 'room1');

      await db.deleteForMe('01B');
      await db.deleteForMe('01A');

      expect((await db.messagesFor('room1')).map((m) => m.id), ['01C']);
    });

    test('a deleted-for-me message stays hidden when it replays', () async {
      final db = await freshDb();
      await db.upsert(msg('01A', from: 'bob'), roomId: 'room1');
      await db.deleteForMe('01A');

      await db.upsert(msg('01A', from: 'bob'), roomId: 'room1');

      expect(await db.messagesFor('room1'), isEmpty);
    });

    test('deleteForMe removes the plaintext from the local cache, keeping '
        'only the id', () async {
      final raw = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: MessageDb.schemaVersion,
          onCreate: MessageDb.onCreate,
        ),
      );
      addTearDown(raw.close);
      final db = MessageDb.test(raw);
      await db.upsert(
        msg('01A', body: 'private', from: 'bob'),
        roomId: 'room1',
      );

      await db.deleteForMe('01A');

      expect(await raw.query('messages'), isEmpty);
      expect(await db.deletedForMeIds(), {'01A'});
    });

    test('an edit to a deleted-for-me message stores nothing', () async {
      final raw = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: MessageDb.schemaVersion,
          onCreate: MessageDb.onCreate,
        ),
      );
      addTearDown(raw.close);
      final db = MessageDb.test(raw);
      await db.upsert(msg('01A', from: 'bob'), roomId: 'room1');
      await db.deleteForMe('01A');

      await db.applyEdit('01A', requestedBy: 'bob', text: 'new words');

      expect(await raw.query('pending_edits'), isEmpty);
      expect(await raw.query('messages'), isEmpty);
    });

    test('a replay of a deleted-for-me id still advances the high-water-'
        'mark', () async {
      final db = await freshDb();
      await db.deleteForMe('01Z');
      await db.upsert(msg('01Z', from: 'bob'), roomId: 'room1');
      expect(await db.highWaterMark('room1'), '01Z');
    });

    test('a restored draft drops its reply chip once the quoted message was '
        'deleted for me', () async {
      final db = await freshDb();
      await db.upsert(
        msg('01Q', body: 'dinner?', from: 'bob'),
        roomId: 'room1',
      );
      await db.saveDraft(
        'room1',
        const ComposerDraft(
          text: 'yes',
          replyTo: ReplyRef(
            id: '01Q',
            author: 'bob',
            kind: 'text',
            text: 'dinner?',
          ),
        ),
      );

      await db.deleteForMe('01Q');

      final draft = await db.draftFor('room1');
      expect(draft!.text, 'yes');
      expect(draft.replyTo, isNull);
    });

    test('clear wipes deleted-for-me ids', () async {
      final db = await freshDb();
      await db.upsert(msg('01A'), roomId: 'room1');
      await db.deleteForMe('01A');

      await db.clear();
      await db.upsert(msg('01A'), roomId: 'room1');

      expect((await db.messagesFor('room1')).length, 1);
    });

    test('a v6 store upgrades and can delete for me', () async {
      final raw = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: MessageDb.schemaVersion,
          onCreate: MessageDb.onCreate,
        ),
      );
      addTearDown(raw.close);
      // Rewind to the v6 shape: no deleted_for_me table.
      await raw.execute('DROP TABLE deleted_for_me');
      await raw.setVersion(6);
      await MessageDb.onUpgrade(raw, 6, MessageDb.schemaVersion);

      final db = MessageDb.test(raw);
      await db.upsert(msg('01A'), roomId: 'room1');
      await db.deleteForMe('01A');
      expect(await db.messagesFor('room1'), isEmpty);
    });
  });

  group('purge room (channel deleted)', () {
    const photo = AttachmentDescriptor(
      blobKey: 'blob-room1',
      contentKeyB64: 'k',
      nonceB64: 'n',
      mime: 'image/jpeg',
      filename: 'a.jpg',
      size: 10,
      width: 1,
      height: 1,
      durationMs: null,
      thumbB64: '',
    );
    Msg inRoom(String id, String room, {String body = 'hello'}) => Msg(
      id: id,
      from: 'bob',
      to: room,
      body: body,
      ts: DateTime.utc(2026, 6, 24, 12),
    );

    test(
      'purgeRoom removes every trace of the room and nothing else',
      () async {
        final db = await freshDb();
        await db.upsert(
          inRoom('01A', 'room1', body: 'secret plan'),
          roomId: 'room1',
        );
        await db.upsert(inRoom('01B', 'room1', body: 'other'), roomId: 'room1');
        await db.upsert(
          inRoom('01C', 'room2', body: 'secret garden'),
          roomId: 'room2',
        );
        await db.saveDraft('room1', const ComposerDraft(text: 'half typed'));
        await db.saveDraft('room2', const ComposerDraft(text: 'keep me'));
        await db.applyDelete('01B', requestedBy: 'bob');
        await db.deleteForMe('01A');
        // A pending edit for a room1 message that isn't stored (raced ahead).
        await db.applyEdit('01Z', requestedBy: 'bob', text: 'later');
        await db.upsert(inRoom('01Z', 'room1'), roomId: 'room1');

        await db.purgeRoom('room1');

        expect(await db.messagesFor('room1'), isEmpty);
        expect(await db.highWaterMark('room1'), isNull);
        expect(await db.draftFor('room1'), isNull);
        expect((await db.search('secret')).map((h) => h.messageId), ['01C']);
        // 01A's row went with Delete for Me, so its id can't be tied to room1
        // any more; it stays as a bare id (no plaintext, and the room is gone).
        expect(await db.roomIds(), {'room2'});
        // room2 untouched.
        expect((await db.messagesFor('room2')).single.id, '01C');
        expect((await db.draftFor('room2'))!.text, 'keep me');
        expect(await db.highWaterMark('room2'), '01C');
      },
    );

    test('purgeRoom returns the room\'s attachment descriptors', () async {
      final db = await freshDb();
      await db.upsert(
        Msg(
          id: '01P',
          from: 'bob',
          to: 'room1',
          body: '',
          ts: DateTime.utc(2026),
          attachment: photo,
        ),
        roomId: 'room1',
      );
      await db.upsert(inRoom('01T', 'room1'), roomId: 'room1');

      final gone = await db.purgeRoom('room1');

      expect(gone.map((d) => d.blobKey), ['blob-room1']);
    });

    test('purgeRoom also returns a channel photo set in the room', () async {
      final db = await freshDb();
      await db.upsert(
        Msg(
          id: '01C',
          from: 'bob',
          to: 'room1',
          body: '',
          ts: DateTime.utc(2026),
          channelUpdate: const ChannelUpdateContent(
            picture: PhotoPicture(photo),
          ),
        ),
        roomId: 'room1',
      );

      final gone = await db.purgeRoom('room1');

      expect(gone.map((d) => d.blobKey), ['blob-room1']);
    });

    test('roomIds lists rooms with any local data', () async {
      final db = await freshDb();
      await db.upsert(inRoom('01A', 'room1'), roomId: 'room1');
      await db.saveDraft('room3', const ComposerDraft(text: 'only a draft'));
      expect(await db.roomIds(), {'room1', 'room3'});
    });
  });
}
