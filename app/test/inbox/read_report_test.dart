import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/app_lock/looking.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/read_report.dart';
import 'package:littlelove/inbox/read_state_provider.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/inbox/select_room.dart';
import 'package:littlelove/inbox/server_unread.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:littlelove/wire/message.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/test_read_state.dart';

class _FakeConn implements LiveConnection {
  final List<Map<String, Object?>> sent = [];
  List<Object?> get reads => [
    for (final m in sent)
      if (m['kind'] == 'MarkRead') m['up_to_message_id'],
  ];
  @override
  Stream<RoomServerFrame> get incoming => const Stream.empty();
  @override
  void send(Object payload) => sent.add(payload as Map<String, Object?>);
  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() async {}
}

Msg _msg(String id, {String? clientMsgId}) => Msg(
  id: id,
  clientMsgId: clientMsgId,
  from: 'kaitlyn',
  to: 'room1',
  body: 'x',
  ts: DateTime.utc(2026, 6, 10, 12),
);

const _key = (me: 'court', roomId: 'room1');

void main() {
  setUpAll(sqfliteFfiInit);

  late Database raw;
  late MessageDb db;
  setUp(() async {
    raw = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: MessageDb.schemaVersion,
        onCreate: MessageDb.onCreate,
        singleInstance: false,
      ),
    );
    db = MessageDb.test(raw);
  });
  tearDown(() => raw.close());

  /// An app session over the same saved data. Each connection comes from
  /// [connect]; an unfinished one is the phone being offline.
  ProviderContainer session(Future<LiveConnection> Function() connect) {
    final c = ProviderContainer(
      overrides: [
        hermeticReadStateStore(),
        messageDbProvider.overrideWith((_) async => db),
        liveConnectionProvider.overrideWith((_) => connect()),
      ],
    );
    addTearDown(c.dispose);
    c.listen(readReportProvider, (_, _) {});
    return c;
  }

  Future<LiveConnection> offline() => Completer<LiveConnection>().future;

  test('a chat read offline is reported once there is a connection', () async {
    final conn = _FakeConn();
    final online = Completer<LiveConnection>();
    final c = session(() => online.future);
    await c.read(readReportProvider.notifier).loaded;
    c.read(messageStoreProvider('room1').notifier).add(_msg('01JA'));

    markRoomRead(c, 'room1');
    expect(conn.reads, isEmpty);

    online.complete(conn);
    await c.read(liveConnectionProvider.future);
    await pumpEventQueue();
    expect(conn.reads, ['01JA']);
  });

  test('a read made offline survives the app being closed', () async {
    final first = session(offline);
    await first.read(readReportProvider.notifier).loaded;
    first.read(messageStoreProvider('room1').notifier).add(_msg('01JA'));
    markRoomRead(first, 'room1');
    await pumpEventQueue();
    first.dispose();

    final conn = _FakeConn();
    final second = session(() async => conn);
    await second.read(readReportProvider.notifier).loaded;
    await pumpEventQueue();
    expect(conn.reads, ['01JA']);
  });

  test('a read is repeated until the server confirms it', () async {
    final conns = [_FakeConn(), _FakeConn(), _FakeConn()];
    var next = 0;
    final c = session(() async => conns[next++]);
    await c.read(readReportProvider.notifier).loaded;
    await pumpEventQueue();
    c.read(messageStoreProvider('room1').notifier).add(_msg('01JA'));
    markRoomRead(c, 'room1');
    expect(conns[0].reads, ['01JA']);

    c.invalidate(liveConnectionProvider);
    await pumpEventQueue();
    expect(conns[1].reads, ['01JA']);

    c.read(readReportProvider.notifier).confirmed('room1', '01JA');
    await pumpEventQueue();
    expect(await db.pendingReads(), isEmpty);
    c.invalidate(liveConnectionProvider);
    await pumpEventQueue();
    expect(conns[2].reads, isEmpty);
  });

  test('confirming an older read keeps the newer one waiting', () async {
    final c = session(offline);
    final report = c.read(readReportProvider.notifier);
    await report.loaded;
    final store = c.read(messageStoreProvider('room1').notifier);
    store.add(_msg('01JA'));
    markRoomRead(c, 'room1');
    store.add(_msg('01JB'));
    markRoomRead(c, 'room1');

    report.confirmed('room1', '01JA');
    await pumpEventQueue();
    expect(c.read(readReportProvider), {'room1': '01JB'});
    expect(await db.pendingReads(), {'room1': '01JB'});
  });

  test('a read covers messages the chat shows no row for', () async {
    final conn = _FakeConn();
    final c = session(() async => conn);
    await c.read(readReportProvider.notifier).loaded;
    c.read(messageStoreProvider('room1').notifier).add(_msg('01JA'));
    // A reaction and an edit came in after it.
    c.read(readReportProvider.notifier)
      ..received('room1', '01JC')
      ..received('room1', '01JB');
    markRoomRead(c, 'room1');
    expect(conn.reads, ['01JC']);
  });

  test('a message still being sent is never a read mark', () async {
    final conn = _FakeConn();
    final c = session(() async => conn);
    await c.read(readReportProvider.notifier).loaded;
    final store = c.read(messageStoreProvider('room1').notifier);
    store.add(_msg('01JA'));
    // Its id is a UUID until the server names it, and sorts after every ULID.
    store.add(_msg('f47ac10b', clientMsgId: 'f47ac10b'));
    markRoomRead(c, 'room1');
    expect(conn.reads, ['01JA']);
  });

  test('nothing is read while nobody is looking', () async {
    final conn = _FakeConn();
    final c = session(() async => conn);
    await c.read(readReportProvider.notifier).loaded;
    c.read(messageStoreProvider('room1').notifier).add(_msg('01JA'));
    c.read(lookingProvider.notifier).set(false);
    markRoomRead(c, 'room1');
    expect(conn.reads, isEmpty);
    expect(c.read(readStateProvider), isEmpty);
  });

  group('the unread count', () {
    test('is the server\'s, whatever this phone would count', () async {
      final c = session(offline);
      await c.read(readReportProvider.notifier).loaded;
      c.listen(roomUnreadCountProvider(_key), (_, _) {});
      c.read(messageStoreProvider('room1').notifier).add(_msg('01JA'));
      expect(c.read(roomUnreadCountProvider(_key)), 1);
      c.read(serverUnreadProvider.notifier).set('room1', 4);
      expect(c.read(roomUnreadCountProvider(_key)), 4);
    });

    test('is 0 from the moment the chat is read', () async {
      final c = session(offline);
      await c.read(readReportProvider.notifier).loaded;
      c.listen(roomUnreadCountProvider(_key), (_, _) {});
      c.read(messageStoreProvider('room1').notifier).add(_msg('01JA'));
      c.read(serverUnreadProvider.notifier).set('room1', 4);
      markRoomRead(c, 'room1');
      expect(c.read(roomUnreadCountProvider(_key)), 0);
      // A count from before the server heard about it changes nothing.
      c.read(serverUnreadProvider.notifier).set('room1', 5);
      expect(c.read(roomUnreadCountProvider(_key)), 0);
    });

    test(
      'still works with a server that neither counts nor confirms',
      () async {
        final c = session(offline);
        await c.read(readReportProvider.notifier).loaded;
        c.listen(roomUnreadCountProvider(_key), (_, _) {});
        final store = c.read(messageStoreProvider('room1').notifier);
        store.add(_msg('01JA'));
        markRoomRead(c, 'room1');
        expect(c.read(roomUnreadCountProvider(_key)), 0);
        store.add(
          Msg(
            id: '01JB',
            from: 'kaitlyn',
            to: 'room1',
            body: 'x',
            ts: DateTime.now().toUtc().add(const Duration(minutes: 1)),
          ),
        );
        expect(c.read(roomUnreadCountProvider(_key)), 1);
      },
    );

    test('forgets everything when the account goes', () async {
      final c = session(offline);
      final report = c.read(readReportProvider.notifier)..received('a', '01JA');
      c.invalidate(readReportProvider);
      c.read(readReportProvider);
      report.report('a');
      expect(c.read(readReportProvider), isEmpty);
    });

    test('of every chat is unknown until the server has sent them', () async {
      final c = session(() async => _FakeConn());
      await c.read(liveConnectionProvider.future);
      c.read(inboxStateProvider.notifier).setRooms([
        for (final id in ['room1', 'room2'])
          Room(
            roomId: id,
            name: '',
            members: const [],
            createdAt: DateTime.utc(2026),
          ),
      ]);
      c.listen(knownTotalUnreadProvider('court'), (_, _) {});
      expect(c.read(knownTotalUnreadProvider('court')), isNull);
      // The list is in, but one chat's count isn't yet.
      c.read(inboxSyncedProvider.notifier).state = true;
      c.read(serverUnreadProvider.notifier).set('room1', 2);
      expect(c.read(knownTotalUnreadProvider('court')), isNull);
      c.read(serverUnreadProvider.notifier).set('room2', 1);
      expect(c.read(knownTotalUnreadProvider('court')), 3);
    });
  });

  test('a deleted channel leaves no read waiting', () async {
    final c = session(offline);
    final report = c.read(readReportProvider.notifier);
    await report.loaded;
    c.read(messageStoreProvider('room1').notifier).add(_msg('01JA'));
    markRoomRead(c, 'room1');
    await pumpEventQueue();
    await db.purgeRoom('room1');
    report.forget('room1');
    expect(c.read(readReportProvider), isEmpty);
    expect(await db.pendingReads(), isEmpty);
  });
}
