import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/app_lock/looking.dart';
import 'package:littlelove/inbox/active_room_provider.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/read_report.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/inbox/server_unread.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/push/push_bootstrap.dart';
import 'package:littlelove/push/push_registration.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/fake_push.dart';
import '../support/test_read_state.dart';

Room _room(String id) => Room(
  roomId: id,
  name: '',
  members: const [],
  createdAt: DateTime.utc(2026),
);

void main() {
  setUpAll(sqfliteFfiInit);

  LocalAccount? account;
  setUp(
    () => account = LocalAccount(
      username: 'court',
      ed25519PubBase64: '',
      x25519PubBase64: '',
      createdAt: DateTime.utc(2026),
    ),
  );

  Future<(ProviderContainer, FakePushService)> session(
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
    final push = FakePushService();
    final c = ProviderContainer(
      overrides: [
        hermeticReadStateStore(),
        accountProvider.overrideWith((_) async => account),
        messageDbProvider.overrideWith((_) async => MessageDb.test(raw)),
        pushServiceProvider.overrideWithValue(push),
        deviceIdStoreProvider.overrideWithValue(MemoryDeviceIds()),
        liveConnectionProvider.overrideWith((_) => connect()),
      ],
    );
    addTearDown(c.dispose);
    return (c, push);
  }

  test('tokens that arrive offline are registered on connecting, and again on '
      'every new connection', () async {
    final conns = [FakePushConnection(), FakePushConnection()];
    var next = 0;
    final gate = Completer<void>();
    final (c, push) = await session(() async {
      await gate.future;
      return conns[next++];
    });
    c.listen(pushRegistrationProvider, (_, _) {});
    await c.read(accountProvider.future);
    await c.pump();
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
    final conn = FakePushConnection();
    final (c, push) = await session(() async => conn);
    await c.read(liveConnectionProvider.future);
    await c.read(pushUnregisterProvider)();
    expect(conn.kind('UnregisterPush'), hasLength(1));
    expect(push.calls, ['unregister']);
  });

  test(
    'once signing out has begun, nothing registers this phone again',
    () async {
      final conns = [FakePushConnection(), FakePushConnection()];
      var next = 0;
      final (c, push) = await session(() async => conns[next++]);
      c.listen(pushRegistrationProvider, (_, _) {});
      await pumpEventQueue();
      push.token!('ALERT', 'sandbox');
      await pumpEventQueue();

      await c.read(pushUnregisterProvider)();
      final sent = conns[0].sent.length;
      // The connection drops and comes back, and iOS hands over a token, before
      // the account is gone.
      push.token!('ALERT2', 'sandbox');
      c.invalidate(liveConnectionProvider);
      await pumpEventQueue();
      expect(conns[0].sent, hasLength(sent));
      expect(conns[0].sent.last['kind'], 'UnregisterPush');
      expect(conns[1].sent, isEmpty);
    },
  );

  test('nobody signed in: no permission asked, nothing registered', () async {
    account = null;
    final conn = FakePushConnection();
    final (c, push) = await session(() async => conn);
    c.listen(pushBootstrapProvider, (_, _) {});
    await pumpEventQueue();
    expect(push.calls, isEmpty);
    expect(conn.sent, isEmpty);
  });

  test('signing out offline still unregisters the phone', () async {
    final (c, push) = await session(() => Completer<LiveConnection>().future);
    await c.read(pushUnregisterProvider)();
    expect(push.calls, ['unregister']);
  });

  group('the badge', () {
    Future<(ProviderContainer, FakePushService)> synced() async {
      final (c, push) = await session(() async => FakePushConnection());
      await c.read(liveConnectionProvider.future);
      await c.read(accountProvider.future);
      c.read(inboxStateProvider.notifier).setRooms([_room('a'), _room('b')]);
      c.read(inboxSyncedProvider.notifier).state = true;
      c.listen(badgeSyncProvider('court'), (_, _) {});
      await c.pump();
      return (c, push);
    }

    test('is left alone until every count is in', () async {
      final (c, push) = await synced();
      final counts = c.read(serverUnreadProvider.notifier)..set('a', 2);
      await c.pump();
      expect(push.calls, isEmpty);
      counts.set('b', 0);
      await c.pump();
      // What was read on another phone leaves Notification Center too.
      expect(push.calls, ['badge 2', 'keep [a] of [a, b]']);
    });

    test('is set again once the counts are renewed, even to the same '
        'number', () async {
      final (c, push) = await synced();
      final counts = c.read(serverUnreadProvider.notifier)
        ..set('a', 0)
        ..set('b', 0);
      await c.pump();
      push.calls.clear();
      // A push set the badge to 1 meanwhile, and another phone read it.
      counts.expire();
      await c.pump();
      expect(push.calls, isEmpty);
      counts
        ..set('a', 0)
        ..set('b', 0);
      await c.pump();
      expect(push.calls, ['badge 0', 'keep [] of [a, b]']);
    });

    test('is left to the pushes while nobody is looking', () async {
      final (c, push) = await synced();
      final counts = c.read(serverUnreadProvider.notifier)
        ..set('a', 1)
        ..set('b', 0);
      await c.pump();
      push.calls.clear();
      c.read(lookingProvider.notifier).set(false);
      counts.set('a', 0);
      await c.pump();
      expect(push.calls, isEmpty);
    });

    test('old counts never overwrite it while reconnecting', () async {
      var connects = 0;
      final (c, push) = await session(
        () => connects++ == 0
            ? Future.value(FakePushConnection())
            : Completer<LiveConnection>().future,
      );
      await c.read(liveConnectionProvider.future);
      c.read(inboxStateProvider.notifier).setRooms([_room('a'), _room('b')]);
      c.read(inboxSyncedProvider.notifier).state = true;
      c.listen(badgeSyncProvider('court'), (_, _) {});
      c.read(serverUnreadProvider.notifier)
        ..set('a', 1)
        ..set('b', 0);
      await c.pump();
      push.calls.clear();

      // Four pushes for b arrive, then a is opened before the phone is back
      // online.
      c.invalidate(liveConnectionProvider);
      await c.pump();
      c.read(readReportProvider.notifier)
        ..received('a', '01JA')
        ..report('a');
      await pumpEventQueue();
      expect(push.calls, isEmpty);
    });

    test('opening a chat takes its notifications away, reactions too, and so '
        'does coming back to it', () async {
      final (c, push) = await synced();
      c.read(activeRoomProvider.notifier).state = 'a';
      await c.pump();
      expect(push.calls, ['clear a']);
      c.read(lookingProvider.notifier).set(false);
      await c.pump();
      expect(push.calls, ['clear a']);
      c.read(lookingProvider.notifier).set(true);
      await c.pump();
      expect(push.calls, ['clear a', 'clear a']);
    });

    test('a read still waiting to be confirmed never clears the '
        'notification of something newer', () async {
      final (c, push) = await synced();
      c.read(readReportProvider.notifier)
        ..received('a', '01JA')
        ..report('a');
      // The server hasn't confirmed it, and counts one that came after.
      c.read(serverUnreadProvider.notifier)
        ..set('a', 1)
        ..set('b', 0);
      await c.pump();
      expect(push.calls.last, 'keep [a] of [a, b]');
    });

    test('a deleted chat loses its notifications', () async {
      final (c, push) = await synced();
      c.read(serverUnreadProvider.notifier)
        ..set('a', 1)
        ..set('b', 1);
      await c.pump();
      push.calls.clear();
      c.read(inboxStateProvider.notifier).removeRoom('b');
      await c.pump();
      expect(push.calls, ['badge 1', 'keep [a] of [a]']);
    });

    test('stays clear once signing out has begun', () async {
      final (c, push) = await synced();
      final counts = c.read(serverUnreadProvider.notifier)
        ..set('a', 0)
        ..set('b', 0);
      await c.pump();
      await c.read(pushUnregisterProvider)();
      await c.pump();
      push.calls.clear();
      counts.set('a', 1);
      await c.pump();
      expect(push.calls, isEmpty);
    });
  });

  test('a tapped notification opens its chat once the chat is known', () async {
    final (c, push) = await session(() async => FakePushConnection());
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
