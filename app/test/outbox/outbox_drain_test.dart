import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/outbox/outbox_drain.dart';
import 'package:littlelove/outbox/outbox_store.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeSender {
  final List<Map<String, Object?>> sent = [];
  bool throwOnNext = false;
  void send(SendFrame frame) {
    if (throwOnNext) {
      throwOnNext = false;
      throw StateError('socket closed');
    }
    sent.add(frame.toJson());
  }
}

/// No bubbles: these tests are about what goes out.
MessageStore _messages(String roomId) {
  final container = ProviderContainer();
  addTearDown(container.dispose);
  return container.read(messageStoreProvider(roomId).notifier);
}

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

  test('drain sends all pending rows in created_at order', () async {
    final s = await freshStore();
    final sender = _FakeSender();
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
    final drain = OutboxDrain(store: s, send: sender.send, messages: _messages);
    await drain.runOnce();
    expect(sender.sent.map((m) => m['client_msg_id']).toList(), ['a', 'b']);
    // Rows are NOT removed by drain — that happens on echo.
    expect((await s.pending()).length, 2);
    expect((await s.pending()).first.attempts, 1);
  });

  test('drain stops at the first send error and records last_error', () async {
    final s = await freshStore();
    final sender = _FakeSender()..throwOnNext = true;
    await s.enqueue(
      clientMsgId: 'a',
      roomId: 'r1',
      bodies: {'k': 'ct'},
      createdAt: DateTime.utc(2026, 6, 13),
    );
    final drain = OutboxDrain(store: s, send: sender.send, messages: _messages);
    await drain.runOnce();
    expect(sender.sent, isEmpty);
    final row = (await s.pending()).single;
    expect(row.attempts, 1);
    expect(row.lastError, contains('socket closed'));
  });

  test('resetCycle(clientMsgId) lets a retry re-send the same row', () async {
    final s = await freshStore();
    final sender = _FakeSender();
    await s.enqueue(
      clientMsgId: 'a',
      roomId: 'r1',
      bodies: {'k': 'ct'},
      createdAt: DateTime.utc(2026, 6, 13),
    );
    final drain = OutboxDrain(store: s, send: sender.send, messages: _messages);
    await drain.runOnce();
    expect(sender.sent.length, 1);

    // Without resetCycle, the dedup set blocks a second send of the same row.
    await drain.runOnce();
    expect(sender.sent.length, 1);

    // Clearing just this id (mirrors what _retry does) re-sends it.
    drain.resetCycle(clientMsgId: 'a');
    await drain.runOnce();
    expect(sender.sent.length, 2);
  });

  test('kick is idempotent — concurrent kicks coalesce', () async {
    final s = await freshStore();
    final sender = _FakeSender();
    await s.enqueue(
      clientMsgId: 'a',
      roomId: 'r1',
      bodies: {'k': 'ct'},
      createdAt: DateTime.utc(2026, 6, 13),
    );
    final drain = OutboxDrain(store: s, send: sender.send, messages: _messages);
    final f1 = drain.kick();
    final f2 = drain.kick();
    await Future.wait([f1, f2]);
    expect(sender.sent.length, 1);
  });

  test('a queued send goes out with what it was labelled as', () async {
    final s = await freshStore();
    final sender = _FakeSender();
    await s.enqueueFrame(
      const SendFrame(
        roomId: 'r1',
        bodies: {'k': 'ct'},
        clientMsgId: 'a',
        notify: SendNotify.silent,
        unsends: '01JTARGET',
      ),
    );
    await OutboxDrain(
      store: s,
      send: sender.send,
      messages: _messages,
    ).runOnce();
    expect(sender.sent.single['notify'], 'silent');
    expect(sender.sent.single['unsends'], '01JTARGET');
  });
}
