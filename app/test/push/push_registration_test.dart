import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/inbox/active_room_provider.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/read_report.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/inbox/server_unread.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/push/push_bootstrap.dart';
import 'package:littlelove/push/push_registration.dart';
import 'package:littlelove/push/push_service.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/test_read_state.dart';

class _FakeConn implements LiveConnection {
  final List<Map<String, Object?>> sent = [];
  List<Map<String, Object?>> kind(String k) => [
    for (final m in sent)
      if (m['kind'] == k) m,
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

class _FakePush implements PushService {
  void Function(String, String)? token;
  void Function(String)? tap;
  String? pendingLaunch;
  final List<String> calls = [];

  @override
  void onToken(void Function(String hexToken, String environment) cb) =>
      token = cb;
  @override
  void onTap(void Function(String roomId) cb) => tap = cb;
  @override
  void onVoipToken(void Function(String hexToken, String environment) cb) {}
  @override
  Future<String?> voipToken() async => 'VOIP';
  @override
  Future<String> apnsEnvironment() async => 'sandbox';
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<String?> takePendingLaunchRoom() async {
    final room = pendingLaunch;
    pendingLaunch = null;
    return room;
  }

  @override
  Future<void> setPalette(String key) async {}
  @override
  Future<void> setPartnerName(String name) async {}
  @override
  Future<void> setBadge(int count) async => calls.add('badge $count');
  @override
  Future<void> clearRoom(String roomId) async => calls.add('clear $roomId');
  @override
  Future<void> unregister() async => calls.add('unregister');
}

class _MemoryIds implements DeviceIdStore {
  final Map<String, String> _values = {};
  @override
  Future<String?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, String value) async => _values[key] = value;
}

Room _room(String id) => Room(
  roomId: id,
  name: '',
  members: const [],
  createdAt: DateTime.utc(2026),
);

void main() {
  setUpAll(sqfliteFfiInit);

  Future<(ProviderContainer, _FakePush)> session(
    Future<LiveConnection> Function() connect,
  ) async {
    final raw = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: MessageDb.schemaVersion,
        onCreate: MessageDb.onCreate,
        singleInstance: false,
      ),
    );
    addTearDown(raw.close);
    final push = _FakePush();
    final c = ProviderContainer(
      overrides: [
        hermeticReadStateStore(),
        accountProvider.overrideWith((_) async => null),
        messageDbProvider.overrideWith((_) async => MessageDb.test(raw)),
        pushServiceProvider.overrideWithValue(push),
        deviceIdStoreProvider.overrideWithValue(_MemoryIds()),
        liveConnectionProvider.overrideWith((_) => connect()),
      ],
    );
    addTearDown(c.dispose);
    return (c, push);
  }

  test('tokens that arrive offline are registered on connecting, and again on '
      'every new connection', () async {
    final conns = [_FakeConn(), _FakeConn()];
    var next = 0;
    final gate = Completer<void>();
    final (c, push) = await session(() async {
      await gate.future;
      return conns[next++];
    });
    c.listen(pushRegistrationProvider, (_, _) {});
    push.token!('ALERT', 'sandbox');
    await pumpEventQueue();
    gate.complete();
    await pumpEventQueue();
    expect(conns[0].kind('RegisterPush').map((m) => m['apns_token']).toSet(), {
      'ALERT',
      'VOIP',
    });

    c.invalidate(liveConnectionProvider);
    await pumpEventQueue();
    expect(conns[1].kind('RegisterPush').map((m) => m['apns_token']).toSet(), {
      'ALERT',
      'VOIP',
    });
  });

  test('signing out unregisters with the server and the phone', () async {
    final conn = _FakeConn();
    final (c, push) = await session(() async => conn);
    await c.read(liveConnectionProvider.future);
    await c.read(pushUnregisterProvider)();
    expect(conn.kind('UnregisterPush'), hasLength(1));
    expect(push.calls, ['unregister']);
  });

  test('signing out offline still unregisters the phone', () async {
    final (c, push) = await session(() => Completer<LiveConnection>().future);
    await c.read(pushUnregisterProvider)();
    expect(push.calls, ['unregister']);
  });

  group('the badge', () {
    Future<(ProviderContainer, _FakePush)> synced() async {
      final (c, push) = await session(() async => _FakeConn());
      await c.read(liveConnectionProvider.future);
      c.read(inboxStateProvider.notifier).setRooms([_room('a'), _room('b')]);
      c.listen(badgeSyncProvider('court'), (_, _) {});
      await c.pump();
      return (c, push);
    }

    test('is left alone until every count is in', () async {
      final (c, push) = await synced();
      expect(push.calls, isEmpty);
      c.read(inboxSyncedProvider.notifier).state = true;
      final counts = c.read(serverUnreadProvider.notifier)..set('a', 2);
      await c.pump();
      expect(push.calls, isEmpty);
      counts.set('b', 1);
      await c.pump();
      expect(push.calls, ['badge 3']);
    });

    test('is set again after a reconnect, even to the same count', () async {
      final (c, push) = await synced();
      c.read(inboxSyncedProvider.notifier).state = true;
      final counts = c.read(serverUnreadProvider.notifier)
        ..set('a', 0)
        ..set('b', 0);
      await c.pump();
      push.calls.clear();
      // A push set the badge to 1 meanwhile, and another device read it.
      counts.connectionChanged();
      await c.pump();
      expect(push.calls, isEmpty);
      counts
        ..set('a', 0)
        ..set('b', 0);
      await c.pump();
      expect(push.calls, ['badge 0']);
    });

    test('reading a chat takes its notifications away', () async {
      final (c, push) = await synced();
      c.read(readReportProvider.notifier)
        ..received('a', '01JA')
        ..report('a');
      await pumpEventQueue();
      expect(push.calls, ['clear a']);
    });

    test('a chat read elsewhere loses its notifications too', () async {
      final (c, push) = await synced();
      final counts = c.read(serverUnreadProvider.notifier)..set('a', 2);
      await pumpEventQueue();
      expect(push.calls, isEmpty);
      counts.set('a', 0);
      await pumpEventQueue();
      expect(push.calls, ['clear a']);
    });
  });

  test('a tapped notification opens its chat once the chat is known', () async {
    final (c, push) = await session(() async => _FakeConn());
    c.read(inboxStateProvider.notifier).setRooms([_room('a')]);
    c.listen(pushBootstrapProvider, (_, _) {});
    await pumpEventQueue();
    // The app was running, so iOS buffered the tap as well.
    push.pendingLaunch = 'b';
    push.tap!('b');
    await pumpEventQueue();
    expect(c.read(requestedRoomProvider), isNull);
    expect(push.pendingLaunch, isNull, reason: 'not replayed later');

    c.read(inboxStateProvider.notifier).setRooms([_room('a'), _room('b')]);
    await pumpEventQueue();
    expect(c.read(requestedRoomProvider), 'b');
  });
}
