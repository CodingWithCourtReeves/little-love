import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/channel/channel_picture.dart';
import 'package:littlelove/channel/channel_update_sender.dart';
import 'package:littlelove/channel/pending_channel_actions.dart';
import 'package:littlelove/conversation/incoming_banner_provider.dart';
import 'package:littlelove/app_lock/looking.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/conversation/message_content.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/reply_ref.dart';
import 'package:littlelove/conversation/presence_state.dart';
import 'package:littlelove/conversation/room_hydration_state.dart';
import 'package:littlelove/conversation/room_message_router.dart';
import 'package:littlelove/conversation/typing_state.dart';
import 'package:littlelove/audio/message_feedback.dart';
import 'package:littlelove/crypto/ecdh.dart';
import 'package:littlelove/conversation/room_key_cache.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/current_identity.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/identity/keypair.dart';
import 'package:littlelove/inbox/active_room_provider.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/read_report.dart';
import 'package:littlelove/inbox/read_state_provider.dart';
import 'package:littlelove/inbox/server_unread.dart';
import 'package:littlelove/inbox/read_state_store.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/inbox/room_deletion_events.dart';
import 'package:littlelove/outbox/outbox_store.dart';
import 'package:littlelove/profile/profile_envelope.dart';
import 'package:littlelove/profile/profile_service.dart';
import 'package:littlelove/profile/profile_store.dart';
import 'package:littlelove/pairing/encryption.dart';
import 'package:littlelove/push/push_registration.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:littlelove/wire/message.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../outbox/memory_outbox_store.dart';

class _FakeConn implements LiveConnection {
  final _ctl = StreamController<RoomServerFrame>.broadcast();
  final List<Object> sent = [];

  @override
  Stream<RoomServerFrame> get incoming => _ctl.stream;
  @override
  void send(Object payload) => sent.add(payload);
  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() async => _ctl.close();

  void emit(RoomServerFrame f) => _ctl.add(f);
}

/// An outbox whose first [remove] waits for [release]: holds a self-copy's
/// apply partway through, after its first await.
class _GatedOutboxStore extends MemoryOutboxStore {
  final _gate = Completer<void>();
  bool held = false;

  void release() => _gate.complete();

  @override
  Future<bool> remove(String clientMsgId) async {
    held = true;
    await _gate.future;
    return super.remove(clientMsgId);
  }
}

/// A message DB whose first [deletedForMeIds] waits for [release]: holds a
/// hydrate partway through, after its history has loaded.
class _GatedMessageDb extends SqliteMessageDb {
  _GatedMessageDb(super.db);
  final _gate = Completer<void>();
  bool held = false;

  void release() => _gate.complete();

  @override
  Future<Set<String>> deletedForMeIds() async {
    if (!held) {
      held = true;
      await _gate.future;
    }
    return super.deletedForMeIds();
  }
}

/// Records calls instead of touching the native sound channel / haptics.
class _RecordingFeedback extends MessageFeedback {
  int sentCount = 0;
  int receivedCount = 0;
  int loveTapCount = 0;
  int reactionCount = 0;
  @override
  void sent() => sentCount++;
  @override
  void received({bool loveTap = false}) {
    receivedCount++;
    if (loveTap) loveTapCount++;
  }

  @override
  void reactionReceived() => reactionCount++;
}

Future<MessageDb> _ffiMessageDb() async => MessageDb.test(await _ffiDb());

Future<Database> _ffiDb() async {
  final db = await databaseFactory.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: MessageDb.schemaVersion,
      onCreate: MessageDb.onCreate,
      onUpgrade: MessageDb.onUpgrade,
    ),
  );
  addTearDown(db.close);
  return db;
}

Future<ProviderContainer> _container({
  required LiveConnection conn,
  required DerivedIdentity me,
  OutboxStore? outbox,
  MessageDb? messageDb,
  List<Override> overrides = const [],
}) async {
  // The router write-through path resolves the message DB on every ingest, so
  // every test needs an in-memory one to avoid hitting the keychain/filesystem.
  final db = messageDb ?? await _ffiMessageDb();
  final container = ProviderContainer(
    overrides: [
      liveConnectionProvider.overrideWith((_) async => conn),
      currentIdentityProvider.overrideWith((_) async => me),
      messageDbProvider.overrideWith((_) async => db),
      if (outbox != null) outboxStoreProvider.overrideWith((_) async => outbox),
      ...overrides,
    ],
  );
  addTearDown(() async {
    // Or the router may still be writing when the db is closed after this. A
    // test that leaves a message held on purpose gives up waiting.
    if (container.exists(roomMessageRouterProvider)) {
      await pumpEventQueue();
      await container
          .read(roomMessageRouterProvider)
          .idle()
          .timeout(const Duration(seconds: 2), onTimeout: () {});
    }
    container.dispose();
  });
  await container.read(liveConnectionProvider.future);
  await container.read(currentIdentityProvider.future);
  await container.read(messageDbProvider.future);
  if (outbox != null) await container.read(outboxStoreProvider.future);
  return container;
}

Member _member(String username, DerivedIdentity id) => Member(
  username: username,
  ed25519PubBase64: base64.encode(id.ed25519PublicKey),
  x25519PubBase64: base64.encode(id.x25519PublicKey),
);

