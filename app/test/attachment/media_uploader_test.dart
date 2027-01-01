import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/attachment_download.dart';
import 'package:littlelove/attachment/file_crypto.dart';
import 'package:littlelove/attachment/media_uploader.dart';
import 'package:littlelove/attachment/staged_attachment.dart';
import 'package:littlelove/audio/message_feedback.dart';
import 'package:littlelove/conversation/message_content.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/reply_ref.dart';
import 'package:littlelove/crypto/ecdh.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/current_identity.dart';
import 'package:littlelove/identity/keypair.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/outbox/outbox_store.dart';
import 'package:littlelove/pairing/encryption.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:littlelove/wire/message.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../outbox/memory_outbox_store.dart';

class _PathProvider extends PathProviderPlatform {
  _PathProvider(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

class _Feedback implements MessageFeedback {
  int sentCount = 0;
  @override
  void sent() => sentCount++;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The server and the bucket: grants every upload and keeps what is put.
class _Bucket implements LiveConnection {
  final _frames = StreamController<RoomServerFrame>.broadcast();
  final blobs = <String, Uint8List>{};
  var puts = 0;
  var _next = 0;

  /// Refuses every upload request with this code.
  String? refusal;

  /// False leaves every upload request unanswered.
  var grants = true;

  /// Answers the nth PUT (from 1) with a status, an error, or null to store it.
  FutureOr<int?> Function(int n)? onPut;

  @override
  Stream<RoomServerFrame> get incoming => _frames.stream;
  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() async => _frames.close();

  @override
  void send(Object payload) {
    final f = payload as Map<String, Object?>;
    if (f['kind'] != 'RequestUpload' || !grants) return;
    if (refusal case final code?) {
      scheduleMicrotask(
        () => _frames.add(
          RoomErrorFrame(
            code: code,
            message: '',
            requestId: f['request_id'] as String,
          ),
        ),
      );
      return;
    }
    final key = 'BLOB${_next++}';
    scheduleMicrotask(
      () => _frames.add(
        UploadGrantedFrame(
          requestId: f['request_id'] as String,
          blobKey: key,
          url: 'https://bucket.test/$key',
          expiresAt: DateTime.utc(2030),
        ),
      ),
    );
  }

  http.Client client() => MockClient.streaming((req, body) async {
    final bytes = await body.toBytes();
    final status = await onPut?.call(++puts) ?? 200;
    if (status == 200) blobs[req.url.pathSegments.last] = bytes;
    return http.StreamedResponse(const Stream.empty(), status);
  });
}

Uint8List _jpeg(int shade, {int width = 64, int height = 48}) => img.encodeJpg(
  img.fill(
    img.Image(width: width, height: height),
    color: img.ColorRgb8(shade, 80, 120),
  ),
);

StagedAttachment _pick(int shade) => StagedAttachment(
  bytes: _jpeg(shade),
  filename: 'IMG_$shade.jpg',
  mime: 'image/jpeg',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late DerivedIdentity me;
  late Room room;
  late Directory dir;
  late MessageDb db;
  late MemoryOutboxStore outbox;
  late _Bucket bucket;
  late _Feedback feedback;

  setUp(() async {
    me = await deriveIdentity(Uint8List.fromList(List.filled(16, 1)));
    final peer = await deriveIdentity(Uint8List.fromList(List.filled(16, 2)));
    Member member(String name, DerivedIdentity id) => Member(
      username: name,
      ed25519PubBase64: base64.encode(id.ed25519PublicKey),
      x25519PubBase64: base64.encode(id.x25519PublicKey),
    );
    room = Room(
      roomId: 'room1',
      name: '',
      members: [member('court', me), member('kaitlyn', peer)],
      createdAt: DateTime.utc(2027),
    );
    dir = Directory.systemTemp.createTempSync('media_uploader');
    final saved = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _PathProvider(dir.path);
    final raw = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: MessageDb.schemaVersion,
        onCreate: MessageDb.onCreate,
        singleInstance: false,
      ),
    );
    db = MessageDb.test(raw);
    outbox = MemoryOutboxStore();
    bucket = _Bucket();
    feedback = _Feedback();
    addTearDown(() async {
      PathProviderPlatform.instance = saved;
      await raw.close();
      dir.deleteSync(recursive: true);
    });
  });

  /// One run of the app: same disk, fresh memory.
  Future<ProviderContainer> launch() async {
    final c = ProviderContainer(
      overrides: [
        liveConnectionProvider.overrideWith((_) async => bucket),
        currentIdentityProvider.overrideWith((_) async => me),
        accountProvider.overrideWith(
          (_) async => LocalAccount(
            username: 'court',
            ed25519PubBase64: '',
            x25519PubBase64: '',
            createdAt: DateTime.utc(2027),
          ),
        ),
        messageDbProvider.overrideWith((_) async => db),
        outboxStoreProvider.overrideWith((_) async => outbox),
        messageFeedbackProvider.overrideWithValue(feedback),
        uploadHttpClientProvider.overrideWithValue(bucket.client),
      ],
    );
    addTearDown(c.dispose);
    await c.read(liveConnectionProvider.future);
    c.read(inboxStateProvider.notifier).setRooms([room]);
    return c;
  }

  List<Msg> shown(ProviderContainer c) => c.read(messageStoreProvider('room1'));

  Future<MessageContent> queued(int i) async {
    final row = (await outbox.pending())[i];
    final self = base64.encode(me.x25519PublicKey);
    final key = await deriveRoomKey(
      me: me,
      peerX25519Pub: me.x25519PublicKey,
      roomId: 'room1',
    );
    return MessageContent.decode(await decryptIncoming(key, row.bodies[self]!));
  }

  Future<Uint8List> open(String blob, String key, String nonce) =>
      decryptFileBytes(
        key: base64.decode(key),
        nonce: base64.decode(nonce),
        ciphertext: bucket.blobs[blob]!,
      );

  test('a group shows at once, before anything has uploaded', () async {
    final gate = Completer<int?>();
    bucket.onPut = (_) => gate.future;
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1), _pick(2)], caption: 'hi');
    final m = shown(c).single;
    expect(m.sendStatus, SendStatus.sending);
    expect(m.body, 'hi');
    expect(m.album, hasLength(2));
    expect((m.album.first.width, m.album.first.height), (64, 48));
    for (final d in m.album) {
      expect(d.isLocal, isTrue);
      expect(await (await cachedMediaFile(d)).exists(), isTrue);
    }
    expect(feedback.sentCount, 1);
    expect(await outbox.pending(), isEmpty);
    gate.complete(null);
    await up.idle;
  });

  test('a group goes out as one message, and every file opens', () async {
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    const quote = ReplyRef(id: 'q', author: 'kaitlyn', kind: 'text');
    await up.send(
      roomId: 'room1',
      items: [_pick(1), _pick(2), _pick(3)],
      caption: 'the lake',
      replyTo: quote,
    );
    await up.idle;
    expect(await outbox.pending(), hasLength(1));
    final sent = await queued(0) as PhotosContent;
    expect(sent.caption, 'the lake');
    expect(sent.replyTo!.id, 'q');
    for (final (i, d) in sent.items.indexed) {
      expect(d.isLocal, isFalse);
      expect(await open(d.blobKey, d.contentKeyB64, d.nonceB64), _jpeg(i + 1));
      final p = d.preview!;
      expect(
        img.decodeJpg(await open(p.blobKey, p.keyB64, p.nonceB64)),
        isNotNull,
      );
      expect(await decodeThumb(d.thumbB64), isNotEmpty);
      // My own copy opens without a download.
      expect(await (await cachedMediaFile(d)).exists(), isTrue);
      expect(await (await cachedMediaFile(d.previewFile!)).exists(), isTrue);
    }
    // The bubble now has the real files, and nothing is left waiting.
    expect(shown(c).single.album.any((d) => d.isLocal), isFalse);
    expect(await db.uploads(), isEmpty);
    expect(
      dir.listSync(recursive: true).where((f) => f.path.contains('local-')),
      isEmpty,
    );
  });

  test('one photo on its own stays a file message', () async {
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1)]);
    await up.idle;
    final sent = await queued(0) as FileContent;
    expect(sent.descriptor.preview, isNotNull);
    expect(shown(c).single.album, isEmpty);
    expect(shown(c).single.attachment!.blobKey, sent.descriptor.blobKey);
  });

  test('more than fit one message become two: quote on the first, caption on '
      'the last', () async {
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(
      roomId: 'room1',
      items: [for (var i = 0; i < 22; i++) _pick(i)],
      caption: 'all of them',
      replyTo: const ReplyRef(id: 'q', author: 'kaitlyn', kind: 'text'),
    );
    await up.idle;
    final a = await queued(0) as PhotosContent;
    final b = await queued(1) as PhotosContent;
    expect((a.items.length, b.items.length), (20, 2));
    expect((a.caption, b.caption), (null, 'all of them'));
    expect((a.replyTo?.id, b.replyTo?.id), ('q', null));
  });

  test('a lost connection keeps the group sending, and only what is missing '
      'goes up again', () async {
    // Each photo is two files: the third PUT starts the second photo.
    bucket.onPut = (n) => n == 3 ? throw const SocketException('gone') : null;
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1), _pick(2)]);
    await up.idle;
    expect(shown(c).single.sendStatus, SendStatus.sending);
    expect(await outbox.pending(), isEmpty);
    expect(bucket.puts, 3);

    await up.kick();
    expect(bucket.puts, 5, reason: 'the first photo is not sent again');
    expect((await queued(0) as PhotosContent).items, hasLength(2));
  });

  test('closing the app mid-upload loses nothing', () async {
    bucket.onPut = (n) => n == 3 ? throw const SocketException('gone') : null;
    final first = await launch();
    final up = first.read(mediaUploaderProvider);
    await up.send(
      roomId: 'room1',
      items: [_pick(1), _pick(2)],
      caption: 'the lake',
    );
    await up.idle;
    first.dispose();

    final second = await launch();
    final again = second.read(mediaUploaderProvider);
    await again.restore();
    final m = shown(second).single;
    expect(m.body, 'the lake');
    expect(m.album, hasLength(2));
    await again.idle;
    expect((await queued(0) as PhotosContent).items, hasLength(2));
    expect(shown(second), hasLength(1));
  });

  test('closing the app right after queueing does not send it twice', () async {
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    bucket.onPut = (_) => throw const SocketException('gone');
    await up.send(roomId: 'room1', items: [_pick(1), _pick(2)]);
    await up.idle;
    final id = shown(c).single.id;
    await outbox.enqueue(clientMsgId: id, roomId: 'room1', bodies: {'a': 'b'});
    bucket
      ..onPut = null
      ..puts = 0;
    await up.kick();
    expect(bucket.puts, 0);
    expect((await outbox.pending()).single.bodies, {'a': 'b'});
    expect(await db.uploads(), isEmpty);
  });

  test('a refused photo fails after three tries, the rest still upload, and a '
      'retry sends only that one', () async {
    // The second photo's preview, every time.
    var second = 0;
    bucket.onPut = (n) => n >= 3 && second < 3 && ++second > 0 ? 500 : null;
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1), _pick(2), _pick(3)]);
    await up.idle;
    var m = shown(c).single;
    expect(m.sendStatus, SendStatus.failed);
    expect(m.album.map((d) => d.isLocal), [false, true, false]);
    expect(await outbox.pending(), isEmpty);
    await up.kick();
    expect(shown(c).single.sendStatus, SendStatus.failed);

    final before = bucket.puts;
    expect(await up.retry(m.id), isTrue);
    await up.idle;
    expect(bucket.puts - before, 2);
    m = shown(c).single;
    expect(m.sendStatus, SendStatus.sending);
    expect((await queued(0) as PhotosContent).items, hasLength(3));
    expect(await up.retry('not-an-upload'), isFalse);
  });

  test('an upload the server will never take fails, and does not hold up the '
      'next one', () async {
    bucket.refusal = 'BlobTooLarge';
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1)]);
    await up.idle.timeout(const Duration(seconds: 10));
    expect(shown(c).single.sendStatus, SendStatus.failed);

    bucket.refusal = null;
    await up.send(roomId: 'room1', items: [_pick(2)]);
    await up.idle;
    expect(await outbox.pending(), hasLength(1));
  });

  test('an upload turned away for now keeps sending and goes later', () async {
    bucket.refusal = 'RateLimited';
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1)]);
    await up.idle.timeout(const Duration(seconds: 10));
    expect(shown(c).single.sendStatus, SendStatus.sending);
    bucket.refusal = null;
    await up.kick();
    expect(await outbox.pending(), hasLength(1));
  });

  List<File> files() =>
      dir.listSync(recursive: true).whereType<File>().toList();

  test('deleting a group that has uploaded but not been confirmed removes its '
      'files too', () async {
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1), _pick(2)]);
    await up.idle;
    expect(files(), hasLength(4));
    final m = shown(c).single;
    await up.cancel(m.id, media: m.media);
    expect(files(), isEmpty);
  });

  test(
    'deleting a group just as the connection drops leaves no file',
    () async {
      late ProviderContainer c;
      late MediaUploader up;
      bucket.onPut = (_) async {
        await db.removeUpload(shown(c).single.id);
        throw const SocketException('gone');
      };
      c = await launch();
      up = c.read(mediaUploaderProvider);
      await up.send(roomId: 'room1', items: [_pick(1)]);
      await up.idle;
      expect(files(), isEmpty);
    },
  );

  test('deleting a group after some of it went up leaves no file when the '
      'connection then drops', () async {
    late ProviderContainer c;
    bucket.onPut = (_) async {
      // Everything of the first photo is up: its file has its final name.
      if (shown(c).single.album.first.isLocal) return null;
      await db.removeUpload(shown(c).single.id);
      throw const SocketException('gone');
    };
    c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1), _pick(2)]);
    await up.idle;
    expect(files(), isEmpty);
  });

  test(
    'deleting a photo just as its upload completes leaves no file',
    () async {
      final c = await launch();
      c.listen(messageStoreProvider('room1'), (_, messages) {
        final m = messages.singleOrNull;
        if (m?.attachment?.isLocal ?? true) return;
        unawaited(db.removeUpload(m!.id));
      });
      final up = c.read(mediaUploaderProvider);
      await up.send(roomId: 'room1', items: [_pick(1)]);
      await up.idle;
      expect(await outbox.pending(), isEmpty);
      expect(files(), isEmpty);
    },
  );

  test('a launch clears files no upload names any more, and keeps the '
      'rest', () async {
    bucket.onPut = (_) => throw const SocketException('gone');
    final first = await launch();
    final up = first.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1)]);
    await up.idle;
    first.dispose();
    final cache = await attachmentsCacheDir();
    for (final name in ['local-old.jpg', 'local-old-preview.jpg', 'B.jpg']) {
      File('${cache.path}/$name').writeAsStringSync('x');
    }
    final second = await launch();
    await second.read(mediaUploaderProvider).restore();
    await second.read(mediaUploaderProvider).idle;
    final names = {for (final f in files()) f.uri.pathSegments.last};
    expect(names.where((n) => n.startsWith('local-old')), isEmpty);
    expect(names, contains('B.jpg'));
    expect(
      names,
      hasLength(3),
      reason: 'B, and the waiting photo with its preview',
    );
  });

  test(
    'deleting a group while it uploads stops it and removes its files',
    () async {
      final gate = Completer<int?>();
      bucket.onPut = (_) => gate.future;
      final c = await launch();
      final up = c.read(mediaUploaderProvider);
      await up.send(roomId: 'room1', items: [_pick(1), _pick(2)]);
      await up.cancel(shown(c).single.id);
      gate.complete(null);
      await up.idle;
      expect(await outbox.pending(), isEmpty);
      expect(await db.uploads(), isEmpty);
      expect(dir.listSync(recursive: true).whereType<File>(), isEmpty);
    },
  );

  test(
    'after stopping for sign-out, a running upload writes nothing back',
    () async {
      final gate = Completer<int?>();
      bucket.onPut = (_) => gate.future;
      final c = await launch();
      final up = c.read(mediaUploaderProvider);
      await up.send(roomId: 'room1', items: [_pick(1)]);
      await up.stop();
      await db.clear();
      gate.complete(null);
      await up.idle;
      expect(await db.uploads(), isEmpty);
      expect(await outbox.pending(), isEmpty);
    },
  );

  test('stopping waits for photos still being copied in, so a wipe after it '
      'catches every file', () async {
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    final sending = up.send(
      roomId: 'room1',
      items: [for (var i = 0; i < 6; i++) _pick(i)],
    );
    await up.stop();
    await db.clear();
    final cache = await attachmentsCacheDir();
    if (await cache.exists()) await cache.delete(recursive: true);
    await sending;
    await up.idle;
    expect(await db.uploads(), isEmpty);
    expect(shown(c), isEmpty);
    expect(await cache.exists(), isFalse);
  });

  test('stopping does not wait for an answer from the server', () async {
    bucket.grants = false;
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    final asked = Completer<void>();
    c.listen(uploadProgressProvider, (_, next) {
      if (next.isNotEmpty && !asked.isCompleted) asked.complete();
    });
    await up.send(roomId: 'room1', items: [_pick(1)]);
    await asked.future;
    // The request itself gives up after 30 seconds.
    await up.stop().timeout(const Duration(seconds: 10));
  });

  test('a room with nothing but a waiting upload counts as having local data, '
      'so it is swept once the channel is gone', () async {
    bucket.onPut = (_) => throw const SocketException('gone');
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1)]);
    await up.idle;
    expect(await db.roomIds(), {'room1'});
    expect(await db.purgeRoom('room1'), hasLength(1));
    expect(await db.roomIds(), isEmpty);
  });

  test(
    "a file that isn't a picture is reported, and the rest still go",
    () async {
      final c = await launch();
      final up = c.read(mediaUploaderProvider);
      final result = await up.send(
        roomId: 'room1',
        items: [
          _pick(1),
          StagedAttachment(
            bytes: Uint8List.fromList(utf8.encode('not a picture')),
            filename: 'notes.jpg',
            mime: 'image/jpeg',
          ),
          _pick(2),
        ],
      );
      expect(result.unreadable, 1);
      expect(result.sent, 2);
      await up.idle;
      expect((await queued(0) as PhotosContent).items, hasLength(2));
    },
  );

  test('progress runs from nothing to all of a photo, then clears', () async {
    final c = await launch();
    final seen = <double>[];
    c.listen(uploadProgressProvider, (_, next) => seen.addAll(next.values));
    final up = c.read(mediaUploaderProvider);
    await up.send(roomId: 'room1', items: [_pick(1)]);
    await up.idle;
    expect(seen.first, 0);
    expect(seen.last, 1);
    expect(c.read(uploadProgressProvider), isEmpty);
  });

  test('a turned photo is sized the way it looks', () async {
    final photo = img.Image(width: 64, height: 48)
      ..exif.imageIfd.orientation = 6;
    final c = await launch();
    final up = c.read(mediaUploaderProvider);
    await up.send(
      roomId: 'room1',
      items: [
        StagedAttachment(
          bytes: img.encodeJpg(photo),
          filename: 'a.jpg',
          mime: 'image/jpeg',
        ),
      ],
    );
    final d = shown(c).single.attachment!;
    expect((d.width, d.height), (48, 64));
    await up.idle;
    final p = (await queued(0) as FileContent).descriptor.preview!;
    final preview = img.decodeJpg(await open(p.blobKey, p.keyB64, p.nonceB64))!;
    expect(preview.height, greaterThan(preview.width));
  });
}
