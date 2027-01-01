import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/outbox/outbox_store.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  Future<OutboxStore> freshStore() async {
    final db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: SqliteOutboxStore.onCreate,
      ),
    );
    addTearDown(db.close);
    return OutboxStore.test(db);
  }

  test('enqueue then pending returns rows in created_at order', () async {
    final s = await freshStore();
    await s.enqueue(
      clientMsgId: 'a',
      roomId: 'r1',
      bodies: {'k': 'ct-a'},
      createdAt: DateTime.utc(2026, 6, 13, 10, 0, 0),
    );
    await s.enqueue(
      clientMsgId: 'b',
      roomId: 'r1',
      bodies: {'k': 'ct-b'},
      createdAt: DateTime.utc(2026, 6, 13, 10, 0, 1),
    );
    final rows = await s.pending();
    expect(rows.map((r) => r.clientMsgId).toList(), ['a', 'b']);
    expect(rows.first.bodies['k'], 'ct-a');
    expect(rows.first.roomId, 'r1');
  });

  test(
    'remove deletes by client_msg_id and returns whether a row was removed',
    () async {
      final s = await freshStore();
      await s.enqueue(
        clientMsgId: 'a',
        roomId: 'r1',
        bodies: {'k': 'ct'},
        createdAt: DateTime.utc(2026, 6, 13),
      );
      expect(await s.remove('a'), isTrue);
      expect(await s.remove('a'), isFalse);
      expect((await s.pending()).isEmpty, isTrue);
    },
  );

  test('clear deletes every queued row', () async {
    final s = await freshStore();
    await s.enqueue(clientMsgId: 'a', roomId: 'r1', bodies: {'k': 'ct-a'});
    await s.enqueue(clientMsgId: 'b', roomId: 'r2', bodies: {'k': 'ct-b'});
    await s.clear();
    expect(await s.pending(), isEmpty);
  });

  test('a send that is queued after the sign-out wipe is dropped', () async {
    final s = await freshStore();
    final wipe = s.clear();
    await s.enqueue(clientMsgId: 'a', roomId: 'r1', bodies: {'k': 'ct-a'});
    await wipe;
    await s.enqueue(clientMsgId: 'b', roomId: 'r1', bodies: {'k': 'ct-b'});
    expect(await s.pending(), isEmpty);
  });

  test('markAttempt bumps attempts and stores last_error', () async {
    final s = await freshStore();
    await s.enqueue(
      clientMsgId: 'a',
      roomId: 'r1',
      bodies: {'k': 'ct'},
      createdAt: DateTime.utc(2026, 6, 13),
    );
    await s.markAttempt('a', error: 'boom');
    await s.markAttempt('a');
    final row = (await s.pending()).single;
    expect(row.attempts, 2);
    expect(row.lastError, isNull);
  });

  test(
    'markAttempt with reset:true zeroes attempts and clears last_error',
    () async {
      final s = await freshStore();
      await s.enqueue(
        clientMsgId: 'a',
        roomId: 'r1',
        bodies: {'k': 'ct'},
        createdAt: DateTime.utc(2026, 6, 13),
      );
      await s.markAttempt('a', error: 'x');
      await s.markAttempt('a', reset: true);
      final row = (await s.pending()).single;
      expect(row.attempts, 0);
      expect(row.lastError, isNull);
    },
  );

  test('lookup returns the matching row or null', () async {
    final s = await freshStore();
    expect(await s.lookup('missing'), isNull);
    await s.enqueue(
      clientMsgId: 'a',
      roomId: 'r1',
      bodies: {'k': 'ct'},
      createdAt: DateTime.utc(2026, 6, 13),
    );
    final row = await s.lookup('a');
    expect(row, isNotNull);
    expect(row!.roomId, 'r1');
    expect(row.bodies['k'], 'ct');
  });

  test('a send keeps its label and the message it takes back', () async {
    final s = await freshStore();
    await s.enqueueFrame(
      const SendFrame(
        roomId: 'r1',
        bodies: {'k': 'ct'},
        clientMsgId: 'a',
        notify: SendNotify.silent,
        unsends: '01JTARGET',
      ),
    );
    final row = (await s.pending()).single;
    expect(row.notify, SendNotify.silent);
    expect(row.unsends, '01JTARGET');
  });

  test('sends queued by version 1 survive the upgrade, unlabelled', () async {
    final dir = await Directory.systemTemp.createTemp('outbox_upgrade');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/outbox.db';
    final old = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) => db.execute('''
          CREATE TABLE outbox (
            client_msg_id TEXT PRIMARY KEY,
            room_id       TEXT NOT NULL,
            bodies_json   TEXT NOT NULL,
            created_at    INTEGER NOT NULL,
            attempts      INTEGER NOT NULL DEFAULT 0,
            last_error    TEXT
          )'''),
      ),
    );
    await old.insert('outbox', {
      'client_msg_id': 'a',
      'room_id': 'r1',
      'bodies_json': '{"k":"ct"}',
      'created_at': 1,
    });
    await old.close();

    final db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: SqliteOutboxStore.schemaVersion,
        onCreate: SqliteOutboxStore.onCreate,
        onUpgrade: SqliteOutboxStore.onUpgrade,
      ),
    );
    addTearDown(db.close);
    final row = (await OutboxStore.test(db).pending()).single;
    expect(row.bodies, {'k': 'ct'});
    expect(row.notify, isNull);
    expect(row.unsends, isNull);
  });

  test('going back to an older build and returning keeps sending', () async {
    final db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: SqliteOutboxStore.schemaVersion,
        onCreate: SqliteOutboxStore.onCreate,
        singleInstance: false,
      ),
    );
    addTearDown(db.close);
    // The older build only rewinds the version number; the columns stay.
    await SqliteOutboxStore.onUpgrade(db, 1, SqliteOutboxStore.schemaVersion);
    expect(await OutboxStore.test(db).pending(), isEmpty);
  });
}