/// Polls until [ready] is true, yielding to the event loop between checks.
///
/// Replaces fixed `Future.delayed` guesses: a frame kicks off async DB-backed
/// work (subscribe hydration, persistence), and a fixed delay that loses the
/// race lets the test body return so teardown closes the in-memory DB while
/// that work is still in flight — surfacing as a flaky `database_closed`. By
/// gating on the observable end-state instead, the awaited work is guaranteed
/// to have completed before we assert and before teardown tears the DB down.
Future<void> pumpUntil(
  bool Function() ready, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final sw = Stopwatch()..start();
  while (!ready()) {
    if (sw.elapsed > timeout) {
      throw StateError('pumpUntil: condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

/// The room ids the fake connection has been asked to `Subscribe` to.
List<Object?> _sentOfKind(_FakeConn conn, String kind) => conn.sent
    .whereType<Map<String, Object?>>()
    .where((m) => m['kind'] == kind)
    .toList();

Future<void> outboxDrained(OutboxStore outbox) async {
  for (var i = 0; i < 2000; i++) {
    if ((await outbox.pending()).isEmpty) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  throw StateError('outbox not drained');
}

/// The router writes the local projection after the store: wait until [id] is
/// saved there.
Future<void> dbSettledAt(MessageDb db, String roomId, String id) async {
  for (var i = 0; i < 2000; i++) {
    final saved = await db.messagesFor(roomId);
    if (saved.any((m) => m.id == id)) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  throw StateError('db never reached $id');
}

/// A real db whose [highWaterMark] waits on [gate], to hold `_subscribe` on its
/// last await before it sends.
class _GatedHighWaterMarkDb extends SqliteMessageDb {
  _GatedHighWaterMarkDb(super.db);

  final entered = Completer<void>();
  final gate = Completer<void>();

  @override
  Future<String?> highWaterMark(String roomId) async {
    if (!entered.isCompleted) entered.complete();
    await gate.future;
    return super.highWaterMark(roomId);
  }
}

/// A real db whose [markRead] always fails.
class _FailingMarkReadDb extends SqliteMessageDb {
  _FailingMarkReadDb(super.db);

  int attempts = 0;

  @override
  Future<void> markRead(List<String> ids) async {
    attempts++;
    throw StateError('markRead failed');
  }
}

/// A real db whose [upsert] waits on [gate], to hold a message that is about to
/// be saved.
class _GatedUpsertDb extends SqliteMessageDb {
  _GatedUpsertDb(super.db);

  final entered = Completer<void>();
  final gate = Completer<void>();

  @override
  Future<void> upsert(Msg msg, {required String roomId}) async {
    if (!entered.isCompleted) entered.complete();
    await gate.future;
    return super.upsert(msg, roomId: roomId);
  }
}

/// Hands out room keys only once [_ready], to hold a message before its decrypt.
class _GatedKeys extends RoomKeyCache {
  _GatedKeys(this._ready);
  final Future<DerivedIdentity> _ready;

  @override
  Future<Uint8List> getOrDeriveFor({
    required String roomId,
    required String peerX25519PubBase64,
    required DerivedIdentity me,
  }) async => super.getOrDeriveFor(
    roomId: roomId,
    peerX25519PubBase64: peerX25519PubBase64,
    me: await _ready,
  );
}

/// Records what the router asks the channel sender to send.
class _RecordingSender extends ChannelUpdateSender {
  _RecordingSender(super.ref);
  final List<String> renames = [];
  final List<ChannelPictureChoice> choices = [];
  final List<String> selfNames = [];
  final List<String> roomIds = [];

  @override
  Future<bool> sendRenameLine({
    required Room room,
    required String selfUsername,
    required String name,
  }) async {
    renames.add(name);
    selfNames.add(selfUsername);
    roomIds.add(room.roomId);
    return true;
  }

  @override
  Future<ChannelUpdateResult> applyChoice({
    required Room room,
    required String selfUsername,
    required ChannelPictureChoice choice,
  }) async {
    choices.add(choice);
    selfNames.add(selfUsername);
    roomIds.add(room.roomId);
    return ChannelUpdateResult.sent;
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final seedA = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
  final seedB = Uint8List.fromList(List<int>.generate(16, (i) => i + 101));

  test('Rooms frame populates inbox + subscribes', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(roomMessageRouterProvider);

    conn.emit(
      RoomsFrame(
        rooms: [
          RoomDetail(
            roomId: 'room1',
            name: '',
            members: [_member('court', me), _member('kaitlyn', peer)],
            createdAt: DateTime.utc(2026, 6, 10),
          ),
        ],
      ),
    );
    // The Subscribe is the last step of the awaited subscribe path (after the
    // in-memory-DB hydration reads), so once it lands all DB work for this
    // frame has completed — no fixed-delay guess, no teardown race.
    await pumpUntil(() => _sentOfKind(conn, 'Subscribe').isNotEmpty);

    final inbox = container.read(inboxStateProvider);
    expect(inbox.rooms, hasLength(1));
    expect(inbox.rooms.single.roomId, 'room1');

    final subs = _sentOfKind(conn, 'Subscribe');
    expect(subs, hasLength(1));
    expect((subs.single as Map<String, Object?>)['room_id'], 'room1');
  });

  test(
    'Message decrypts using sender pubkey and lands in messageStore',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final container = await _container(conn: conn, me: me);

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      container.read(roomMessageRouterProvider);

      // Encrypt as the peer would (their priv + my pub → same shared secret).
      final key = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      final body = await encryptOutgoing(key, 'hi love');

      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: body,
          replayed: false,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final msgs = container.read(messageStoreProvider('room1'));
      expect(msgs, hasLength(1));
      expect(msgs.single.body, 'hi love');
    },
  );

  test('tampered Message lands with body == cannotDecryptSentinel', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: 'not-a-valid-ciphertext',
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final msgs = container.read(messageStoreProvider('room1'));
    expect(msgs, hasLength(1));
    expect(msgs.single.body, cannotDecryptSentinel);
  });

  test('RoomCreated appends and subscribes', () async {
    final me = await deriveIdentity(seedA);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);
    container.read(roomMessageRouterProvider);

    conn.emit(
      RoomCreatedFrame(
        roomId: 'room2',
        name: 'Travel',
        members: [_member('court', me)],
        pendingInvite: null,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(container.read(inboxStateProvider).rooms, hasLength(1));
    final subs = conn.sent
        .cast<Map<String, Object?>>()
        .where((m) => m['kind'] == 'Subscribe')
        .toList();
    expect(subs.single['room_id'], 'room2');
  });

  group('channel updates after the server confirms', () {
    Future<(ProviderContainer, _FakeConn, _RecordingSender, DerivedIdentity)>
    setup() async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      late _RecordingSender sender;
      final container = await _container(
        conn: conn,
        me: me,
        overrides: [
          accountProvider.overrideWith(
            (_) async => LocalAccount(
              username: 'court',
              ed25519PubBase64: base64.encode(me.ed25519PublicKey),
              x25519PubBase64: base64.encode(me.x25519PublicKey),
              createdAt: DateTime.utc(2026, 6, 10),
            ),
          ),
          channelUpdateSenderProvider.overrideWith(
            (ref) => sender = _RecordingSender(ref),
          ),
        ],
      );
      await container.read(accountProvider.future);
      container.read(channelUpdateSenderProvider);
      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: 'old',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      container.read(roomMessageRouterProvider);
      return (container, conn, sender, me);
    }

    test('a confirmed rename I asked for sends one rename line', () async {
      final (c, conn, sender, _) = await setup();
      c.read(pendingChannelActionsProvider).expectRename('room1', 'New');

      conn.emit(const RoomRenamedFrame(roomId: 'room1', name: 'New'));
      await pumpUntil(() => sender.renames.isNotEmpty);
      // A repeat of the same frame is not mine to announce again.
      conn.emit(const RoomRenamedFrame(roomId: 'room1', name: 'New'));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(sender.renames, ['New']);
      expect(sender.selfNames, ['court']);
      expect(sender.roomIds, ['room1']);
      expect(c.read(inboxStateProvider).rooms.single.name, 'New');
    });

    test('a rename from the partner sends no line from me', () async {
      final (c, conn, sender, _) = await setup();

      conn.emit(const RoomRenamedFrame(roomId: 'room1', name: 'Theirs'));
      await pumpUntil(
        () => c.read(inboxStateProvider).rooms.single.name == 'Theirs',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(sender.renames, isEmpty);
    });

    test('a created room with a pending picture sends it once', () async {
      final (c, conn, sender, me) = await setup();
      const choice = ChooseSymbol(ChannelSymbol.moon, ChannelColor.sky);
      c.read(pendingChannelActionsProvider).expectCreated('trips', choice);

      final frame = RoomCreatedFrame(
        roomId: 'room2',
        name: 'trips',
        members: [_member('court', me)],
        pendingInvite: null,
      );
      conn.emit(frame);
      await pumpUntil(() => sender.choices.isNotEmpty);
      conn.emit(frame);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(sender.choices, [choice]);
      expect(sender.roomIds, ['room2']);
    });
  });

  test('RoomRenamed updates the inbox name', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    conn.emit(const RoomRenamedFrame(roomId: 'room1', name: 'Daily life'));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(container.read(inboxStateProvider).rooms.single.name, 'Daily life');
  });

  test(
    'MemberLeft drops the member; room cascades when last member leaves',
    () async {
      final me = await deriveIdentity(seedA);
      final conn = _FakeConn();
      final container = await _container(conn: conn, me: me);

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'solo',
          name: '',
          members: [_member('court', me)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      container.read(roomMessageRouterProvider);

      conn.emit(const MemberLeftFrame(roomId: 'solo', username: 'court'));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Court was the only member → room cascades.
      expect(container.read(inboxStateProvider).rooms, isEmpty);
    },
  );

  test('ReadFrame flips matching messages in the store to read', () async {
    final me = await deriveIdentity(seedA);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);
    container.read(roomMessageRouterProvider);

    final store = container.read(messageStoreProvider('room1').notifier);
    for (final id in ['a', 'b']) {
      store.add(
        Msg(
          id: id,
          from: 'court',
          to: 'room1',
          body: 'x',
          ts: DateTime.utc(2026, 6, 10, 12),
        ),
      );
    }

    conn.emit(
      const ReadFrame(roomId: 'room1', messageIds: ['a'], reader: 'kaitlyn'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final msgs = container.read(messageStoreProvider('room1'));
    expect(msgs.firstWhere((m) => m.id == 'a').sendStatus, SendStatus.read);
    expect(msgs.firstWhere((m) => m.id == 'b').sendStatus, SendStatus.sent);
  });

  test(
    'live partner message into the selected room sends a MarkRead',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final container = await _container(conn: conn, me: me);

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      container.read(activeRoomProvider.notifier).state = 'room1';
      container.read(roomMessageRouterProvider);

      final key = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      final body = await encryptOutgoing(key, 'hi love');

      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: body,
          replayed: false,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final marks = conn.sent
          .cast<Map<String, Object?>>()
          .where((m) => m['kind'] == 'MarkRead')
          .toList();
      expect(marks, hasLength(1));
      expect(marks.single['room_id'], 'room1');
      expect(marks.single['up_to_message_id'], 'm1');
    },
  );

  test(
    'live partner message into a non-selected room sends no MarkRead',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final container = await _container(conn: conn, me: me);

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      // No room selected.
      container.read(roomMessageRouterProvider);

      final key = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      final body = await encryptOutgoing(key, 'hi love');

      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: body,
          replayed: false,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final marks = conn.sent
          .cast<Map<String, Object?>>()
          .where((m) => m['kind'] == 'MarkRead')
          .toList();
      expect(marks, isEmpty);
    },
  );

  test('a replayed partner message into the selected room sends a debounced '
      'MarkRead', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(activeRoomProvider.notifier).state = 'room1';
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(key, 'hi love');

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: true,
      ),
    );
    // Nothing fires synchronously — it's debounced.
    expect(
      conn.sent.cast<Map<String, Object?>>().where(
        (m) => m['kind'] == 'MarkRead',
      ),
      isEmpty,
    );
    // After the debounce window, exactly one MarkRead lands. This is what
    // keeps the server's unread_count (and thus the app-icon badge) from
    // sticking on messages the user has actually seen via replay.
    await Future<void>.delayed(const Duration(milliseconds: 500));

    final marks = conn.sent
        .cast<Map<String, Object?>>()
        .where((m) => m['kind'] == 'MarkRead')
        .toList();
    expect(marks, hasLength(1));
    expect(marks.single['up_to_message_id'], 'm1');
  });

  test(
    'a replayed partner message into a non-selected room sends no MarkRead',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final container = await _container(conn: conn, me: me);

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      // No room selected — the debounce rechecks selection when it fires.
      container.read(roomMessageRouterProvider);

      final key = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      final body = await encryptOutgoing(key, 'hi love');

      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: body,
          replayed: true,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));

      final marks = conn.sent
          .cast<Map<String, Object?>>()
          .where((m) => m['kind'] == 'MarkRead')
          .toList();
      expect(marks, isEmpty);
    },
  );

  test('a live partner message into a non-active room pops a banner', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: 'Date ideas',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    // Not viewing room1 (you're elsewhere / on the list).
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(key, 'hi love');

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final banner = container.read(incomingBannerProvider);
    expect(banner, isNotNull);
    expect(banner!.roomId, 'room1');
    expect(banner.roomName, 'Date ideas');
    expect(banner.preview, 'hi love');
    expect(banner.msgId, 'm1');
  });

  test('no banner for a live message into the active room', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: 'Date ideas',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(activeRoomProvider.notifier).state = 'room1';
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(key, 'hi love');

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(container.read(incomingBannerProvider), isNull);
  });

  test(
    'a live partner message in the active room plays the received cue',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final feedback = _RecordingFeedback();
      final container = await _container(
        conn: conn,
        me: me,
        overrides: [messageFeedbackProvider.overrideWithValue(feedback)],
      );

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: 'Date ideas',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      container.read(activeRoomProvider.notifier).state = 'room1';
      container.read(roomMessageRouterProvider);

      final key = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      final body = await encryptOutgoing(key, 'hi love');

      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: body,
          replayed: false,
        ),
      );
      await pumpUntil(() => feedback.receivedCount > 0);

      expect(feedback.receivedCount, 1);
      expect(feedback.sentCount, 0);
    },
  );

  test('no received cue for a partner message in a non-active room', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final feedback = _RecordingFeedback();
    final container = await _container(
      conn: conn,
      me: me,
      overrides: [messageFeedbackProvider.overrideWithValue(feedback)],
    );

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: 'Date ideas',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    // No active room: you're on the list / elsewhere.
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(key, 'hi love');

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: false,
      ),
    );
    // The non-active path pops a banner *after* the awaited DB write, so wait
    // on the banner (not the store, which fills before that write) — otherwise
    // teardown closes the in-memory DB mid-upsert. Once it's set, the
    // received() decision has been made and skipped.
    await pumpUntil(() => container.read(incomingBannerProvider) != null);

    expect(feedback.receivedCount, 0);
  });

  test('no banner for a call-log entry in a non-active room', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: 'Date ideas',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    // A call ends → a CallContent log is emitted as a normal message. It must
    // not pop a "new message" banner in a room you're not viewing.
    final body = await encryptOutgoing(
      key,
      CallContent(
        callId: 'call-1',
        outcome: 'completed',
        durationS: 154,
        startedAt: DateTime.utc(2026, 6, 10, 12),
      ).encode(),
    );

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(container.read(incomingBannerProvider), isNull);
    // The call row itself still lands in the timeline.
    expect(container.read(messageStoreProvider('room1')), hasLength(1));
  });

  test('no received cue for a call-log entry in the active room', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final feedback = _RecordingFeedback();
    final container = await _container(
      conn: conn,
      me: me,
      overrides: [messageFeedbackProvider.overrideWithValue(feedback)],
    );

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: 'Date ideas',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(activeRoomProvider.notifier).state = 'room1';
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    // A call ends → a CallContent log lands while the room is open. It must not
    // chime/haptic like a real message (matches the banner exclusion).
    final body = await encryptOutgoing(
      key,
      CallContent(
        callId: 'call-1',
        outcome: 'completed',
        durationS: 154,
        startedAt: DateTime.utc(2026, 6, 10, 12),
      ).encode(),
    );

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: false,
      ),
    );
    // markRoomRead runs in the same active-room branch, right after the chime
    // check, and sends a MarkRead — so once it lands the chime decision has
    // been made (and skipped). Gating on it avoids asserting too early.
    await pumpUntil(() => _sentOfKind(conn, 'MarkRead').isNotEmpty);

    expect(feedback.receivedCount, 0);
  });

  test('no banner for a replayed message', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: 'Date ideas',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(key, 'hi love');

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(container.read(incomingBannerProvider), isNull);
  });

  test('no banner for my own self-copy', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final outbox = MemoryOutboxStore();
    final container = await _container(conn: conn, me: me, outbox: outbox);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: 'Date ideas',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    // My own self-copy: encrypted to my own key, tagged with a clientMsgId.
    final key = await deriveRoomKey(
      me: me,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(key, 'miss you');

    conn.emit(
      MessageFrame(
        id: 'srv-1',
        roomId: 'room1',
        from: 'court',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: false,
        clientMsgId: 'cli-1',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(container.read(incomingBannerProvider), isNull);
  });

  test('replayed self-copy with read:true lands as SendStatus.read', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    // My own self-copy: encrypted to my own key.
    final key = await deriveRoomKey(
      me: me,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(key, 'miss you');

    conn.emit(
      MessageFrame(
        id: 'srv-1',
        roomId: 'room1',
        from: 'court',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: true,
        read: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final msgs = container.read(messageStoreProvider('room1'));
    expect(msgs, hasLength(1));
    expect(msgs.single.sendStatus, SendStatus.read);
  });

  test('an inbound Typing frame flips the room typing flag', () async {
    final me = await deriveIdentity(seedA);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);
    container.read(roomMessageRouterProvider);

    expect(container.read(typingProvider('room1')), isFalse);

    conn.emit(
      const TypingFrame(roomId: 'room1', from: 'kaitlyn', typing: true),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(container.read(typingProvider('room1')), isTrue);

    conn.emit(
      const TypingFrame(roomId: 'room1', from: 'kaitlyn', typing: false),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(container.read(typingProvider('room1')), isFalse);
  });

  test('an inbound Presence frame flips the partner online flag', () async {
    final me = await deriveIdentity(seedA);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);
    container.read(roomMessageRouterProvider);

    expect(container.read(presenceProvider('kaitlyn')).online, isFalse);

    conn.emit(const PresenceFrame(user: 'kaitlyn', online: true));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(container.read(presenceProvider('kaitlyn')).online, isTrue);
    expect(container.read(presenceProvider('kaitlyn')).lastSeen, isNull);

    final seen = DateTime.utc(2026, 6, 24, 17);
    conn.emit(PresenceFrame(user: 'kaitlyn', online: false, lastSeen: seen));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(container.read(presenceProvider('kaitlyn')).online, isFalse);
    expect(container.read(presenceProvider('kaitlyn')).lastSeen, seen);
  });

  test('a live partner message clears the typing flag atomically', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    // Partner is typing.
    conn.emit(
      const TypingFrame(roomId: 'room1', from: 'kaitlyn', typing: true),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(container.read(typingProvider('room1')), isTrue);

    // Their message lands: typing must clear in the same pass, without waiting
    // on a separate Typing:false frame (which is what caused a double layout
    // change / flash).
    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    conn.emit(
      MessageFrame(
        id: 'm-1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: await encryptOutgoing(key, const TextContent('hi').encode()),
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(container.read(typingProvider('room1')), isFalse);
    expect(container.read(messageStoreProvider('room1')).single.body, 'hi');
  });

  test(
    'an inbound reaction applies onto its target, not as a bubble',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final container = await _container(conn: conn, me: me);

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      // A target message already in the timeline.
      container
          .read(messageStoreProvider('room1').notifier)
          .add(
            Msg(
              id: 'target-1',
              from: 'court',
              to: 'room1',
              body: 'hi love',
              ts: DateTime.utc(2026, 6, 10, 12),
            ),
          );
      container.read(roomMessageRouterProvider);

      final key = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      final body = await encryptOutgoing(
        key,
        const ReactionContent(targetId: 'target-1', emoji: '❤️').encode(),
      );

      conn.emit(
        MessageFrame(
          id: 'reaction-1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12, 1),
          body: body,
          replayed: false,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final msgs = container.read(messageStoreProvider('room1'));
      // No new bubble — still just the target, now carrying the reaction.
      expect(msgs, hasLength(1));
      expect(msgs.single.id, 'target-1');
      expect(msgs.single.reactions, {'kaitlyn': '❤️'});
    },
  );

  test('an inbound delete removes its target from the timeline', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(conn: conn, me: me);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container
        .read(messageStoreProvider('room1').notifier)
        .add(
          Msg(
            id: 'target-1',
            from: 'kaitlyn',
            to: 'room1',
            body: 'oops',
            ts: DateTime.utc(2026, 6, 10, 12),
          ),
        );
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(
      key,
      const DeleteContent(targetId: 'target-1').encode(),
    );

    conn.emit(
      MessageFrame(
        id: 'delete-1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12, 1),
        body: body,
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Target gone, and the delete itself produced no bubble.
    expect(container.read(messageStoreProvider('room1')), isEmpty);
  });

  test('an inbound edit rewrites its target, not as a bubble', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final messageDb = await _ffiMessageDb();
    final container = await _container(
      conn: conn,
      me: me,
      messageDb: messageDb,
    );

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    // The original message lands first (persisted to store + DB)...
    conn.emit(
      MessageFrame(
        id: 'target-1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: await encryptOutgoing(
          key,
          const TextContent('helo love').encode(),
        ),
        replayed: false,
      ),
    );
    // ...then the author's edit of it.
    conn.emit(
      MessageFrame(
        id: 'edit-1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12, 1),
        body: await encryptOutgoing(
          key,
          const EditContent(targetId: 'target-1', text: 'hello love').encode(),
        ),
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));

    // No new bubble — still just the target, now carrying the edited text.
    final msgs = container.read(messageStoreProvider('room1'));
    expect(msgs, hasLength(1));
    expect(msgs.single.id, 'target-1');
    expect(msgs.single.body, 'hello love');
    expect(msgs.single.edited, isTrue);

    // And the edit is persisted to the local projection.
    final persisted = (await messageDb.messagesFor('room1')).single;
    expect(persisted.body, 'hello love');
    expect(persisted.edited, isTrue);
  });

  test('an edit self-copy echo applies and drops its outbox row', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final outbox = MemoryOutboxStore();
    final selfPub = base64.encode(me.x25519PublicKey);
    await outbox.enqueue(
      clientMsgId: 'cli-edit',
      roomId: 'room1',
      bodies: {selfPub: 'ignored-ciphertext'},
    );
    final container = await _container(conn: conn, me: me, outbox: outbox);

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    // A target I authored, already in the timeline.
    container
        .read(messageStoreProvider('room1').notifier)
        .add(
          Msg(
            id: 'target-1',
            from: 'court',
            to: 'room1',
            body: 'helo',
            ts: DateTime.utc(2026, 6, 10, 12),
          ),
        );
    container.read(roomMessageRouterProvider);

    // My own edit self-copy: encrypted to my own key, tagged with clientMsgId.
    final key = await deriveRoomKey(
      me: me,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(
      key,
      const EditContent(targetId: 'target-1', text: 'hello').encode(),
    );
    conn.emit(
      MessageFrame(
        id: 'srv-edit',
        roomId: 'room1',
        from: 'court',
        ts: DateTime.utc(2026, 6, 10, 12, 1),
        body: body,
        replayed: false,
        clientMsgId: 'cli-edit',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Edit applied onto the target (no new bubble), and the outbox row is gone
    // so the drain won't resend it.
    final msgs = container.read(messageStoreProvider('room1'));
    expect(msgs, hasLength(1));
    expect(msgs.single.id, 'target-1');
    expect(msgs.single.body, 'hello');
    expect(await outbox.lookup('cli-edit'), isNull);
  });

  test(
    'a delete that replays before its target keeps the target hidden',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final container = await _container(conn: conn, me: me);

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      container.read(roomMessageRouterProvider);

      final peerKey = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      // Delete arrives first (target not yet in the buffer).
      conn.emit(
        MessageFrame(
          id: 'delete-1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12, 1),
          body: await encryptOutgoing(
            peerKey,
            const DeleteContent(targetId: 'target-1').encode(),
          ),
          replayed: false,
        ),
      );
      // Then the target itself lands — it must stay hidden.
      conn.emit(
        MessageFrame(
          id: 'target-1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await encryptOutgoing(
            peerKey,
            const TextContent('oops').encode(),
          ),
          replayed: false,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(container.read(messageStoreProvider('room1')), isEmpty);
    },
  );

  test(
    'self-copy with clientMsgId reconciles the echo and drops the outbox row',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final outbox = MemoryOutboxStore();
      final selfPub = base64.encode(me.x25519PublicKey);
      await outbox.enqueue(
        clientMsgId: 'cli-1',
        roomId: 'room1',
        bodies: {selfPub: 'ignored-ciphertext'},
      );
      final container = await _container(conn: conn, me: me, outbox: outbox);

      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      // Optimistic echo already on screen, keyed by the clientMsgId.
      container
          .read(messageStoreProvider('room1').notifier)
          .add(
            Msg(
              id: 'cli-1',
              from: 'court',
              to: 'room1',
              body: 'hi love',
              ts: DateTime.utc(2026, 6, 10, 12),
              clientMsgId: 'cli-1',
              sendStatus: SendStatus.sending,
            ),
          );
      container.read(roomMessageRouterProvider);

      // The server echoes our own self-copy: encrypted to our own pubkey
      // (ECDH of our key with itself), tagged with the originating clientMsgId.
      final key = await deriveRoomKey(
        me: me,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      final body = await encryptOutgoing(key, 'hi love');

      conn.emit(
        MessageFrame(
          id: 'srv-1',
          roomId: 'room1',
          from: 'court',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: body,
          replayed: false,
          clientMsgId: 'cli-1',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Echo reconciled in place: id swapped to the authoritative server id.
      final msgs = container.read(messageStoreProvider('room1'));
      expect(msgs, hasLength(1));
      expect(msgs.single.id, 'srv-1');
      expect(msgs.single.body, 'hi love');

      // Outbox row dropped so the drain won't resend it.
      expect(await outbox.lookup('cli-1'), isNull);
    },
  );

  test('an ingested partner message is persisted to MessageDb', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final messageDb = await _ffiMessageDb();
    final container = await _container(
      conn: conn,
      me: me,
      messageDb: messageDb,
    );

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(key, 'hello from partner');

    conn.emit(
      MessageFrame(
        id: 'm1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final persisted = await messageDb.messagesFor('room1');
    expect(persisted.map((m) => m.body), contains('hello from partner'));
  });

  test('an inbound reply lands with its replyTo set', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final messageDb = await _ffiMessageDb();
    final container = await _container(
      conn: conn,
      me: me,
      messageDb: messageDb,
    );

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    final body = await encryptOutgoing(
      key,
      const TextContent(
        'replying',
        replyTo: ReplyRef(id: 'orig', author: 'court', kind: 'text', text: 'q'),
      ).encode(),
    );

    conn.emit(
      MessageFrame(
        id: 'm-reply',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: body,
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final live = container.read(messageStoreProvider('room1'));
    expect(live.single.replyTo!.id, 'orig');
    final persisted = await messageDb.messagesFor('room1');
    expect(persisted.single.replyTo!.id, 'orig');
  });

  test('an inbound delete soft-deletes in MessageDb', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final messageDb = await _ffiMessageDb();
    final container = await _container(
      conn: conn,
      me: me,
      messageDb: messageDb,
    );

    container.read(inboxStateProvider.notifier).setRooms([
      Room(
        roomId: 'room1',
        name: '',
        members: [_member('court', me), _member('kaitlyn', peer)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ]);
    container.read(roomMessageRouterProvider);

    final key = await deriveRoomKey(
      me: peer,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    // Ingest a message, then a delete naming it.
    conn.emit(
      MessageFrame(
        id: 'target-1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12),
        body: await encryptOutgoing(key, const TextContent('oops').encode()),
        replayed: false,
      ),
    );
    conn.emit(
      MessageFrame(
        id: 'delete-1',
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10, 12, 1),
        body: await encryptOutgoing(
          key,
          const DeleteContent(targetId: 'target-1').encode(),
        ),
        replayed: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(await messageDb.messagesFor('room1'), isEmpty);
  });

  test('subscribe hydrates the store from MessageDb and sends HWM as '
      'sinceMessageId', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final messageDb = await _ffiMessageDb();
    // Pre-seed two persisted rows for room1 (cold-launch local history).
    for (final id in ['01A', '01B']) {
      await messageDb.upsert(
        Msg(
          id: id,
          from: 'kaitlyn',
          to: 'room1',
          body: 'cached $id',
          ts: DateTime.utc(2026, 6, 10, 12),
        ),
        roomId: 'room1',
      );
    }
    await messageDb.advanceHighWaterMark('room1', '01B');
    final container = await _container(
      conn: conn,
      me: me,
      messageDb: messageDb,
    );
    container.read(roomMessageRouterProvider);

    conn.emit(
      RoomsFrame(
        rooms: [
          RoomDetail(
            roomId: 'room1',
            name: '',
            members: [_member('court', me), _member('kaitlyn', peer)],
            createdAt: DateTime.utc(2026, 6, 10),
          ),
        ],
      ),
    );
    // Subscribe is sent after the store is hydrated and the high-water-mark is
    // read, so gating on it guarantees both DB reads finished before we assert
    // (and before teardown closes the DB) — same race as the rooms test above.
    await pumpUntil(() => _sentOfKind(conn, 'Subscribe').isNotEmpty);

    // Store hydrated from the DB.
    expect(container.read(messageStoreProvider('room1')).map((m) => m.id), [
      '01A',
      '01B',
    ]);
    // Subscribe carried the high-water-mark as the delta anchor.
    final subs = _sentOfKind(conn, 'Subscribe');
    expect((subs.single as Map<String, Object?>)['since_message_id'], '01B');
  });

  test('hydrate leaves out a message deleted for me and keeps it out when it '
      'replays', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final messageDb = await _ffiMessageDb();
    Msg row(String id) => Msg(
      id: id,
      from: 'kaitlyn',
      to: 'room1',
      body: 'cached $id',
      ts: DateTime.utc(2026, 6, 10, 12),
    );
    for (final id in ['01A', '01B']) {
      await messageDb.upsert(row(id), roomId: 'room1');
    }
    // Deleted for me in an earlier launch.
    await messageDb.deleteForMe('01A');
    final container = await _container(
      conn: conn,
      me: me,
      messageDb: messageDb,
    );
    container.read(roomMessageRouterProvider);

    conn.emit(
      RoomsFrame(
        rooms: [
          RoomDetail(
            roomId: 'room1',
            name: '',
            members: [_member('court', me), _member('kaitlyn', peer)],
            createdAt: DateTime.utc(2026, 6, 10),
          ),
        ],
      ),
    );
    await pumpUntil(() => _sentOfKind(conn, 'Subscribe').isNotEmpty);

    expect(container.read(messageStoreProvider('room1')).map((m) => m.id), [
      '01B',
    ]);
    // A replay of it after relaunch (the router adds to the store first).
    container.read(messageStoreProvider('room1').notifier).add(row('01A'));
    expect(container.read(messageStoreProvider('room1')).map((m) => m.id), [
      '01B',
    ]);
  });

  test('the room list publishes at once, but the inbox reads as synced only '
      'after every room\'s local history has loaded', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final messageDb = await _ffiMessageDb();
    await messageDb.upsert(
      Msg(
        id: '01A',
        from: 'kaitlyn',
        to: 'room2',
        body: 'cached',
        ts: DateTime.utc(2026, 6, 10, 12),
      ),
      roomId: 'room2',
    );
    final container = await _container(
      conn: conn,
      me: me,
      messageDb: messageDb,
    );
    container.read(roomMessageRouterProvider);

    // Whether any room had loaded when the list was published: none should
    // have, since publishing comes before any db read, so frames that follow
    // the room list (the partner's profile, presence) find their room.
    bool? anyHydratedAtPublish;
    container.listen(inboxStateProvider, (_, next) {
      if (next.rooms.isEmpty || anyHydratedAtPublish != null) return;
      anyHydratedAtPublish = [
        'room1',
        'room2',
      ].any((id) => container.read(roomHydratedProvider(id)));
    });
    // Snapshot both rooms' state at the moment the home list is allowed to
    // show (synced flips true).
    final atSynced = <String, (bool, int)>{};
    container.listen(inboxSyncedProvider, (_, synced) {
      if (!synced || atSynced.isNotEmpty) return;
      for (final id in ['room1', 'room2']) {
        atSynced[id] = (
          container.read(roomHydratedProvider(id)),
          container.read(messageStoreProvider(id)).length,
        );
      }
    });

    RoomDetail detail(String id) => RoomDetail(
      roomId: id,
      name: id == 'room1' ? '' : id,
      members: [_member('court', me), _member('kaitlyn', peer)],
      createdAt: DateTime.utc(2026, 6, 10),
    );
    conn.emit(RoomsFrame(rooms: [detail('room1'), detail('room2')]));
    await pumpUntil(() => _sentOfKind(conn, 'Subscribe').length == 2);

    expect(anyHydratedAtPublish, isFalse);
    expect(atSynced['room1'], (true, 0));
    expect(atSynced['room2'], (true, 1));
  });

  test('a profile republish that fails after the room list lands is reported, '
      'not left to escape', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(
      conn: conn,
      me: me,
      overrides: [
        accountProvider.overrideWith(
          (_) async => throw StateError('account store unreadable'),
        ),
      ],
    );
    container.read(roomMessageRouterProvider);
    conn.emit(
      RoomsFrame(
        rooms: [
          RoomDetail(
            roomId: 'room1',
            name: '',
            members: [_member('court', me), _member('kaitlyn', peer)],
            createdAt: DateTime.utc(2026, 6, 10),
          ),
        ],
      ),
    );
    await pumpUntil(() => _sentOfKind(conn, 'Subscribe').isNotEmpty);
    // An escaped error fails the test from the zone; give the republish,
    // which starts after the Subscribe, time to run.
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });

  test('the partner\'s profile sent right after the room list lands, even '
      'while room history is still loading', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final conn = _FakeConn();
    final container = await _container(
      conn: conn,
      me: me,
      overrides: [
        accountProvider.overrideWith(
          (_) async => LocalAccount(
            username: 'court',
            ed25519PubBase64: base64.encode(me.ed25519PublicKey),
            x25519PubBase64: base64.encode(me.x25519PublicKey),
            createdAt: DateTime.utc(2026, 6, 10),
          ),
        ),
      ],
    );
    await container.read(accountProvider.future);
    container.read(roomMessageRouterProvider);

    final room = Room(
      roomId: 'room1',
      name: '',
      members: [_member('court', me), _member('kaitlyn', peer)],
      createdAt: DateTime.utc(2026, 6, 10),
    );
    // Kaitlyn's sealed profile, as the server replays it on connect.
    final capture = _FakeConn();
    await publishProfile(
      conn: capture,
      coupleRoom: room,
      me: peer,
      selfUsername: 'kaitlyn',
      data: const ProfileData(displayName: 'Kait', avatar: null),
      cache: RoomKeyCache(),
    );
    final envelope =
        (_sentOfKind(capture, 'PublishProfile').single
                as Map<String, Object?>)['envelope']!
            as String;

    // The server's connect order: Rooms, then Presence, then the profile,
    // back to back.
    conn.emit(
      RoomsFrame(
        rooms: [
          RoomDetail(
            roomId: room.roomId,
            name: room.name,
            members: room.members,
            createdAt: room.createdAt,
          ),
        ],
      ),
    );
    conn.emit(ProfileFrame(user: 'kaitlyn', envelopeB64: envelope));

    await pumpUntil(
      () => container.read(profileStoreProvider).forUsername('kaitlyn') != null,
    );
    // Let the room finish loading and subscribing before teardown closes the
    // db under it.
    await pumpUntil(() => _sentOfKind(conn, 'Subscribe').isNotEmpty);
    expect(
      container.read(profileStoreProvider).forUsername('kaitlyn')!.displayName,
      'Kait',
    );
  });

  group('chat haptics (#76, #77)', () {
    /// A router with [feedback] over a two-person room1 whose message
    /// `target-1` (mine) is in both the store and the db; room1 is open when
    /// [active]. Returns what a test needs to emit sealed frames.
    Future<
      ({
        ProviderContainer container,
        MessageDb db,
        _FakeConn conn,
        Future<String> Function(String plaintext) seal,
        Future<String> Function(String plaintext) sealSelf,
      })
    >
    rig(_RecordingFeedback feedback, {bool active = true}) async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final db = await _ffiMessageDb();
      final container = await _container(
        conn: conn,
        me: me,
        messageDb: db,
        outbox: MemoryOutboxStore(),
        overrides: [messageFeedbackProvider.overrideWithValue(feedback)],
      );
      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      final target = Msg(
        id: 'target-1',
        from: 'court',
        to: 'room1',
        body: 'hi love',
        ts: DateTime.utc(2026, 6, 10, 12),
      );
      container.read(messageStoreProvider('room1').notifier).add(target);
      await db.upsert(target, roomId: 'room1');
      if (active) container.read(activeRoomProvider.notifier).state = 'room1';
      container.read(roomMessageRouterProvider);
      final key = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      // My own self-copy is sealed to myself, as buildSendFrame does.
      final selfKey = await deriveRoomKey(
        me: me,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      return (
        container: container,
        db: db,
        conn: conn,
        seal: (String plaintext) => encryptOutgoing(key, plaintext),
        sealSelf: (String plaintext) => encryptOutgoing(selfKey, plaintext),
      );
    }

    /// Emits a reaction on `target-1` and returns how many reaction taps it
    /// played. Waits until the db holds the result: the cue decision is made
    /// before that write, and waiting also keeps teardown from closing the db
    /// mid-write.
    Future<int> reactionCue({
      bool active = true,
      bool replayed = false,
      String? clientMsgId,
      String from = 'kaitlyn',
      String emoji = '❤️',
      Map<String, String> before = const {},
    }) async {
      final feedback = _RecordingFeedback();
      final r = await rig(feedback, active: active);
      for (final e in before.entries) {
        r.container
            .read(messageStoreProvider('room1').notifier)
            .applyReaction('target-1', e.key, e.value);
        await r.db.applyReaction('target-1', e.key, e.value);
      }
      r.conn.emit(
        MessageFrame(
          id: 'reaction-1',
          roomId: 'room1',
          from: from,
          ts: DateTime.utc(2026, 6, 10, 12, 1),
          body: await (from == 'court' ? r.sealSelf : r.seal)(
            ReactionContent(targetId: 'target-1', emoji: emoji).encode(),
          ),
          replayed: replayed,
          clientMsgId: clientMsgId,
        ),
      );
      final want = emoji.isEmpty ? null : emoji;
      final sw = Stopwatch()..start();
      while ((await r.db.messagesFor('room1')).single.reactions[from] != want) {
        if (sw.elapsed > const Duration(seconds: 5)) {
          throw StateError('reaction never reached the db');
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      return feedback.reactionCount;
    }

    test(
      'a live partner reaction in the open room plays the reaction tap',
      () async {
        expect(await reactionCue(), 1);
      },
    );

    test('a replayed partner reaction plays no tap', () async {
      expect(await reactionCue(replayed: true), 0);
    });

    test('a partner reaction in a room not on screen plays no tap', () async {
      expect(await reactionCue(active: false), 0);
    });

    test('the partner taking a reaction back plays no tap', () async {
      expect(await reactionCue(emoji: '', before: const {'kaitlyn': '❤️'}), 0);
    });

    test(
      'my own reaction echo plays no tap (mine buzzes on the tap)',
      () async {
        expect(
          await reactionCue(from: 'court', clientMsgId: 'cmid-react-1'),
          0,
        );
      },
    );

    /// Emits a live partner text and returns the recorded cues once it chimes.
    Future<_RecordingFeedback> textCue(String text, {ReplyRef? replyTo}) async {
      final feedback = _RecordingFeedback();
      final r = await rig(feedback);
      r.conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12, 2),
          body: await r.seal(TextContent(text, replyTo: replyTo).encode()),
          replayed: false,
        ),
      );
      await pumpUntil(() => feedback.receivedCount > 0);
      return feedback;
    }

    test('photos sent together arrive as one message with one chime', () async {
      final feedback = _RecordingFeedback();
      final r = await rig(feedback);
      const photos = [
        AttachmentDescriptor(
          blobKey: 'blob-1',
          contentKeyB64: 'k',
          nonceB64: 'n',
          mime: 'image/jpeg',
          filename: 'a.jpg',
          size: 1,
          width: 4,
          height: 3,
          durationMs: null,
          thumbB64: 't',
        ),
        AttachmentDescriptor(
          blobKey: 'blob-2',
          contentKeyB64: 'k',
          nonceB64: 'n',
          mime: 'image/jpeg',
          filename: 'b.jpg',
          size: 1,
          width: 4,
          height: 3,
          durationMs: null,
          thumbB64: 't',
        ),
      ];
      r.conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12, 2),
          body: await r.seal(
            const PhotosContent(photos, caption: 'the lake').encode(),
          ),
          replayed: false,
        ),
      );
      await pumpUntil(() => feedback.receivedCount > 0);
      expect(feedback.receivedCount, 1);
      // The chime comes after the store but may beat the db write.
      final sw = Stopwatch()..start();
      while ((await r.db.messagesFor('room1')).length < 2) {
        if (sw.elapsed > const Duration(seconds: 5)) {
          throw StateError('the group never reached the db');
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      for (final m in [
        r.container
            .read(messageStoreProvider('room1'))
            .singleWhere((m) => m.id == 'm1'),
        (await r.db.messagesFor('room1')).singleWhere((m) => m.id == 'm1'),
      ]) {
        expect(m.body, 'the lake');
        expect(m.album.map((d) => d.blobKey), ['blob-1', 'blob-2']);
      }

      r.conn.emit(
        MessageFrame(
          id: 'm2',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12, 3),
          body: await r.seal(
            const ReactionContent(
              targetId: 'm1',
              emoji: '😍',
              photo: 1,
            ).encode(),
          ),
          replayed: false,
        ),
      );
      await pumpUntil(() => feedback.reactionCount > 0);
      final m = r.container
          .read(messageStoreProvider('room1'))
          .singleWhere((m) => m.id == 'm1');
      expect(m.reactionsOn(1), {'kaitlyn': '😍'});
      expect(m.reactionsOn(0), isEmpty);
      while ((await r.db.messagesFor(
        'room1',
      )).singleWhere((m) => m.id == 'm1').reactionsOn(1).isEmpty) {
        if (sw.elapsed > const Duration(seconds: 10)) {
          throw StateError('the reaction never reached the db');
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    });

    test('a live love tap arrives as the heartbeat', () async {
      final feedback = await textCue('❤️');
      expect(feedback.receivedCount, 1);
      expect(feedback.loveTapCount, 1);
    });

    test('a heart inside other text plays the plain received cue', () async {
      final feedback = await textCue('hi ❤️');
      expect(feedback.receivedCount, 1);
      expect(feedback.loveTapCount, 0);
    });

    test('a quoted heart reply plays the plain received cue', () async {
      final feedback = await textCue(
        '❤️',
        replyTo: const ReplyRef(
          id: 'target-1',
          author: 'court',
          kind: 'text',
          text: 'hi love',
        ),
      );
      expect(feedback.receivedCount, 1);
      expect(feedback.loveTapCount, 0);
    });
  });

  group('channel updates and unknown kinds', () {
    Future<(ProviderContainer, _FakeConn, DerivedIdentity, DerivedIdentity)>
    setup({
      required String roomName,
      OutboxStore? outbox,
      MessageDb? messageDb,
      _RecordingFeedback? feedback,
      bool active = false,
    }) async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final container = await _container(
        conn: conn,
        me: me,
        outbox: outbox,
        messageDb: messageDb,
        overrides: [
          if (feedback != null)
            messageFeedbackProvider.overrideWithValue(feedback),
          accountProvider.overrideWith(
            (_) async => LocalAccount(
              username: 'court',
              ed25519PubBase64: base64.encode(me.ed25519PublicKey),
              x25519PubBase64: base64.encode(me.x25519PublicKey),
              createdAt: DateTime.utc(2026, 6, 10),
            ),
          ),
        ],
      );
      await container.read(accountProvider.future);
      container.read(inboxStateProvider.notifier).setRooms([
        Room(
          roomId: 'room1',
          name: roomName,
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ]);
      if (active) container.read(activeRoomProvider.notifier).state = 'room1';
      container.read(roomMessageRouterProvider);
      return (container, conn, me, peer);
    }

    Future<String> fromPartner(
      DerivedIdentity me,
      DerivedIdentity peer,
      String plain,
    ) async => encryptOutgoing(
      await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      ),
      plain,
    );

    const update = ChannelUpdateContent(name: 'Date ideas');

    test('a channel_update from the partner adds a timeline row without '
        'unread, chime or banner', () async {
      final feedback = _RecordingFeedback();
      final (container, conn, me, peer) = await setup(
        roomName: 'Date ideas',
        feedback: feedback,
        active: true,
      );
      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await fromPartner(me, peer, update.encode()),
          replayed: false,
        ),
      );
      final db = await container.read(messageDbProvider.future);
      await dbSettledAt(db, 'room1', 'm1');
      // Let any (wrongly) scheduled live-branch work run before asserting.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final row = container.read(messageStoreProvider('room1')).single;
      expect(row.body, '');
      expect(row.channelUpdate?.name, 'Date ideas');
      expect(row.isTimelineEvent, isTrue);
      expect(feedback.receivedCount, 0);
      expect(container.read(incomingBannerProvider), isNull);
      // Still counted by the server's unread_count, so it is marked read.
      await pumpUntil(() => _sentOfKind(conn, 'MarkRead').isNotEmpty);
    });

    test(
      'a channel_update from the partner in another room pops no banner',
      () async {
        final (container, conn, me, peer) = await setup(roomName: 'Date ideas');
        conn.emit(
          MessageFrame(
            id: 'm1',
            roomId: 'room1',
            from: 'kaitlyn',
            ts: DateTime.utc(2026, 6, 10, 12),
            body: await fromPartner(me, peer, update.encode()),
            replayed: false,
          ),
        );
        final db = await container.read(messageDbProvider.future);
        await dbSettledAt(db, 'room1', 'm1');
        expect(container.read(messageStoreProvider('room1')), hasLength(1));
        expect(container.read(incomingBannerProvider), isNull);
      },
    );

    test('a channel_update in the partner chat is ignored', () async {
      final outbox = MemoryOutboxStore();
      final (container, conn, me, peer) = await setup(
        roomName: '',
        outbox: outbox,
      );
      final selfPub = base64.encode(me.x25519PublicKey);
      await outbox.enqueue(
        clientMsgId: 'cli-1',
        roomId: 'room1',
        bodies: {selfPub: 'ct'},
      );
      final db = await container.read(messageDbProvider.future);
      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await fromPartner(me, peer, update.encode()),
          replayed: false,
        ),
      );
      // The same update echoed as my own self-copy: no row, outbox row cleared.
      conn.emit(
        MessageFrame(
          id: 'srv-1',
          roomId: 'room1',
          from: 'court',
          ts: DateTime.utc(2026, 6, 10, 12, 1),
          body: await encryptOutgoing(
            await deriveRoomKey(
              me: me,
              peerX25519Pub: me.x25519PublicKey,
              roomId: 'room1',
            ),
            update.encode(),
          ),
          replayed: false,
          clientMsgId: 'cli-1',
        ),
      );
      await outboxDrained(outbox);

      expect(container.read(messageStoreProvider('room1')), isEmpty);
      expect(await db.messagesFor('room1'), isEmpty);
    });

    test('an empty channel_update is dropped', () async {
      final (container, conn, me, peer) = await setup(roomName: 'Date ideas');
      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await fromPartner(
            me,
            peer,
            const ChannelUpdateContent().encode(),
          ),
          replayed: false,
        ),
      );
      // A trailing text proves the empty update was processed first.
      conn.emit(
        MessageFrame(
          id: 'm2',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12, 1),
          body: await fromPartner(me, peer, const TextContent('hi').encode()),
          replayed: false,
        ),
      );
      final db = await container.read(messageDbProvider.future);
      await dbSettledAt(db, 'room1', 'm2');
      expect(container.read(messageStoreProvider('room1')).map((m) => m.id), [
        'm2',
      ]);
    });

    test('an unknown kind is kept hidden in the cache and never reaches the '
        'timeline', () async {
      final feedback = _RecordingFeedback();
      final (container, conn, me, peer) = await setup(
        roomName: 'Date ideas',
        feedback: feedback,
        active: true,
      );
      final db = await container.read(messageDbProvider.future);
      const raw = '{"v":1,"kind":"hologram","x":1}';
      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await fromPartner(me, peer, raw),
          replayed: false,
        ),
      );
      await dbSettledAt(db, 'room1', 'm1');
      final cached = await db.messagesFor('room1');

      expect(cached.single.unsupportedBody, raw);
      expect(cached.single.isHidden, isTrue);
      expect(container.read(messageStoreProvider('room1')), isEmpty);
      expect(feedback.receivedCount, 0);
    });

    test(
      'a hidden row this build understands is re-applied on hydrate',
      () async {
        final messageDb = await _ffiMessageDb();
        await messageDb.upsert(
          Msg(
            id: '01A',
            from: 'kaitlyn',
            to: 'room1',
            body: '',
            ts: DateTime.utc(2026, 6, 10, 12),
            unsupportedBody: update.encode(),
          ),
          roomId: 'room1',
        );
        await messageDb.upsert(
          Msg(
            id: '01B',
            from: 'kaitlyn',
            to: 'room1',
            body: 'later',
            ts: DateTime.utc(2026, 6, 10, 13),
          ),
          roomId: 'room1',
        );
        await messageDb.upsert(
          Msg(
            id: '01C',
            from: 'kaitlyn',
            to: 'room1',
            body: '',
            ts: DateTime.utc(2026, 6, 10, 14),
            unsupportedBody: '{"v":1,"kind":"hologram"}',
          ),
          roomId: 'room1',
        );
        final (container, conn, me, peer) = await setup(
          roomName: 'Date ideas',
          messageDb: messageDb,
        );
        conn.emit(
          RoomsFrame(
            rooms: [
              RoomDetail(
                roomId: 'room1',
                name: 'Date ideas',
                members: [_member('court', me), _member('kaitlyn', peer)],
                createdAt: DateTime.utc(2026, 6, 10),
              ),
            ],
          ),
        );
        await pumpUntil(() => _sentOfKind(conn, 'Subscribe').isNotEmpty);

        final rows = container.read(messageStoreProvider('room1'));
        expect(rows.map((m) => m.id), ['01A', '01B']);
        expect(rows.first.channelUpdate?.name, 'Date ideas');
        // The still-unknown row stays hidden; the understood one is no longer.
        final cached = {
          for (final m in await messageDb.messagesFor('room1')) m.id: m,
        };
        expect(cached['01A']!.isHidden, isFalse);
        expect(cached['01A']!.channelUpdate?.name, 'Date ideas');
        expect(cached['01C']!.isHidden, isTrue);
      },
    );

    test('a live unknown kind in the active room is marked read, one in '
        'another room is not', () async {
      // Not open first: both share the saved data, and a read that isn't
      // confirmed is sent again by the next session.
      for (final active in [false, true]) {
        final (container, conn, me, peer) = await setup(
          roomName: 'Date ideas',
          active: active,
        );
        final db = await container.read(messageDbProvider.future);
        conn.emit(
          MessageFrame(
            id: 'm1',
            roomId: 'room1',
            from: 'kaitlyn',
            ts: DateTime.utc(2026, 6, 10, 12),
            body: await fromPartner(me, peer, '{"v":1,"kind":"hologram"}'),
            replayed: false,
          ),
        );
        await dbSettledAt(db, 'room1', 'm1');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(_sentOfKind(conn, 'MarkRead').isNotEmpty, active);
      }
    });

    test('a live reaction in the open chat is read, so it can never count '
        'later', () async {
      final (container, conn, me, peer) = await setup(
        roomName: 'Date ideas',
        active: true,
      );
      conn.emit(
        MessageFrame(
          id: 'm9',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await fromPartner(
            me,
            peer,
            const ReactionContent(targetId: 'm1', emoji: '💜').encode(),
          ),
          replayed: false,
        ),
      );
      await pumpUntil(() => _sentOfKind(conn, 'MarkRead').isNotEmpty);
      expect(
        (_sentOfKind(conn, 'MarkRead').single as Map)['up_to_message_id'],
        'm9',
      );
      expect(container.read(messageStoreProvider('room1')), isEmpty);
    });

    test('a message that lands while nobody is looking is read only when they '
        'are again', () async {
      final (container, conn, me, peer) = await setup(
        roomName: 'Date ideas',
        active: true,
      );
      container.read(lookingProvider.notifier).set(false);
      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await fromPartner(me, peer, 'hi'),
          replayed: false,
        ),
      );
      await pumpUntil(
        () => container.read(messageStoreProvider('room1')).isNotEmpty,
      );
      await pumpEventQueue();
      expect(_sentOfKind(conn, 'MarkRead'), isEmpty);

      container.read(lookingProvider.notifier).set(true);
      await pumpUntil(() => _sentOfKind(conn, 'MarkRead').isNotEmpty);
      final db = await container.read(messageDbProvider.future);
      await dbSettledAt(db, 'room1', 'm1');
    });

    test('a lost connection makes every count old', () async {
      final (container, conn, _, _) = await setup(roomName: 'Date ideas');
      conn.emit(const UnreadFrame(roomId: 'room1', count: 1));
      await pumpUntil(() => container.read(freshUnreadProvider).isNotEmpty);
      container.read(roomMessageRouterProvider).attach(null);
      expect(container.read(freshUnreadProvider), isEmpty);
    });

    test(
      'the server\'s count lands on the room, and confirms a read',
      () async {
        final (container, conn, _, _) = await setup(roomName: 'Date ideas');
        final report = container.read(readReportProvider.notifier);
        report.received('room1', 'm2');
        report.report('room1');
        expect(container.read(readReportProvider), {'room1': 'm2'});

        conn.emit(const UnreadFrame(roomId: 'room1', count: 2));
        await pumpUntil(
          () => container.read(serverUnreadProvider)['room1'] == 2,
        );
        expect(container.read(readReportProvider), isNotEmpty);

        conn.emit(const UnreadFrame(roomId: 'room1', count: 0, readUpTo: 'm2'));
        await pumpUntil(() => container.read(readReportProvider).isEmpty);
        expect(container.read(serverUnreadProvider)['room1'], 0);
      },
    );

    test('coming back to the app asks for the counts again', () async {
      final (container, conn, me, peer) = await setup(roomName: 'Date ideas');
      conn.emit(
        RoomsFrame(
          rooms: [
            RoomDetail(
              roomId: 'room1',
              name: 'Date ideas',
              members: [_member('court', me), _member('kaitlyn', peer)],
              createdAt: DateTime.utc(2026, 6, 10),
            ),
          ],
        ),
      );
      await pumpUntil(() => _sentOfKind(conn, 'Subscribe').isNotEmpty);
      conn.emit(const UnreadFrame(roomId: 'room1', count: 1));
      await pumpUntil(() => container.read(freshUnreadProvider).isNotEmpty);

      container.read(lookingProvider.notifier).set(false);
      await pumpEventQueue();
      expect(_sentOfKind(conn, 'Subscribe'), hasLength(1));
      container.read(lookingProvider.notifier).set(true);
      // Pushes may have moved the badge meanwhile, so the old count is out.
      expect(container.read(freshUnreadProvider), isEmpty);
      await pumpUntil(() => _sentOfKind(conn, 'Subscribe').length == 2);
      expect(container.read(serverUnreadProvider), {'room1': 1});
    });

    test('a read the server never confirmed is sent again when it counts '
        'something new', () async {
      final (container, conn, _, _) = await setup(roomName: 'Date ideas');
      container.read(readReportProvider.notifier)
        ..received('room1', 'm2')
        ..report('room1');
      await pumpUntil(() => _sentOfKind(conn, 'MarkRead').length == 1);
      conn.emit(const UnreadFrame(roomId: 'room1', count: 1));
      await pumpUntil(() => _sentOfKind(conn, 'MarkRead').length == 2);
      conn.emit(const UnreadFrame(roomId: 'room1', count: 1, readUpTo: 'm2'));
      await pumpUntil(() => container.read(readReportProvider).isEmpty);
      expect(_sentOfKind(conn, 'MarkRead'), hasLength(2));
    });

    test('something still counted in the open chat is read', () async {
      final (container, conn, _, _) = await setup(
        roomName: 'Date ideas',
        active: true,
      );
      container.read(readReportProvider.notifier).received('room1', 'm3');
      conn.emit(const UnreadFrame(roomId: 'room1', count: 1));
      await pumpUntil(() => _sentOfKind(conn, 'MarkRead').isNotEmpty);
    });

    test('a dropped partner-chat channel_update is marked read when live in '
        'the open room', () async {
      final (container, conn, me, peer) = await setup(
        roomName: '',
        active: true,
      );
      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await fromPartner(me, peer, update.encode()),
          replayed: false,
        ),
      );
      await pumpUntil(() => _sentOfKind(conn, 'MarkRead').isNotEmpty);
      expect(container.read(messageStoreProvider('room1')), isEmpty);
    });

    test('a replayed unknown kind schedules a debounced MarkRead', () async {
      final (container, conn, me, peer) = await setup(
        roomName: 'Date ideas',
        active: true,
      );
      final db = await container.read(messageDbProvider.future);
      conn.emit(
        MessageFrame(
          id: 'm1',
          roomId: 'room1',
          from: 'kaitlyn',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await fromPartner(me, peer, '{"v":1,"kind":"hologram"}'),
          replayed: true,
        ),
      );
      await dbSettledAt(db, 'room1', 'm1');
      await pumpUntil(() => _sentOfKind(conn, 'MarkRead').isNotEmpty);
    });

    test('my own channel_update echo reconciles the optimistic row and clears '
        'the outbox', () async {
      final outbox = MemoryOutboxStore();
      final (container, conn, me, _) = await setup(
        roomName: 'Date ideas',
        outbox: outbox,
      );
      final selfPub = base64.encode(me.x25519PublicKey);
      await outbox.enqueue(
        clientMsgId: 'cli-1',
        roomId: 'room1',
        bodies: {selfPub: 'ct'},
      );
      container
          .read(messageStoreProvider('room1').notifier)
          .add(
            Msg(
              id: 'cli-1',
              from: 'court',
              to: 'room1',
              body: '',
              ts: DateTime.utc(2026, 6, 10, 12),
              clientMsgId: 'cli-1',
              sendStatus: SendStatus.sending,
              channelUpdate: update,
            ),
          );
      conn.emit(
        MessageFrame(
          id: 'srv-1',
          roomId: 'room1',
          from: 'court',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: await encryptOutgoing(
            await deriveRoomKey(
              me: me,
              peerX25519Pub: me.x25519PublicKey,
              roomId: 'room1',
            ),
            update.encode(),
          ),
          replayed: false,
          clientMsgId: 'cli-1',
        ),
      );
      await outboxDrained(outbox);
      final db = await container.read(messageDbProvider.future);
      await dbSettledAt(db, 'room1', 'srv-1');

      final rows = container.read(messageStoreProvider('room1'));
      expect(rows, hasLength(1));
      expect(rows.single.id, 'srv-1');
      expect(rows.single.sendStatus, SendStatus.sent);
      expect(rows.single.channelUpdate?.name, 'Date ideas');
    });
  });

  group('channel deletion', () {
    Msg cached(String id, String room) => Msg(
      id: id,
      from: 'kaitlyn',
      to: room,
      body: 'cached $id',
      ts: DateTime.utc(2026, 6, 10, 12),
    );

    /// court's router with a cached message in [cachedRooms], then a Rooms
    /// list of [listed] (`(id, name)`), waited on until the inbox reads as
    /// synced (the sweep runs before that flag flips).
    Future<(ProviderContainer, _FakeConn, MessageDb)> connect({
      required List<(String, String)> listed,
      List<String> cachedRooms = const [],
      OutboxStore? outbox,
      MessageDb? messageDb,
      bool settle = true,
    }) async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final conn = _FakeConn();
      final db = messageDb ?? await _ffiMessageDb();
      for (final room in cachedRooms) {
        await db.upsert(cached('01$room', room), roomId: room);
      }
      final container = await _container(
        conn: conn,
        me: me,
        messageDb: db,
        outbox: outbox ?? MemoryOutboxStore(),
        overrides: [
          accountProvider.overrideWith(
            (_) async => LocalAccount(
              username: 'court',
              ed25519PubBase64: base64.encode(me.ed25519PublicKey),
              x25519PubBase64: base64.encode(me.x25519PublicKey),
              createdAt: DateTime.utc(2026, 6, 10),
            ),
          ),
        ],
      );
      container.read(roomMessageRouterProvider);
      conn.emit(
        RoomsFrame(
          rooms: [
            for (final (id, name) in listed)
              RoomDetail(
                roomId: id,
                name: name,
                members: [_member('court', me), _member('kaitlyn', peer)],
                createdAt: DateTime.utc(2026, 6, 10),
              ),
          ],
        ),
      );
      // Unsettled: the caller holds the connect partway and waits itself.
      if (!settle) return (container, conn, db);
      await pumpUntil(() => container.read(inboxSyncedProvider));
      // Subscribe goes out after the synced flag, followed by the profile
      // republish; wait for it so no router work outlives the test (teardown
      // would dispose the container under it).
      await pumpUntil(
        () => _sentOfKind(conn, 'Subscribe').length == listed.length,
      );
      return (container, conn, db);
    }

    /// Waits for [roomId]'s purge to finish. The RoomDeletion goes out before
    /// the wipe, and the wipe's last step resets the room's hydrated flag.
    Future<void> purged(ProviderContainer container, String roomId) =>
        pumpUntil(() => !container.read(roomHydratedProvider(roomId)));

    test(
      'RoomDeleted hides and purges the room and emits a RoomDeletion',
      () async {
        final (container, conn, db) = await connect(
          listed: [('dm', ''), ('chan', 'Travel')],
          cachedRooms: ['chan'],
        );

        conn.emit(const RoomDeletedFrame(roomId: 'chan', deletedBy: 'kaitlyn'));
        await purged(container, 'chan');

        final event = container.read(roomDeletionsProvider)!;
        expect(event.roomId, 'chan');
        expect(event.roomName, 'Travel');
        expect(event.deletedBy, 'kaitlyn');
        expect(container.read(inboxStateProvider).rooms.map((r) => r.roomId), [
          'dm',
        ]);
        expect(await db.messagesFor('chan'), isEmpty);
      },
    );

    test(
      'a frame for a deleted room arriving after RoomDeleted is dropped',
      () async {
        final (container, conn, _) = await connect(
          listed: [('dm', ''), ('chan', 'Travel')],
        );
        conn.emit(const RoomDeletedFrame(roomId: 'chan', deletedBy: 'kaitlyn'));
        await purged(container, 'chan');

        conn.emit(
          const TypingFrame(roomId: 'chan', from: 'kaitlyn', typing: true),
        );
        conn.emit(const RoomRenamedFrame(roomId: 'chan', name: 'Back'));
        // A frame for a live room proves the earlier ones were processed.
        conn.emit(
          const TypingFrame(roomId: 'dm', from: 'kaitlyn', typing: true),
        );
        await pumpUntil(() => container.read(typingProvider('dm')));

        expect(container.read(typingProvider('chan')), isFalse);
        expect(container.read(inboxStateProvider).rooms.map((r) => r.roomId), [
          'dm',
        ]);
      },
    );

    test(
      'a message still decrypting when RoomDeleted lands is not written',
      () async {
        final (container, conn, db) = await connect(
          listed: [('dm', ''), ('chan', 'Travel')],
        );
        final me = await deriveIdentity(seedA);
        final peer = await deriveIdentity(seedB);
        final key = await deriveRoomKey(
          me: peer,
          peerX25519Pub: me.x25519PublicKey,
          roomId: 'chan',
        );
        final body = await encryptOutgoing(key, 'secret');

        // The message passes the frame guard, then awaits its decrypt while
        // the delete is applied.
        conn.emit(
          MessageFrame(
            id: 'm1',
            roomId: 'chan',
            from: 'kaitlyn',
            ts: DateTime.utc(2026, 6, 10, 12),
            body: body,
            replayed: false,
          ),
        );
        conn.emit(const RoomDeletedFrame(roomId: 'chan', deletedBy: 'kaitlyn'));
        await pumpUntil(() => container.read(roomDeletionsProvider) != null);
        // Proving absence: a bounded wait for the in-flight ingest to finish.
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(await db.messagesFor('chan'), isEmpty);
        expect(container.read(messageStoreProvider('chan')), isEmpty);
      },
    );

    test('my echo already being applied when RoomDeleted lands is not '
        'written after the purge', () async {
      final outbox = _GatedOutboxStore();
      final (container, conn, db) = await connect(
        listed: [('dm', ''), ('chan', 'Travel')],
        outbox: outbox,
      );
      final me = await deriveIdentity(seedA);
      final key = await deriveRoomKey(
        me: me,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'chan',
      );
      final body = await encryptOutgoing(key, 'see you there');

      // My self-copy gets as far as dropping its outbox row, and is held
      // there while the delete is applied.
      conn.emit(
        MessageFrame(
          id: 'srv-1',
          roomId: 'chan',
          from: 'court',
          ts: DateTime.utc(2026, 6, 10, 12),
          body: body,
          replayed: false,
          clientMsgId: 'cli-1',
        ),
      );
      await pumpUntil(() => outbox.held);
      conn.emit(const RoomDeletedFrame(roomId: 'chan', deletedBy: 'court'));
      await pumpUntil(() => container.read(roomDeletionsProvider) != null);
      outbox.release();
      // Proving absence: a bounded wait for the held apply and the purge.
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(await db.messagesFor('chan'), isEmpty);
      expect(await db.roomIds(), isNot(contains('chan')));
    });

    test('a hydrate still loading when the room is deleted does not mark it '
        'hydrated or subscribe', () async {
      final db = _GatedMessageDb(await _ffiDb());
      // 'chan' first: rooms hydrate in order, so its hydrate is the one held,
      // after its history has loaded.
      final (container, conn, _) = await connect(
        listed: [('chan', 'Travel'), ('dm', '')],
        messageDb: db,
        settle: false,
      );
      await pumpUntil(() => db.held);

      await container
          .read(roomMessageRouterProvider)
          .applyDeletion('chan', deletedBy: 'kaitlyn');
      db.release();
      await pumpUntil(() => _sentOfKind(conn, 'Subscribe').isNotEmpty);

      expect(container.read(roomHydratedProvider('chan')), isFalse);
      expect(
        _sentOfKind(
          conn,
          'Subscribe',
        ).map((m) => (m as Map<String, Object?>)['room_id']),
        ['dm'],
      );
    });

    test('applyDeletion removes a room the server already deleted, the same '
        'way RoomDeleted does', () async {
      final (container, _, db) = await connect(
        listed: [('dm', ''), ('chan', 'Travel')],
        cachedRooms: ['chan'],
      );

      await container
          .read(roomMessageRouterProvider)
          .applyDeletion('chan', deletedBy: 'court');

      final event = container.read(roomDeletionsProvider)!;
      expect(event.roomId, 'chan');
      expect(event.roomName, 'Travel');
      expect(event.deletedBy, 'court');
      expect(container.read(inboxStateProvider).rooms.map((r) => r.roomId), [
        'dm',
      ]);
      expect(await db.roomIds(), isNot(contains('chan')));
    });

    test('a Rooms list missing a locally known room purges it', () async {
      final (_, _, db) = await connect(
        listed: [('dm', ''), ('chan', 'Travel')],
        cachedRooms: ['gone'],
      );
      expect(await db.roomIds(), isNot(contains('gone')));
    });

    test('an empty Rooms list purges nothing', () async {
      final (_, _, db) = await connect(listed: [], cachedRooms: ['chan']);
      expect(await db.roomIds(), contains('chan'));
    });

    test('a Rooms list whose partner chat was renamed (an old build allowed '
        'it) still purges a missing room', () async {
      final (_, _, db) = await connect(
        listed: [('dm', 'Us'), ('chan', 'Travel')],
        cachedRooms: ['gone'],
      );
      expect(await db.roomIds(), isNot(contains('gone')));
    });

    test('a Rooms list drops queued sends for a room it no longer lists, even '
        'one with no cached history', () async {
      final outbox = MemoryOutboxStore();
      await outbox.enqueue(
        clientMsgId: 'c-gone',
        roomId: 'gone',
        bodies: const {'court': 'x', 'kaitlyn': 'y'},
      );
      await outbox.enqueue(
        clientMsgId: 'c-chan',
        roomId: 'chan',
        bodies: const {'court': 'x', 'kaitlyn': 'y'},
      );
      await connect(listed: [('dm', ''), ('chan', 'Travel')], outbox: outbox);
      expect((await outbox.pending()).map((r) => r.clientMsgId), ['c-chan']);
    });
  });

  test(
    'a new socket re-subscribes to rooms the old socket subscribed to',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final first = _FakeConn();
      final second = _FakeConn();
      final pending = [first, second];
      final db = await _ffiMessageDb();
      final container = ProviderContainer(
        overrides: [
          liveConnectionProvider.overrideWith((_) async => pending.removeAt(0)),
          currentIdentityProvider.overrideWith((_) async => me),
          messageDbProvider.overrideWith((_) async => db),
        ],
      );
      addTearDown(container.dispose);
      await container.read(liveConnectionProvider.future);
      final router = container.read(roomMessageRouterProvider);
      final rooms = RoomsFrame(
        rooms: [
          RoomDetail(
            roomId: 'room1',
            name: '',
            members: [_member('court', me), _member('kaitlyn', peer)],
            createdAt: DateTime.utc(2026, 6, 10),
          ),
        ],
      );

      first.emit(rooms);
      await pumpUntil(() => _sentOfKind(first, 'Subscribe').isNotEmpty);

      container.invalidate(liveConnectionProvider);
      await container.read(liveConnectionProvider.future);
      // The server sends the room list again on every new connection.
      second.emit(rooms);
      await pumpUntil(() => _sentOfKind(second, 'Subscribe').isNotEmpty);

      expect(_sentOfKind(second, 'Subscribe'), hasLength(1));
      expect(
        identical(container.read(roomMessageRouterProvider), router),
        isTrue,
        reason: 'one router follows the sockets, so there is never a gap',
      );
    },
  );

  test('a room list still loading when the socket changes sends nothing on the '
      'new socket', () async {
    final me = await deriveIdentity(seedA);
    final peer = await deriveIdentity(seedB);
    final first = _FakeConn();
    final second = _FakeConn();
    final pending = [first, second];
    final db = await _ffiMessageDb();
    final dbGate = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        liveConnectionProvider.overrideWith((_) async => pending.removeAt(0)),
        currentIdentityProvider.overrideWith((_) async => me),
        messageDbProvider.overrideWith((_) async {
          await dbGate.future;
          return db;
        }),
      ],
    );
    addTearDown(container.dispose);
    await container.read(liveConnectionProvider.future);
    container.read(roomMessageRouterProvider);
    final rooms = RoomsFrame(
      rooms: [
        RoomDetail(
          roomId: 'room1',
          name: '',
          members: [_member('court', me), _member('kaitlyn', peer)],
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ],
    );

    // The first socket's list is mid-load on the db when the socket changes.
    first.emit(rooms);
    await pumpUntil(() => container.read(inboxStateProvider).rooms.isNotEmpty);
    container.invalidate(liveConnectionProvider);
    await container.read(liveConnectionProvider.future);

    dbGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // That stale work must not subscribe on the new socket: a Subscribe from
    // an old account's list would go out on the next account's connection.
    expect(_sentOfKind(second, 'Subscribe'), isEmpty);

    second.emit(rooms);
    await pumpUntil(() => _sentOfKind(second, 'Subscribe').isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(_sentOfKind(second, 'Subscribe'), hasLength(1));
  });

  test(
    'a Subscribe already on its way when the socket changes is dropped',
    () async {
      final me = await deriveIdentity(seedA);
      final peer = await deriveIdentity(seedB);
      final first = _FakeConn();
      final second = _FakeConn();
      final pending = [first, second];
      final raw = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: MessageDb.schemaVersion,
          onCreate: MessageDb.onCreate,
          onUpgrade: MessageDb.onUpgrade,
        ),
      );
      addTearDown(raw.close);
      final db = _GatedHighWaterMarkDb(raw);
      final container = ProviderContainer(
        overrides: [
          liveConnectionProvider.overrideWith((_) async => pending.removeAt(0)),
          currentIdentityProvider.overrideWith((_) async => me),
          messageDbProvider.overrideWith((_) async => db),
        ],
      );
      addTearDown(container.dispose);
      await container.read(liveConnectionProvider.future);
      container.read(roomMessageRouterProvider);

      // Past hydrate and into _subscribe, on its last await before the send.
      first.emit(
        RoomsFrame(
          rooms: [
            RoomDetail(
              roomId: 'room1',
              name: '',
              members: [_member('court', me), _member('kaitlyn', peer)],
              createdAt: DateTime.utc(2026, 6, 10),
            ),
          ],
        ),
      );
      await db.entered.future;

      container.invalidate(liveConnectionProvider);
      await container.read(liveConnectionProvider.future);
      db.gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(_sentOfKind(second, 'Subscribe'), isEmpty);
    },
  );

  test(
    'a failed save of read receipts is contained, and the rows still flip',
    () async {
      final conn = _FakeConn();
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
      final failing = _FailingMarkReadDb(raw);
      final container = await _container(
        conn: conn,
        me: await deriveIdentity(seedA),
        messageDb: failing,
      );
      container.read(roomMessageRouterProvider);
      container
          .read(messageStoreProvider('room1').notifier)
          .add(
            Msg(
              id: '01A',
              from: 'court',
              to: 'room1',
              body: 'hi',
              ts: DateTime.utc(2026, 11, 4),
            ),
          );

      // Uncaught, this fails the test through the zone.
      conn.emit(
        const ReadFrame(
          roomId: 'room1',
          messageIds: ['01A'],
          reader: 'kaitlyn',
        ),
      );
      await pumpUntil(() => failing.attempts > 0);
      await Future<void>.delayed(Duration.zero);

      expect(
        container.read(messageStoreProvider('room1')).single.sendStatus,
        SendStatus.read,
      );
    },
  );

  test(
    'an error naming a send marks that message failed, and no other',
    () async {
      final conn = _FakeConn();
      final outbox = MemoryOutboxStore();
      final container = await _container(
        conn: conn,
        me: await deriveIdentity(seedA),
        outbox: outbox,
      );
      container.read(roomMessageRouterProvider);
      final msgs = container.read(messageStoreProvider('room1').notifier);
      for (final id in ['cli-1', 'cli-2']) {
        await outbox.enqueue(
          clientMsgId: id,
          roomId: 'room1',
          bodies: {'k': 'ct'},
        );
        msgs.add(
          Msg(
            id: id,
            from: 'court',
            to: 'room1',
            body: 'hi',
            ts: DateTime.utc(2027, 1, 1),
            clientMsgId: id,
            sendStatus: SendStatus.sending,
          ),
        );
      }
      SendStatus statusOf(String id) => container
          .read(messageStoreProvider('room1'))
          .singleWhere((m) => m.id == id)
          .sendStatus;

      conn.emit(const RoomErrorFrame(code: 'RateLimited', message: ''));
      conn.emit(
        const RoomErrorFrame(
          code: 'Internal',
          message: '',
          clientMsgId: 'cli-2',
        ),
      );
      await pumpUntil(() => statusOf('cli-2') == SendStatus.failed);

      expect(statusOf('cli-1'), SendStatus.sending);
      // Still there, so "tap to retry" has something to send.
      expect(await outbox.lookup('cli-2'), isNotNull);
    },
  );

  group('a ReadMarker from the server', () {
    final read = DateTime.utc(2026, 11, 1, 12);

    Future<(ProviderContainer, _FakeConn)> setUpRouter() async {
      final tmp = Directory.systemTemp.createTempSync('router_read_marker');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final conn = _FakeConn();
      final container = await _container(
        conn: conn,
        me: await deriveIdentity(seedA),
        overrides: [
          readStateStoreProvider.overrideWithValue(
            ReadStateStore(homeDirectory: tmp),
          ),
        ],
      );
      container.read(roomMessageRouterProvider);
      return (container, conn);
    }

    test('restores a lost local marker without sending a MarkRead', () async {
      final (container, conn) = await setUpRouter();
      conn.emit(ReadMarkerFrame(roomId: 'room1', readUpTo: read));
      await pumpUntil(() => container.read(readStateProvider)['room1'] != null);

      expect(container.read(readStateProvider)['room1'], read);
      // Telling the server what it just told us would flip nothing, and a real
      // MarkRead here could claim messages the user hasn't seen.
      expect(_sentOfKind(conn, 'MarkRead'), isEmpty);
    });

    test('cannot move a newer local marker backwards', () async {
      final (container, conn) = await setUpRouter();
      final newer = read.add(const Duration(days: 3));
      container.read(readStateProvider.notifier).markRead('room1', at: newer);

      conn.emit(ReadMarkerFrame(roomId: 'room1', readUpTo: read));
      // A second frame for another room proves the first was already handled.
      conn.emit(ReadMarkerFrame(roomId: 'room2', readUpTo: read));
      await pumpUntil(() => container.read(readStateProvider)['room2'] != null);

      expect(container.read(readStateProvider)['room1'], newer);
    });
  });

  group('stop (sign-out)', () {
    late DerivedIdentity me;
    late DerivedIdentity peer;
    setUp(() async {
      me = await deriveIdentity(seedA);
      peer = await deriveIdentity(seedB);
    });

    Future<MessageFrame> message(String id) async {
      final key = await deriveRoomKey(
        me: peer,
        peerX25519Pub: me.x25519PublicKey,
        roomId: 'room1',
      );
      return MessageFrame(
        id: id,
        roomId: 'room1',
        from: 'kaitlyn',
        ts: DateTime.utc(2026, 6, 10),
        body: await encryptOutgoing(key, 'for your eyes only'),
        replayed: false,
      );
    }

    void pair(ProviderContainer c) =>
        c.read(inboxStateProvider.notifier).setRooms([
          Room(
            roomId: 'room1',
            name: '',
            members: [_member('court', me), _member('kaitlyn', peer)],
            createdAt: DateTime.utc(2026, 6, 10),
          ),
        ]);

    test('waits for a message being saved, and saves none after', () async {
      final conn = _FakeConn();
      final db = _GatedUpsertDb(await _ffiDb());
      final c = await _container(conn: conn, me: me, messageDb: db);
      pair(c);
      final router = c.read(roomMessageRouterProvider);
      final late = await message('m2');
      conn.emit(await message('m1'));
      await db.entered.future;

      var stopped = false;
      final stop = router.stop().then((_) => stopped = true);
      await pumpEventQueue();
      expect(stopped, isFalse, reason: 'm1 would land after the wipe');

      db.gate.complete();
      await stop;
      await db.clear();
      conn.emit(late);
      await pumpEventQueue();
      expect(await db.messagesFor('room1'), isEmpty);
    });

    test('a message still being decrypted is not saved', () async {
      final conn = _FakeConn();
      final db = await _ffiMessageDb();
      final identity = Completer<DerivedIdentity>();
      final c = await _container(
        conn: conn,
        me: me,
        messageDb: db,
        overrides: [
          roomKeyCacheProvider.overrideWithValue(_GatedKeys(identity.future)),
        ],
      );
      pair(c);
      final router = c.read(roomMessageRouterProvider);
      conn.emit(await message('m1'));
      await pumpEventQueue();

      final stop = router.stop();
      identity.complete(me);
      await stop;
      expect(await db.messagesFor('room1'), isEmpty);
      expect(c.read(messageStoreProvider('room1')), isEmpty);
    });

    test('once started again it follows the next connection, never the one '
        'it was stopped on', () async {
      final old = _FakeConn();
      final db = await _ffiMessageDb();
      final c = await _container(conn: old, me: me, messageDb: db);
      pair(c);
      final router = c.read(roomMessageRouterProvider);
      await router.stop();

      // A reconnect while signing out still belongs to the old account.
      final reconnect = _FakeConn();
      router.attach(reconnect);
      router.start();
      // Providers go on carrying the old socket until the next one is up.
      router.attach(reconnect);
      reconnect.emit(await message('m1'));
      await pumpEventQueue();
      expect(await db.messagesFor('room1'), isEmpty);

      final next = _FakeConn();
      router.attach(next);
      next.emit(await message('m2'));
      await dbSettledAt(db, 'room1', 'm2');
      expect((await db.messagesFor('room1')).single.id, 'm2');
    });

    test('a router made in the middle of a sign-out saves nothing until the '
        'sign-out is over', () async {
      final conn = _FakeConn();
      final db = await _ffiMessageDb();
      final c = await _container(conn: conn, me: me, messageDb: db);
      pair(c);
      c.read(signingOutProvider.notifier).state = true;
      final router = c.read(roomMessageRouterProvider);
      conn.emit(await message('m1'));
      await pumpEventQueue();
      expect(await db.messagesFor('room1'), isEmpty);

      c.read(signingOutProvider.notifier).state = false;
      await pumpEventQueue();
      final next = _FakeConn();
      router.attach(next);
      next.emit(await message('m2'));
      await dbSettledAt(db, 'room1', 'm2');
      expect((await db.messagesFor('room1')).single.id, 'm2');
    });
  });
}
