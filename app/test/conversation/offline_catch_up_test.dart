import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/media_upload.dart';
import 'package:littlelove/conversation/message_content.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/room_message_router.dart';
import 'package:littlelove/conversation/typing_state.dart';
import 'package:littlelove/crypto/ecdh.dart';
import 'package:littlelove/identity/current_identity.dart';
import 'package:littlelove/identity/keypair.dart';
import 'package:littlelove/inbox/active_room_provider.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/read_report.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/outbox/outbox_store.dart';
import 'package:littlelove/pairing/encryption.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:littlelove/wire/message.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../outbox/memory_outbox_store.dart';

const _room = 'room1';

const _photo = AttachmentDescriptor(
  blobKey: 'b',
  contentKeyB64: 'k',
  nonceB64: 'n',
  mime: 'image/jpeg',
  filename: 'a.jpg',
  size: 1,
  width: 1,
  height: 1,
  durationMs: null,
  thumbB64: '',
);

class _FakeConn implements LiveConnection {
  final _ctl = StreamController<RoomServerFrame>.broadcast();
  final List<Map<String, Object?>> sent = [];

  @override
  Stream<RoomServerFrame> get incoming => _ctl.stream;
  @override
  void send(Object payload) => sent.add(payload as Map<String, Object?>);
  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() async => _ctl.close();

  void emit(RoomServerFrame f) => _ctl.add(f);

  List<Map<String, Object?>> get subscribes => [
    for (final m in sent)
      if (m['kind'] == 'Subscribe') m,
  ];
}

/// A real db that refuses to save, or holds, the ids it is told to.
class _ShakyDb extends SqliteMessageDb {
  _ShakyDb(super.db);

  final failing = <String>{};
  final held = <String, Completer<void>>{};
  final saves = <String>[];
  final heldMarks = <String, Completer<void>>{};
  final marking = <String>[];
  bool uploadsFail = false;

  @override
  Future<void> advanceHighWaterMark(String roomId, String id) async {
    marking.add(id);
    await heldMarks[id]?.future;
    return super.advanceHighWaterMark(roomId, id);
  }

  @override
  Future<bool> removeUpload(String clientMsgId) async {
    if (uploadsFail) throw StateError('disk full');
    return super.removeUpload(clientMsgId);
  }

  @override
  Future<void> upsert(Msg msg, {required String roomId}) async {
    saves.add(msg.id);
    await held[msg.id]?.future;
    if (failing.contains(msg.id)) throw StateError('disk full');
    return super.upsert(msg, roomId: roomId);
  }
}

