import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/channel/channel_tile.dart';
import 'package:littlelove/channel/pending_channel_actions.dart';
import 'package:littlelove/conversation/conversation_page.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/inbox/active_room_provider.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/inbox/room_deletion_events.dart';
import 'package:littlelove/pairing/pairing_transport.dart';
import 'package:littlelove/push/push_registration.dart';
import 'package:littlelove/screens/inbox/home_screen.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:littlelove/wire/message.dart';

import '../../support/fake_push.dart';

/// A pairing transport whose calls never resolve — enough for the empty-state
/// (PairingScreen) to mount and show its spinner without a real socket.
class _PendingTransport implements PairingTransport {
  @override
  Future<InviteCreatedFrame> createInvite() =>
      Completer<InviteCreatedFrame>().future;
  @override
  Future<InviteConsumedFrame> consumeInvite({
    required String code,
    required Uint8List signature,
  }) => Completer<InviteConsumedFrame>().future;
}

LocalAccount _acct() => LocalAccount(
  username: 'court',
  ed25519PubBase64: 'e',
  x25519PubBase64: 'x',
  createdAt: DateTime.utc(2026, 6, 10),
);

Room _partnerRoom(String id) => Room(
  roomId: id,
  name: '',
  members: const [
    Member(username: 'court', ed25519PubBase64: 'e', x25519PubBase64: 'x'),
    Member(username: 'kaitlyn', ed25519PubBase64: 'e2', x25519PubBase64: 'x2'),
  ],
  createdAt: DateTime.utc(2026, 6, 10),
);

/// A room you're the only member of — the interim state right after creating an
/// invite, before the partner consumes it.
Room _soloRoom(String id) => Room(
  roomId: id,
  name: '',
  members: const [
    Member(username: 'court', ed25519PubBase64: 'e', x25519PubBase64: 'x'),
  ],
  createdAt: DateTime.utc(2026, 6, 10),
);

Widget _app(ProviderContainer c, LocalAccount acct) =>
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(home: HomeScreen(account: acct)),
    );

/// A session for [HomeScreen]. [synced] stands in for the router having
/// delivered the room list and loaded each room's history (most tests set
/// rooms directly, without a router).
ProviderContainer _container({bool synced = true, FakePushService? push}) {
  final c = ProviderContainer(
    overrides: [
      // The router/drain watch the live connection; keep it perpetually
      // pending so HomeScreen mounts without a real socket.
      liveConnectionProvider.overrideWith(
        (_) => Completer<LiveConnection>().future,
      ),
      accountProvider.overrideWith((_) async => _acct()),
      if (push != null) pushServiceProvider.overrideWithValue(push),
      // PairingScreen (the empty state) reads this in initState; the live
      // connection is held pending so the real provider would throw.
      pairingTransportProvider.overrideWithValue(_PendingTransport()),
    ],
  );
  addTearDown(c.dispose);
  c.read(inboxSyncedProvider.notifier).state = synced;
  return c;
}

class _RenameConn implements LiveConnection {
  final List<Object> sent = [];
  @override
  Stream<RoomServerFrame> get incoming => const Stream.empty();
  @override
  void send(Object payload) => sent.add(payload);
  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() async {}
}

