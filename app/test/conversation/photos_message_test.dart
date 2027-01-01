import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/thumbnail.dart';
import 'package:littlelove/conversation/message_content.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/reply_ref.dart';
import 'package:littlelove/conversation/shared_media_page.dart';
import 'package:littlelove/inbox/room_preview.dart';
import 'package:littlelove/pairing/encryption.dart';
import 'package:littlelove/wire/message.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The server's MAX_BODY_BYTES (server/src/ws.rs), spelled out.
const _serverLimit = 98304;

AttachmentDescriptor _photo(
  int i, {
  String mime = 'image/jpeg',
  String? thumb,
}) => AttachmentDescriptor(
  blobKey: 'blob-$i',
  contentKeyB64: base64.encode(Uint8List(32)),
  nonceB64: base64.encode(Uint8List(24)),
  mime: mime,
  filename: 'IMG_$i.jpg',
  size: 3000000,
  width: 4032,
  height: 3024,
  durationMs: null,
  thumbB64: thumb ?? 'thumb-$i',
  preview: EncryptedBlob(
    blobKey: 'preview-$i',
    keyB64: base64.encode(Uint8List(32)),
    nonceB64: base64.encode(Uint8List(24)),
  ),
);

Msg _group(int count, {String id = 'g1', String caption = ''}) => Msg(
  id: id,
  from: 'kaitlyn',
  to: 'room1',
  body: caption,
  ts: DateTime.utc(2027, 1, 1, 12),
  attachment: _photo(0),
  album: [for (var i = 0; i < count; i++) _photo(i)],
);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('the message', () {
    test('keeps every photo in order, with its preview, caption and quote', () {
      final sent = PhotosContent(
        [_photo(0), _photo(1), _photo(2)],
        caption: 'the lake',
        replyTo: const ReplyRef(
          id: 'm1',
          author: 'kaitlyn',
          kind: 'photo',
          photo: 2,
        ),
      );
      final got = MessageContent.decode(sent.encode()) as PhotosContent;
      expect(got.items.map((d) => d.blobKey), ['blob-0', 'blob-1', 'blob-2']);
      expect(got.items[1].preview!.blobKey, 'preview-1');
      expect(got.caption, 'the lake');
      expect(got.replyTo!.photo, 2);
    });

    test('one that is broken is kept hidden, never shown as raw text', () {
      for (final items in [
        null,
        <Object>[],
        [
          {'mime': 'image/jpeg'},
        ],
      ]) {
        final raw = jsonEncode({'v': 1, 'kind': 'photos', 'items': items});
        expect(MessageContent.decode(raw), isA<UnsupportedContent>());
      }
    });

    test('a full group of detailed photos with a long caption fits the server '
        'limit', () async {
      final random = Random(1);
      final noise = img.Image(width: 1200, height: 900);
      for (final pixel in noise) {
        pixel.setRgb(
          random.nextInt(256),
          random.nextInt(256),
          random.nextInt(256),
        );
      }
      final thumb = await encodeThumb(
        (await buildPlaceholder(img.encodeJpg(noise))),
      );
      final body = await encryptOutgoing(
        Uint8List(32),
        PhotosContent([
          for (var i = 0; i < PhotosContent.maxItems; i++)
            _photo(i, thumb: thumb),
        ], caption: 'a' * 5000).encode(),
      );
      expect(body.length, lessThanOrEqualTo(_serverLimit));
    });
  });

  group('a reaction', () {
    test('says which photo it is on, and leaves the first one unsaid', () {
      final third =
          MessageContent.decode(
                const ReactionContent(
                  targetId: 'm1',
                  emoji: '😍',
                  photo: 2,
                ).encode(),
              )
              as ReactionContent;
      expect(third.photo, 2);
      expect(
        const ReactionContent(targetId: 'm1', emoji: '😍').encode(),
        isNot(contains('photo')),
      );
    });

    test('with a nonsense photo lands on the first', () {
      for (final photo in [-1, 'x', 99999]) {
        final r =
            MessageContent.decode(
                  jsonEncode({
                    'v': 1,
                    'kind': 'reaction',
                    'target': 'm1',
                    'emoji': '😍',
                    'photo': photo,
                  }),
                )
                as ReactionContent;
        expect(r.photo, 0, reason: '$photo');
      }
    });

    test('stays on its own photo, and each person has one per photo', () {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final store = c.read(messageStoreProvider('room1').notifier)
        ..add(_group(3));
      store
        ..applyReaction('g1', 'court', '😍')
        ..applyReaction('g1', 'court', '😂', photo: 2)
        ..applyReaction('g1', 'kaitlyn', '❤️', photo: 2);
      Msg m() => c.read(messageStoreProvider('room1')).single;
      expect(m().reactionsOn(0), {'court': '😍'});
      expect(m().reactionsOn(1), isEmpty);
      expect(m().reactionsOn(2), {'court': '😂', 'kaitlyn': '❤️'});

      store.applyReaction('g1', 'court', '', photo: 2);
      expect(m().reactionsOn(0), {'court': '😍'});
      expect(m().reactionsOn(2), {'kaitlyn': '❤️'});
    });
  });

  group('stored on the phone', () {
    Future<(Database, MessageDb)> open() async {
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

    test('a group comes back whole, with the reaction on its photo', () async {
      final (_, db) = await open();
      await db.upsert(_group(3, caption: 'the lake'), roomId: 'room1');
      await db.applyReaction('g1', 'court', '😂', photo: 2);
      final m = (await db.messagesFor('room1')).single;
      expect(m.album.map((d) => d.blobKey), ['blob-0', 'blob-1', 'blob-2']);
      expect(m.attachment!.blobKey, 'blob-0');
      expect(m.reactionsOn(2), {'court': '😂'});
      expect((await db.search('lake')).single.messageId, 'g1');
    });

    test(
      'deleting the room reports every photo, so all cached files go',
      () async {
        final (_, db) = await open();
        await db.upsert(_group(3), roomId: 'room1');
        expect((await db.purgeRoom('room1')).map((d) => d.blobKey).toSet(), {
          'blob-0',
          'blob-1',
          'blob-2',
        });
      },
    );

    test('a v8 store upgrades, twice, and keeps its messages', () async {
      final (raw, db) = await open();
      await db.upsert(
        Msg(
          id: 'old',
          from: 'court',
          to: 'room1',
          body: 'hi',
          ts: DateTime.utc(2026),
        ),
        roomId: 'room1',
      );
      await raw.execute('ALTER TABLE messages DROP COLUMN album');
      await MessageDb.onUpgrade(raw, 8, MessageDb.schemaVersion);
      await MessageDb.onUpgrade(raw, 8, MessageDb.schemaVersion);
      await db.upsert(_group(2), roomId: 'room1');
      final all = await db.messagesFor('room1');
      expect(all.map((m) => m.album.length).toSet(), {0, 2});
    });
  });

  group('in lists', () {
    String preview(Msg m) => roomPreviewFor(
      messages: [m],
      me: 'court',
      hydrated: true,
      unread: 0,
      partnerTyping: false,
      draft: null,
    ).text;

    test('the home screen counts the photos, unless there is a caption', () {
      expect(preview(_group(7)), '7 photos');
      expect(preview(_group(7, caption: 'the lake')), 'the lake');
      final mixed = Msg(
        id: 'v',
        from: 'kaitlyn',
        to: 'room1',
        body: '',
        ts: DateTime.utc(2027),
        attachment: _photo(0),
        album: [
          _photo(0),
          _photo(1, mime: 'video/mp4'),
        ],
      );
      expect(preview(mixed), '2 items');
    });

    test('shared photos list each one, in the order it was sent', () {
      final media = sharedContent([_group(3)]).media;
      expect(media.map((s) => s.item.blobKey), ['blob-0', 'blob-1', 'blob-2']);
      expect(media.map((s) => sharedTileKey(s)).toSet(), hasLength(3));
    });
  });
}