void main() {
  late DerivedIdentity court;
  late DerivedIdentity kaitlyn;
  late Uint8List key;
  late Uint8List myKey;
  late _ShakyDb db;
  late RoomMessageRouter router;
  late MemoryOutboxStore outbox;
  final failures = <Object>[];

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    court = await deriveIdentity(
      Uint8List.fromList(List<int>.generate(16, (i) => i + 1)),
    );
    kaitlyn = await deriveIdentity(
      Uint8List.fromList(List<int>.generate(16, (i) => i + 101)),
    );
    key = await deriveRoomKey(
      me: kaitlyn,
      peerX25519Pub: court.x25519PublicKey,
      roomId: _room,
    );
    // My own copy of a message is encrypted to myself.
    myKey = await deriveRoomKey(
      me: court,
      peerX25519Pub: court.x25519PublicKey,
      roomId: _room,
    );
    final raw = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: MessageDb.schemaVersion,
        onCreate: MessageDb.onCreate,
      ),
    );
    addTearDown(raw.close);
    db = _ShakyDb(raw);
    failures.clear();
    outbox = MemoryOutboxStore();
  });
  tearDown(() => expect(failures, isEmpty));

  Member member(String name, DerivedIdentity id) => Member(
    username: name,
    ed25519PubBase64: base64.encode(id.ed25519PublicKey),
    x25519PubBase64: base64.encode(id.x25519PublicKey),
  );

  RoomsFrame rooms() => RoomsFrame(
    rooms: [
      RoomDetail(
        roomId: _room,
        name: '',
        members: [member('court', court), member('kaitlyn', kaitlyn)],
        createdAt: DateTime.utc(2026, 6, 10),
      ),
    ],
  );

  Future<MessageFrame> frame(
    String id,
    MessageContent content, {
    bool replayed = true,
    String from = 'kaitlyn',
    String? clientMsgId,
  }) async => MessageFrame(
    id: id,
    roomId: _room,
    from: from,
    ts: DateTime.utc(2026, 6, 10, 12).add(Duration(seconds: id.codeUnitAt(2))),
    body: await encryptOutgoing(
      from == 'court' ? myKey : key,
      content.encode(),
    ),
    replayed: replayed,
    clientMsgId: clientMsgId,
  );

  /// One run of the app over the shared [db]: a new container is a relaunch.
  ProviderContainer launch() {
    final c = ProviderContainer(
      overrides: [
        // Each test attaches its own connections.
        liveConnectionProvider.overrideWith(
          (_) => Completer<LiveConnection>().future,
        ),
        currentIdentityProvider.overrideWith((_) async => court),
        messageDbProvider.overrideWith((_) async => db),
        outboxStoreProvider.overrideWith((_) async => outbox),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  Future<_FakeConn> connect(ProviderContainer c) async {
    final conn = _FakeConn();
    router = c.read(roomMessageRouterProvider);
    // A message that can't be saved fails its handler; the app reports it.
    runZonedGuarded(() => router.attach(conn), (e, _) => failures.add(e));
    conn.emit(rooms());
    for (var i = 0; i < 2000 && conn.subscribes.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    return conn;
  }

  /// Everything emitted so far is handled.
  Future<void> settle() async {
    await pumpEventQueue();
    await router.idle();
  }

  /// [id] is being saved, and held there. Release it with the result.
  Future<Completer<void>> hold(_FakeConn conn, String id) async {
    final gate = db.held[id] = Completer<void>();
    conn.emit(await frame(id, TextContent(id)));
    while (!db.saves.contains(id)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    return gate;
  }

  /// The id the next connection asks to catch up from.
  Future<Object?> nextAsksFrom(ProviderContainer c) async =>
      (await connect(c)).subscribes.single['since_message_id'];

  Future<List<String>> savedIds() async => [
    for (final m in await db.messagesFor(_room)) m.id,
  ];

  /// Caught up through 01B.
  Future<(ProviderContainer, _FakeConn)> caughtUp() async {
    final c = launch();
    final conn = await connect(c);
    conn.emit(await frame('01A', const TextContent('a')));
    conn.emit(await frame('01B', const TextContent('b')));
    await settle();
    return (c, conn);
  }

  group('what the app asks for after being offline', () {
    test('starts after the last message it caught up on', () async {
      final (c, _) = await caughtUp();
      expect(await nextAsksFrom(c), '01B');
    });

    test('a message arriving before the catch-up starts does not hide the '
        'ones missed', () async {
      await caughtUp();
      // Slow enough that the live message is saved before the Subscribe.
      final c = launch();
      final conn = _FakeConn();
      c.read(inboxStateProvider.notifier).setRooms([
        for (final r in rooms().rooms)
          Room(
            roomId: r.roomId,
            name: r.name,
            members: r.members,
            createdAt: r.createdAt,
          ),
      ]);
      router = c.read(roomMessageRouterProvider)..attach(conn);
      conn.emit(await frame('01Z', const TextContent('now'), replayed: false));
      await settle();
      expect(await savedIds(), ['01A', '01B', '01Z']);

      expect(await nextAsksFrom(c), '01B');
    });

    test('my own queued message going out first does not hide the ones '
        'missed', () async {
      final (c, conn) = await caughtUp();
      conn.emit(
        await frame(
          '01Z',
          const TextContent('mine'),
          replayed: false,
          from: 'court',
          clientMsgId: 'c1',
        ),
      );
      await settle();
      expect(await savedIds(), contains('01Z'));

      expect(await nextAsksFrom(c), '01B');
    });

    test('a catch-up cut short is picked up where it stopped', () async {
      final (c, conn) = await caughtUp();
      conn.emit(await frame('01C', const TextContent('c')));
      conn.emit(await frame('01Z', const TextContent('now'), replayed: false));
      await settle();
      // 01D to 01Y never arrived.
      expect(await nextAsksFrom(c), '01C');
    });

    test('a message that could not be saved is asked for again', () async {
      final (c, conn) = await caughtUp();
      db.failing.add('01C');
      conn.emit(await frame('01C', const TextContent('c')));
      conn.emit(await frame('01D', const TextContent('d')));
      await settle();
      expect(await savedIds(), ['01A', '01B', '01D']);
      expect(failures, hasLength(1));
      failures.clear();

      db.failing.clear();
      final next = await connect(c);
      expect(next.subscribes.single['since_message_id'], '01B');
      next.emit(await frame('01C', const TextContent('c')));
      next.emit(await frame('01D', const TextContent('d')));
      await settle();
      expect(await savedIds(), ['01A', '01B', '01C', '01D']);
      expect(await nextAsksFrom(c), '01D');
    });

    test('a message from someone not in the room yet is asked for '
        'again', () async {
      final (c, conn) = await caughtUp();
      conn.emit(await frame('01C', const TextContent('c'), from: 'stranger'));
      conn.emit(await frame('01D', const TextContent('d')));
      await settle();
      expect(await nextAsksFrom(c), '01B');
    });

    test('a later message does not count while an earlier one is still being '
        'saved', () async {
      final (_, conn) = await caughtUp();
      final gate = await hold(conn, '01C');
      conn.emit(await frame('01D', const TextContent('d')));
      await pumpEventQueue();
      expect(await db.highWaterMark(_room), '01B');

      gate.complete();
      await settle();
      expect(await db.highWaterMark(_room), '01D');
    });

    test('edits, reactions and unsends are caught up on too', () async {
      final (c, conn) = await caughtUp();
      conn.emit(
        await frame('01C', const EditContent(targetId: '01A', text: 'a2')),
      );
      await settle();
      expect(await db.highWaterMark(_room), '01C');
      conn.emit(
        await frame('01D', const ReactionContent(targetId: '01A', emoji: '❤️')),
      );
      await settle();
      expect(await db.highWaterMark(_room), '01D');
      conn.emit(await frame('01E', const DeleteContent(targetId: '01B')));
      await settle();
      expect(await nextAsksFrom(c), '01E');
    });
  });

  test('a message I deleted for me is caught up on, and stays gone', () async {
    final (c, conn) = await caughtUp();
    await db.deleteForMe('01C');
    conn.emit(await frame('01C', const TextContent('c')));
    await settle();
    expect(await savedIds(), ['01A', '01B']);
    expect(await nextAsksFrom(c), '01C');
  });

  test('a reaction right behind its message is saved', () async {
    final (_, conn) = await caughtUp();
    final message = await frame('01C', const TextContent('c'));
    final reaction = await frame(
      '01D',
      const ReactionContent(targetId: '01C', emoji: '❤️'),
    );
    conn.emit(message);
    conn.emit(reaction);
    await settle();
    final saved = (await db.messagesFor(_room)).last;
    expect(saved.id, '01C');
    expect(saved.reactions, {'kaitlyn': '❤️'});
  });

  group('catching up after a relaunch never shows an older version of', () {
    /// Everything [select] says about the room while [replay] comes in.
    Future<Set<T>> seen<T>(
      List<MessageFrame> replay,
      T Function(List<Msg>) select,
    ) async {
      final c = launch();
      final conn = await connect(c);
      final values = {select(c.read(messageStoreProvider(_room)))};
      c.listen(
        messageStoreProvider(_room),
        (_, next) => values.add(select(next)),
      );
      replay.forEach(conn.emit);
      await settle();
      return values;
    }

    /// [changes] come in live, then again after a relaunch.
    Future<List<MessageFrame>> live(Map<String, MessageContent> changes) async {
      final (_, conn) = await caughtUp();
      for (final e in changes.entries) {
        conn.emit(await frame(e.key, e.value, replayed: false));
      }
      await settle();
      return [for (final e in changes.entries) await frame(e.key, e.value)];
    }

    test('an edited message', () async {
      final again = await live({
        '01C': const TextContent('teh'),
        '01D': const EditContent(targetId: '01C', text: 'the'),
        '01E': const EditContent(targetId: '01C', text: 'the one'),
      });
      expect(await seen(again, (m) => m.last.body), {'the one'});
      expect((await db.messagesFor(_room)).last.body, 'the one');
    });

    test('a reaction', () async {
      final again = await live({
        '01C': const ReactionContent(targetId: '01A', emoji: '❤️'),
        '01D': const ReactionContent(targetId: '01A', emoji: '😂'),
        '01E': const ReactionContent(targetId: '01A', emoji: ''),
      });
      expect(await seen(again, (m) => '${m.first.reactions}'), {'{}'});
      expect((await db.messagesFor(_room)).first.reactions, isEmpty);
    });

    test('an unsent message', () async {
      final again = await live({
        '01C': const TextContent('oops'),
        '01D': const DeleteContent(targetId: '01C'),
      });
      expect(await seen(again, (m) => m.length), {2});
    });
  });

  test('messages missed while offline land in their place, before newer ones '
      'and not before one of mine still being sent', () async {
    final (c, conn) = await caughtUp();
    final store = c.read(messageStoreProvider(_room).notifier);
    store.add(
      Msg(
        id: 'c1',
        clientMsgId: 'c1',
        from: 'court',
        to: _room,
        body: 'sending',
        ts: DateTime.utc(2030),
        sendStatus: SendStatus.sending,
      ),
    );
    conn.emit(await frame('01Z', const TextContent('now'), replayed: false));
    conn.emit(await frame('01D', const TextContent('d')));
    await settle();
    expect(
      [for (final m in c.read(messageStoreProvider(_room))) m.id],
      ['01A', '01B', 'c1', '01D', '01Z'],
    );
  });

  test(
    'an edit by someone else does not make the author\'s look old',
    () async {
      final (c, conn) = await caughtUp();
      final store = c.read(messageStoreProvider(_room).notifier);
      store.applyEdit('01Q', requestedBy: 'court', text: 'x', changeId: '01Z');
      await db.applyEdit(
        '01Q',
        requestedBy: 'court',
        text: 'x',
        changeId: '01Z',
      );
      conn.emit(
        await frame('01R', const EditContent(targetId: '01Q', text: 'fixed')),
      );
      conn.emit(await frame('01Q', const TextContent('q'), replayed: false));
      await settle();
      expect(c.read(messageStoreProvider(_room)).last.body, 'fixed');
      expect((await db.messagesFor(_room)).last.body, 'fixed');
    },
  );

  group('while catching up', () {
    test('a message of mine the server has is not sent again', () async {
      final (c, conn) = await caughtUp();
      await outbox.enqueue(
        clientMsgId: 'c1',
        roomId: _room,
        bodies: const {'court': 'x'},
      );
      // Left behind if the app died right after queueing a photo.
      await db.addUpload(
        MediaUpload(
          clientMsgId: 'c1',
          roomId: _room,
          createdAt: DateTime.utc(2026),
          items: const [_photo],
        ),
      );
      c
          .read(messageStoreProvider(_room).notifier)
          .add(
            Msg(
              id: 'c1',
              clientMsgId: 'c1',
              from: 'court',
              to: _room,
              body: 'hi',
              ts: DateTime.utc(2030),
              sendStatus: SendStatus.sending,
            ),
          );
      final gate = await hold(conn, '01C');
      conn.emit(
        await frame(
          '01Z',
          const TextContent('hi'),
          replayed: false,
          from: 'court',
          clientMsgId: 'c1',
        ),
      );
      await pumpEventQueue();

      expect(await outbox.pending(), isEmpty);
      expect(await db.uploads(), isEmpty);
      // Not "sent" yet: that offers Unsend and Edit, which need its server id.
      final mine = c
          .read(messageStoreProvider(_room))
          .singleWhere((m) => m.clientMsgId == 'c1');
      expect(mine.sendStatus, SendStatus.sending);
      gate.complete();
      await settle();
    });

    test('nor if its leftover upload cannot be removed', () async {
      final (_, conn) = await caughtUp();
      await outbox.enqueue(
        clientMsgId: 'c1',
        roomId: _room,
        bodies: const {'court': 'x'},
      );
      db.uploadsFail = true;
      conn.emit(
        await frame(
          '01Z',
          const TextContent('hi'),
          replayed: false,
          from: 'court',
          clientMsgId: 'c1',
        ),
      );
      await settle();
      expect(await outbox.pending(), isEmpty);
      expect(failures, isNotEmpty);
      failures.clear();
    });

    test('a message not on screen yet is not reported read', () async {
      final (c, conn) = await caughtUp();
      c.read(activeRoomProvider.notifier).state = _room;
      final gate = await hold(conn, '01D');
      conn.emit(await frame('01E', const TextContent('e')));
      conn.emit(const UnreadFrame(roomId: _room, count: 2));
      await pumpEventQueue();
      expect(c.read(readReportProvider)[_room], isNot('01E'));
      gate.complete();
      await settle();
    });

    test('a replayed message leaves the typing bubble alone', () async {
      final (c, conn) = await caughtUp();
      c.read(typingProvider(_room).notifier).setTyping(true);
      conn.emit(await frame('01C', const TextContent('c')));
      await settle();
      expect(c.read(typingProvider(_room)), isTrue);
      c.read(typingProvider(_room).notifier).setTyping(false);
    });

    test('a send I cancelled stays gone', () async {
      final (c, conn) = await caughtUp();
      final store = c.read(messageStoreProvider(_room).notifier);
      store.remove('c1');
      conn.emit(
        await frame(
          '01Z',
          const TextContent('oops'),
          replayed: false,
          from: 'court',
          clientMsgId: 'c1',
        ),
      );
      conn.emit(await frame('01Z', const TextContent('oops'), from: 'court'));
      await settle();
      expect(
        [for (final m in c.read(messageStoreProvider(_room))) m.id],
        ['01A', '01B'],
      );
    });

    test('what is already caught up on is not handled again', () async {
      final (_, conn) = await caughtUp();
      db.saves.clear();
      conn.emit(await frame('01A', const TextContent('a')));
      conn.emit(await frame('01C', const TextContent('c')));
      await settle();
      expect(db.saves, ['01C']);
    });

    test('a sign-out that stops halfway loses nothing', () async {
      final (c, conn) = await caughtUp();
      final gate = await hold(conn, '01C');
      conn.emit(await frame('01D', const TextContent('d')));
      await pumpEventQueue();
      final stop = router.stop();
      gate.complete();
      await stop;
      router.start();
      expect(await nextAsksFrom(c), '01C');
    });
  });

  group('everything is fetched again after', () {
    Future<void> fetchAll(ProviderContainer c) async {
      final conn = await connect(c);
      expect(conn.subscribes.single['since_message_id'], isNull);
      conn.emit(await frame('01A', const TextContent('a')));
      conn.emit(await frame('01B', const TextContent('b')));
      await settle();
      expect(await savedIds(), ['01A', '01B']);
    }

    test('signing out', () async {
      final (c, _) = await caughtUp();
      await router.stop();
      await db.clear();
      router.start();
      await fetchAll(c);
    });

    RoomsFrame withoutTheRoom() => RoomsFrame(
      rooms: [
        RoomDetail(
          roomId: 'other',
          name: '',
          members: rooms().rooms.single.members,
          createdAt: DateTime.utc(2026, 6, 10),
        ),
      ],
    );

    test('the room was missing from the list while a message was being '
        'saved', () async {
      final (c, conn) = await caughtUp();
      final gate = db.heldMarks['01C'] = Completer<void>();
      conn.emit(await frame('01C', const TextContent('c')));
      while (!db.marking.contains('01C')) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      conn.emit(withoutTheRoom());
      // Proving absence: a bounded wait for a wipe that should not come yet.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      gate.complete();
      await settle();
      expect(await savedIds(), isEmpty);
      await fetchAll(c);
    });

    test('the room was missing from the list once', () async {
      final (c, conn) = await caughtUp();
      conn.emit(withoutTheRoom());
      await settle();
      expect(await savedIds(), isEmpty);
      await fetchAll(c);
    });
  });

  group('an edit that came in before its message', () {
    test('shows after a relaunch in between', () async {
      final (_, conn) = await caughtUp();
      const edit = EditContent(targetId: '01C', text: 'new');
      conn.emit(await frame('01D', edit, replayed: false));
      await settle();

      final c = launch();
      final next = await connect(c);
      next.emit(await frame('01C', const TextContent('old')));
      next.emit(await frame('01D', edit));
      await settle();
      expect(c.read(messageStoreProvider(_room)).last.body, 'new');
      expect((await db.messagesFor(_room)).last.body, 'new');
    });

    test('is not pushed out by someone else\'s', () async {
      final (c, conn) = await caughtUp();
      conn.emit(
        await frame(
          '01D',
          const EditContent(targetId: '01C', text: 'hers'),
          replayed: false,
        ),
      );
      conn.emit(
        await frame(
          '01E',
          const EditContent(targetId: '01C', text: 'forged'),
          replayed: false,
          from: 'court',
        ),
      );
      conn.emit(await frame('01C', const TextContent('old')));
      await settle();
      expect(c.read(messageStoreProvider(_room)).last.body, 'hers');
      expect((await db.messagesFor(_room)).last.body, 'hers');
    });
  });

  test(
    'a catch-up cut off after an older change keeps the newer one',
    () async {
      final (_, conn) = await caughtUp();
      const older = EditContent(targetId: '01A', text: 'older');
      const liked = ReactionContent(targetId: '01A', emoji: '❤️');
      conn.emit(await frame('01C', older, replayed: false));
      conn.emit(await frame('01D', liked, replayed: false));
      conn.emit(
        await frame(
          '01E',
          const EditContent(targetId: '01A', text: 'newer'),
          replayed: false,
        ),
      );
      conn.emit(
        await frame(
          '01F',
          const ReactionContent(targetId: '01A', emoji: '😂'),
          replayed: false,
        ),
      );
      await settle();

      final next = await connect(launch());
      next.emit(await frame('01C', older));
      next.emit(await frame('01D', liked));
      await settle();
      final saved = (await db.messagesFor(_room)).first;
      expect(saved.body, 'newer');
      expect(saved.reactions, {'kaitlyn': '😂'});
    },
  );

  test('a change missing from the rows loaded at launch applies when it comes '
      'again', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final store = c.read(messageStoreProvider(_room).notifier);
    final row = Msg(
      id: '01A',
      from: 'kaitlyn',
      to: _room,
      body: 'old',
      ts: DateTime.utc(2026),
    );
    void edit() => store.applyEdit(
      '01A',
      requestedBy: 'kaitlyn',
      text: 'new',
      changeId: '01B',
    );
    store.add(row);
    edit();
    // Loaded before the edit was saved.
    store.seedChanges(const {});
    store.setAll([row]);
    edit();
    expect(c.read(messageStoreProvider(_room)).single.body, 'new');
  });

  test('updating from a build that lost messages fetches everything '
      'once', () async {
    final raw = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: MessageDb.schemaVersion,
        onCreate: MessageDb.onCreate,
        singleInstance: false,
      ),
    );
    addTearDown(raw.close);
    await raw.execute('DROP TABLE applied_changes');
    db = _ShakyDb(raw);
    await db.advanceHighWaterMark(_room, '01Z');

    await MessageDb.onUpgrade(raw, 10, MessageDb.schemaVersion);

    expect(await nextAsksFrom(launch()), isNull);
    expect(await db.appliedChanges(), isEmpty);
  });

  test('a wipe and a deleted channel forget the applied changes', () async {
    await caughtUp();
    await db.applyReaction('01A', 'court', '❤️', changeId: '01C');
    expect(await db.appliedChanges(), hasLength(1));
    await db.purgeRoom(_room);
    expect(await db.appliedChanges(), isEmpty);

    await db.upsert(
      Msg(
        id: '01A',
        from: 'court',
        to: _room,
        body: 'a',
        ts: DateTime.utc(2026),
      ),
      roomId: _room,
    );
    await db.applyEdit('01A', requestedBy: 'court', text: 'x', changeId: '01C');
    expect(await db.appliedChanges(), hasLength(1));
    await db.clear();
    expect(await db.appliedChanges(), isEmpty);
  });
}