void main() {
  testWidgets('empty inbox, once synced, shows the pairing affordance', (
    tester,
  ) async {
    final c = _container();
    c.read(inboxSyncedProvider.notifier).state = true;
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();
    expect(find.text('PAIR WITH YOUR PARTNER'), findsOneWidget);
    expect(find.byType(ConversationPage), findsNothing);
  });

  testWidgets('empty inbox before first sync shows no pairing flash', (
    tester,
  ) async {
    // Not synced; live connection held pending.
    final c = _container(synced: false);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();
    // Blank canvas while the room list is still in flight — no pairing screen.
    expect(find.text('PAIR WITH YOUR PARTNER'), findsNothing);
    expect(find.byType(ConversationPage), findsNothing);
  });

  testWidgets('rooms that have arrived but not yet loaded draw no rows '
      '(no half-filled list that then reorders)', (tester) async {
    final c = _container(synced: false);
    c.read(inboxStateProvider.notifier).setRooms([
      _partnerRoom('room1'),
      Room(
        roomId: 'room2',
        name: 'Travel',
        members: _partnerRoom('room2').members,
        createdAt: DateTime.utc(2026, 6, 11),
      ),
    ]);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();
    expect(find.byKey(const Key('home-room-room2')), findsNothing);
    expect(find.text('PAIR WITH YOUR PARTNER'), findsNothing);

    c.read(inboxSyncedProvider.notifier).state = true;
    await tester.pump();
    expect(find.byKey(const Key('home-room-room2')), findsOneWidget);
  });

  testWidgets('a room with an unread partner message shows an unread count', (
    tester,
  ) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([
      _partnerRoom('room1'),
      Room(
        roomId: 'room2',
        name: 'Travel',
        members: _partnerRoom('room2').members,
        createdAt: DateTime.utc(2026, 6, 11),
      ),
    ]);
    // An incoming message in room2, none in room1.
    c
        .read(messageStoreProvider('room2').notifier)
        .add(
          Msg(
            id: '1',
            from: 'kaitlyn',
            to: 'room2',
            body: 'miss you',
            ts: DateTime.utc(2026, 6, 12),
          ),
        );
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const Key('home-room-room2')),
        matching: find.byKey(const Key('unread-count')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('home-room-room1')),
        matching: find.byKey(const Key('unread-count')),
      ),
      findsNothing,
    );
  });

  testWidgets('each row previews its latest message', (tester) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([
      _partnerRoom('room1'),
      Room(
        roomId: 'room2',
        name: 'Travel',
        members: _partnerRoom('room2').members,
        createdAt: DateTime.utc(2026, 6, 11),
      ),
    ]);
    final store = c.read(messageStoreProvider('room2').notifier);
    store.add(
      Msg(
        id: '1',
        from: 'kaitlyn',
        to: 'room2',
        body: 'found a place in Alfama',
        ts: DateTime.utc(2026, 6, 12, 9),
      ),
    );
    store.add(
      Msg(
        id: '2',
        from: 'court',
        to: 'room2',
        body: 'book it',
        ts: DateTime.utc(2026, 6, 12, 10),
      ),
    );
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();

    final preview = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const Key('home-room-room2')),
        matching: find.byKey(const Key('row-preview')),
      ),
    );
    expect(preview.textSpan!.toPlainText(), 'You: book it');
    // Nothing is marked read, so her message still counts: one unread. My own
    // reply never does.
    expect(
      find.descendant(
        of: find.byKey(const Key('home-room-room2')),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('the partner chat is pinned first and channels follow by latest '
      'message, not creation date', (tester) async {
    final c = _container();
    Room channel(String id, int createdDay) => Room(
      roomId: id,
      name: id,
      members: _partnerRoom(id).members,
      createdAt: DateTime.utc(2026, 6, createdDay),
    );
    c.read(inboxStateProvider.notifier).setRooms([
      channel('older-channel', 11),
      _partnerRoom('partner'),
      channel('newer-channel', 12),
    ]);
    // The older channel has the newest message, newer than the partner chat's.
    void say(String roomId, int hour) => c
        .read(messageStoreProvider(roomId).notifier)
        .add(
          Msg(
            id: '$roomId-$hour',
            from: 'kaitlyn',
            to: roomId,
            body: 'hi',
            ts: DateTime.utc(2026, 6, 20, hour),
          ),
        );
    say('partner', 9);
    say('newer-channel', 10);
    say('older-channel', 11);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();

    double top(String roomId) =>
        tester.getTopLeft(find.byKey(Key('home-room-$roomId'))).dy;
    expect(top('partner'), lessThan(top('older-channel')));
    expect(top('older-channel'), lessThan(top('newer-channel')));
    expect(find.text('CHANNELS'), findsOneWidget);
    expect(find.text('PARTNER'), findsNothing);
  });

  testWidgets(
    'channel rows show their picture tile and the partner row stays a circle',
    (tester) async {
      final c = _container();
      c.read(inboxStateProvider.notifier).setRooms([
        _partnerRoom('partner'),
        Room(
          roomId: 'travel',
          name: 'Travel',
          members: _partnerRoom('travel').members,
          createdAt: DateTime.utc(2026, 6, 11),
        ),
      ]);
      await tester.pumpWidget(_app(c, _acct()));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const Key('home-room-travel')),
          matching: find.byType(ChannelTile),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('home-room-partner')),
          matching: find.byType(ChannelTile),
        ),
        findsNothing,
      );
    },
  );

  testWidgets('the channel list ends in a New channel row, with a hint only '
      'while there are no channels', (tester) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([_partnerRoom('partner')]);
    // A lone partner room auto-opens its chat; go back to the list.
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();
    await tester.pumpAndSettle();
    if (find.byType(ConversationPage).evaluate().isNotEmpty) {
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    expect(find.byKey(const Key('home-new-channel-row')), findsOneWidget);
    expect(find.text('A topic room just for the two of you.'), findsOneWidget);

    c.read(inboxStateProvider.notifier).setRooms([
      _partnerRoom('partner'),
      Room(
        roomId: 'travel',
        name: 'Travel',
        members: _partnerRoom('travel').members,
        createdAt: DateTime.utc(2026, 6, 11),
      ),
    ]);
    await tester.pump();
    expect(find.byKey(const Key('home-new-channel-row')), findsOneWidget);
    expect(find.text('A topic room just for the two of you.'), findsNothing);
  });

  testWidgets('my own message does not mark a room unread', (tester) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([
      _partnerRoom('room1'),
      Room(
        roomId: 'room2',
        name: 'Travel',
        members: _partnerRoom('room2').members,
        createdAt: DateTime.utc(2026, 6, 11),
      ),
    ]);
    c
        .read(messageStoreProvider('room2').notifier)
        .add(
          Msg(
            id: '1',
            from: 'court',
            to: 'room2',
            body: 'hey',
            ts: DateTime.utc(2026, 6, 12),
          ),
        );
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();
    expect(find.byKey(const Key('unread-count')), findsNothing);
  });

  group('channel deleted while open', () {
    Future<ProviderContainer> openTravel(WidgetTester tester) async {
      final c = _container();
      c.read(inboxStateProvider.notifier).setRooms([
        _partnerRoom('room1'),
        Room(
          roomId: 'room2',
          name: 'Travel',
          members: _partnerRoom('room2').members,
          createdAt: DateTime.utc(2026, 6, 11),
        ),
      ]);
      await tester.pumpWidget(_app(c, _acct()));
      await tester.pump();
      await tester.tap(find.text('Travel'));
      await tester.pumpAndSettle();
      expect(find.byType(ConversationPage), findsOneWidget);
      return c;
    }

    /// Let the pops finish (so the chat is disposed inside the test) and the
    /// toast fade in; it is then holding, still on screen. Each test pumps
    /// past the hold at the end so no timer outlives it.
    Future<void> settleToast(WidgetTester tester) => tester.pumpAndSettle();

    testWidgets('my own delete pops to the inbox and toasts Channel deleted', (
      tester,
    ) async {
      final c = await openTravel(tester);
      c
          .read(roomDeletionsProvider.notifier)
          .emit(
            const RoomDeletion(
              roomId: 'room2',
              roomName: 'Travel',
              deletedBy: 'court',
            ),
          );
      await settleToast(tester);

      expect(find.byType(ConversationPage), findsNothing);
      expect(find.text('Channel deleted'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('my partner\'s delete pops to the inbox and says who', (
      tester,
    ) async {
      final c = await openTravel(tester);
      c
          .read(roomDeletionsProvider.notifier)
          .emit(
            const RoomDeletion(
              roomId: 'room2',
              roomName: 'Travel',
              deletedBy: 'kaitlyn',
            ),
          );
      await settleToast(tester);

      expect(find.byType(ConversationPage), findsNothing);
      expect(find.text('Kaitlyn deleted Travel'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('another room\'s deletion shows nothing and stays put', (
      tester,
    ) async {
      final c = await openTravel(tester);
      c
          .read(roomDeletionsProvider.notifier)
          .emit(
            const RoomDeletion(
              roomId: 'room9',
              roomName: 'Old',
              deletedBy: 'kaitlyn',
            ),
          );
      await settleToast(tester);

      expect(find.byType(ConversationPage), findsOneWidget);
      expect(find.textContaining('deleted'), findsNothing);
    });
  });

  testWidgets(
    'two rooms: list renders, tapping a row pushes ConversationPage, back pops',
    (tester) async {
      final c = _container();
      c.read(inboxStateProvider.notifier).setRooms([
        _partnerRoom('room1'),
        Room(
          roomId: 'room2',
          name: 'Travel',
          members: _partnerRoom('room2').members,
          createdAt: DateTime.utc(2026, 6, 11),
        ),
      ]);
      await tester.pumpWidget(_app(c, _acct()));
      await tester.pump();

      // List home, no chat pushed yet (2 rooms => no auto-open).
      expect(find.byType(ConversationPage), findsNothing);
      expect(find.text('Travel'), findsOneWidget);

      await tester.tap(find.text('Travel'));
      await tester.pumpAndSettle();
      expect(find.byType(ConversationPage), findsOneWidget);

      // Back pops to the list.
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ConversationPage), findsNothing);
      expect(find.text('Travel'), findsOneWidget);
    },
  );

  testWidgets('a requested room (notification tap) pushes its conversation', (
    tester,
  ) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([
      _partnerRoom('room1'),
      Room(
        roomId: 'room2',
        name: 'Travel',
        members: _partnerRoom('room2').members,
        createdAt: DateTime.utc(2026, 6, 11),
      ),
    ]);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();
    expect(find.byType(ConversationPage), findsNothing);

    // A notification tap sets the requested-room command signal.
    c.read(requestedRoomProvider.notifier).state = 'room2';
    await tester.pumpAndSettle();
    expect(find.byType(ConversationPage), findsOneWidget);
    // The command signal is consumed, not left latched.
    expect(c.read(requestedRoomProvider), isNull);
  });

  testWidgets('a tapped notification for a chat that is not listed yet opens '
      'it as soon as it is', (tester) async {
    final push = FakePushService();
    final c = _container(push: push);
    Room channel(String id) => Room(
      roomId: id,
      name: id,
      members: _partnerRoom(id).members,
      createdAt: DateTime.utc(2026, 6, 11),
    );
    final rooms = [_partnerRoom('room1'), channel('room2')];
    c.read(inboxStateProvider.notifier).setRooms(rooms);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pumpAndSettle();

    push.tap!('room3');
    await tester.pumpAndSettle();
    expect(find.byType(ConversationPage), findsNothing);

    c.read(inboxStateProvider.notifier).setRooms([...rooms, channel('room3')]);
    await tester.pumpAndSettle();
    expect(c.read(activeRoomProvider), 'room3');
  });

  testWidgets('going back to a chat underneath makes it the open one again', (
    tester,
  ) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([
      _partnerRoom('room1'),
      Room(
        roomId: 'room2',
        name: 'Travel',
        members: _partnerRoom('room2').members,
        createdAt: DateTime.utc(2026, 6, 11),
      ),
    ]);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();
    for (final room in ['room1', 'room2']) {
      c.read(requestedRoomProvider.notifier).state = room;
      await tester.pumpAndSettle();
    }
    expect(c.read(activeRoomProvider), 'room2');

    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await tester.pumpAndSettle();
    expect(c.read(activeRoomProvider), 'room1');
  });

  testWidgets('a lone solo invite room does NOT auto-open (no dump)', (
    tester,
  ) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([_soloRoom('room1')]);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pumpAndSettle();
    // Creating an invite must not throw you into an empty conversation.
    expect(find.byType(ConversationPage), findsNothing);
  });

  testWidgets(
    'when paired, [+] opens the new-channel sheet (no invite options)',
    (tester) async {
      final c = _container();
      // Two rooms (so no auto-open), at least one a real partner room => paired.
      c.read(inboxStateProvider.notifier).setRooms([
        _partnerRoom('room1'),
        Room(
          roomId: 'room2',
          name: 'Travel',
          members: _partnerRoom('room2').members,
          createdAt: DateTime.utc(2026, 6, 11),
        ),
      ]);
      await tester.pumpWidget(_app(c, _acct()));
      await tester.pump();

      await tester.tap(find.byKey(const Key('home-new-chat')));
      await tester.pumpAndSettle();
      // The create-channel sheet, not the pairing options. (The list's own
      // "New channel" row is outside the sheet.)
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('New channel'),
        ),
        findsOneWidget,
      );
      expect(find.text('Invite them with a code'), findsNothing);
    },
  );

  testWidgets('the New channel row opens the same sheet as [+]', (
    tester,
  ) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([
      _partnerRoom('room1'),
      Room(
        roomId: 'room2',
        name: 'Travel',
        members: _partnerRoom('room2').members,
        createdAt: DateTime.utc(2026, 6, 11),
      ),
    ]);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pump();

    await tester.tap(find.byKey(const Key('home-new-channel-row')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('New channel'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('single room auto-opens into the conversation', (tester) async {
    final c = _container();
    c.read(inboxStateProvider.notifier).setRooms([_partnerRoom('room1')]);
    await tester.pumpWidget(_app(c, _acct()));
    await tester.pumpAndSettle();
    expect(find.byType(ConversationPage), findsOneWidget);

    // Back lands on Home (the list), not a dead end.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(ConversationPage), findsNothing);
  });

  test('saving an unchanged name sends no frame and no line', () {
    final pending = PendingChannelActions();
    final conn = _RenameConn();
    requestRename(
      pending: pending,
      conn: conn,
      roomId: 'r1',
      currentName: 'Trips',
      newName: 'Trips',
    );
    expect(conn.sent, isEmpty);
    // No echo is expected, so a stray RoomRenamed posts no line.
    expect(pending.takeRename('r1', 'Trips'), isFalse);
  });

  test('a changed name sends the frame and expects its echo', () {
    final pending = PendingChannelActions();
    final conn = _RenameConn();
    requestRename(
      pending: pending,
      conn: conn,
      roomId: 'r1',
      currentName: 'Trips',
      newName: 'Travel',
    );
    expect(conn.sent, hasLength(1));
    expect(pending.takeRename('r1', 'Travel'), isTrue);
  });

  test('a rename with no connection registers nothing', () {
    final pending = PendingChannelActions();
    requestRename(
      pending: pending,
      conn: null,
      roomId: 'r1',
      currentName: 'Trips',
      newName: 'Travel',
    );
    expect(pending.takeRename('r1', 'Travel'), isFalse);
  });
}
