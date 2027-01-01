import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/media_uploader.dart';
import 'package:littlelove/conversation/conversation_page.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/photo_grid_page.dart';
import 'package:littlelove/conversation/reply_ref.dart';
import 'package:littlelove/conversation/save_media.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/theme/app_palette.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:littlelove/wire/message.dart';

import '../support/test_read_state.dart';

final _room = Room(
  roomId: 'r1',
  name: 'Kaitlyn',
  members: const [
    Member(username: 'me', ed25519PubBase64: 'AAA', x25519PubBase64: 'BBB'),
    Member(
      username: 'kaitlyn',
      ed25519PubBase64: 'CCC',
      x25519PubBase64: 'DDD',
    ),
  ],
  createdAt: DateTime.utc(2026, 6, 13),
);

AttachmentDescriptor _photo(String key, {int width = 900, int height = 1200}) =>
    AttachmentDescriptor(
      blobKey: key,
      contentKeyB64: '',
      nonceB64: '',
      mime: 'image/jpeg',
      filename: '$key.jpg',
      size: 10,
      width: width,
      height: height,
      durationMs: null,
      thumbB64: '',
    );

Msg _group(
  int count, {
  String from = 'me',
  String caption = '',
  SendStatus sendStatus = SendStatus.sent,
  Map<String, String> reactions = const {},
  Set<int> local = const {},
}) {
  final items = [
    for (var i = 0; i < count; i++)
      _photo(local.contains(i) ? 'local-$i' : 'blob-$i'),
  ];
  return Msg(
    id: 'g1',
    from: from,
    to: 'r1',
    body: caption,
    ts: DateTime(2026, 6, 13, 10, 5),
    clientMsgId: from == 'me' ? 'g1' : null,
    sendStatus: sendStatus,
    attachment: items.first,
    album: items,
    reactions: reactions,
  );
}

/// A failed photo on its own, [minutes] after the group's time.
Msg _failed(String id, int minutes) => Msg(
  id: id,
  clientMsgId: id,
  from: 'me',
  to: 'r1',
  body: '',
  ts: DateTime(2026, 6, 13, 10, minutes),
  sendStatus: SendStatus.failed,
  attachment: _photo('local-$id', width: 1200, height: 700),
);

typedef _Calls = ({
  List<(String, String, int)> reactions,
  List<(String, int)> opened,
  List<String> retried,
  List<(String, ReplyRef?)> sent,
});

Future<(ProviderContainer, _Calls)> _open(
  WidgetTester tester,
  Msg m, {
  List<String>? saved,
  FutureOr<void> Function(AttachmentDescriptor)? onSave,
}) async {
  // A phone's shape: three tall photos don't fit the default 800x600.
  tester.view
    ..physicalSize = const Size(402, 874)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final c = ProviderContainer(
    overrides: [
      accountProvider.overrideWith(
        (_) async => LocalAccount(
          username: 'me',
          ed25519PubBase64: 'AAA',
          x25519PubBase64: 'BBB',
          createdAt: DateTime.utc(2026, 6, 13),
        ),
      ),
      hermeticReadStateStore(),
      connectionUpProvider.overrideWithValue(true),
      mediaSaverProvider.overrideWithValue((d) async {
        await onSave?.call(d);
        saved?.add(d.blobKey);
      }),
    ],
  );
  addTearDown(c.dispose);
  c.read(messageStoreProvider('r1').notifier).add(m);
  final calls = (
    reactions: <(String, String, int)>[],
    opened: <(String, int)>[],
    retried: <String>[],
    sent: <(String, ReplyRef?)>[],
  );
  await c.read(accountProvider.future);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        theme: buildAppTheme(AppPalette.light),
        home: ConversationPage(
          room: _room,
          selfUsername: 'me',
          onSend: (text, replyTo) => calls.sent.add((text, replyTo)),
          onReact: (id, emoji, photo) =>
              calls.reactions.add((id, emoji, photo)),
          onDelete: (_) {},
          onOpenMedia: (m, photo) => calls.opened.add((m.id, photo)),
          onRetry: calls.retried.add,
        ),
      ),
    ),
  );
  await tester.pump(const Duration(seconds: 1));
  return (c, calls);
}

Finder _photoAt(int i) => find.byKey(Key(i == 0 ? 'photo-g1' : 'photo-g1#$i'));

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  for (final status in [SendStatus.sending, SendStatus.failed]) {
    testWidgets('no reacting or replying before the server has it '
        '(${status.name}): the other phone could not match it', (tester) async {
      final (_, calls) = await _open(
        tester,
        _group(3, sendStatus: status, local: {0, 1, 2}),
      );
      await tester.tap(_photoAt(2));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(_photoAt(2));
      await _settle(tester);
      expect(calls.reactions, isEmpty);
      await tester.drag(_photoAt(2), const Offset(-90, 0));
      await _settle(tester);
      expect(find.byKey(const Key('reply-cancel')), findsNothing);
      await tester.longPress(_photoAt(2));
      await _settle(tester);
      expect(find.byKey(const Key('action-reply')), findsNothing);
      expect(find.text('👍'), findsNothing);
    });
  }

  testWidgets('a tap on any failed photo sends that one again', (tester) async {
    final (c, calls) = await _open(tester, _failed('f1', 5));
    c.read(messageStoreProvider('r1').notifier).add(_failed('f2', 6));
    await _settle(tester);
    await tester.tap(find.byKey(const Key('photo-f1')));
    await _settle(tester);
    expect(calls.retried, ['f1']);
    expect(calls.opened, isEmpty);
  });

  testWidgets('a photo keeps its place in the tree when its send fails, so it '
      'does not blink', (tester) async {
    final (c, _) = await _open(
      tester,
      _group(3, sendStatus: SendStatus.sending, local: {0, 1, 2}),
    );
    final before = tester.element(_photoAt(1));
    c
        .read(messageStoreProvider('r1').notifier)
        .updateStatus('g1', SendStatus.failed);
    await _settle(tester);
    expect(tester.element(_photoAt(1)), same(before));
    c
        .read(messageStoreProvider('r1').notifier)
        .updateStatus('g1', SendStatus.sent);
    await _settle(tester);
    expect(tester.element(_photoAt(1)), same(before));
  });

  testWidgets("saving from the caption's menu saves every photo", (
    tester,
  ) async {
    final saved = <String>[];
    await _open(tester, _group(3, caption: 'the lake'), saved: saved);
    await tester.longPress(find.text('the lake'));
    await _settle(tester);
    await tester.tap(find.text('Save 3 photos'));
    await tester.pump();
    await tester.pump();
    expect(saved, ['blob-0', 'blob-1', 'blob-2']);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('saving a group again after it stopped partway saves only the '
      'rest', (tester) async {
    final saved = <String>[];
    var full = true;
    await _open(
      tester,
      _group(3, caption: 'the lake'),
      saved: saved,
      onSave: (d) {
        if (full && d.blobKey == 'blob-2') {
          throw const FileSystemException('full');
        }
      },
    );
    Future<void> save() async {
      await tester.longPress(find.text('the lake'));
      await _settle(tester);
      await tester.tap(find.text('Save 3 photos'));
      await _settle(tester);
    }

    await save();
    expect(find.text("Saved 2 of 3. Couldn't save the rest."), findsOneWidget);
    full = false;
    await save();
    expect(saved, ['blob-0', 'blob-1', 'blob-2']);
    await save();
    expect(saved, hasLength(6), reason: 'all saved: a new save starts over');
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);
  });

  testWidgets('leaving the chat during a save still saves the whole group', (
    tester,
  ) async {
    final saved = <String>[];
    final gate = Completer<void>();
    await _open(
      tester,
      _group(3, caption: 'the lake'),
      saved: saved,
      onSave: (d) => d.blobKey == 'blob-0' ? gate.future : null,
    );
    await tester.longPress(find.text('the lake'));
    await _settle(tester);
    await tester.tap(find.text('Save 3 photos'));
    await tester.pump();
    unawaited(
      Navigator.of(tester.element(find.text('the lake'))).pushReplacement(
        MaterialPageRoute<void>(builder: (_) => const SizedBox()),
      ),
    );
    await _settle(tester);
    expect(find.text('the lake'), findsNothing);
    gate.complete();
    await _settle(tester);
    expect(saved, ['blob-0', 'blob-1', 'blob-2']);
  });

  testWidgets('a photo that finishes uploading while its menu is open saves '
      'from its new file', (tester) async {
    final saved = <String>[];
    final m = _group(1, sendStatus: SendStatus.sending, local: {0});
    final (c, _) = await _open(tester, m, saved: saved);
    await tester.longPress(_photoAt(0));
    await _settle(tester);
    c.read(messageStoreProvider('r1').notifier).updateMedia('g1', [
      _photo('blob-0', width: 1200, height: 700),
    ]);
    await tester.pump();
    await tester.tap(find.text('Save to Photos'));
    await _settle(tester);
    expect(saved, ['blob-0']);
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);
  });

  testWidgets('each photo says which one it is', (tester) async {
    final semantics = tester.ensureSemantics();
    await _open(tester, _group(3));
    expect(find.bySemanticsLabel(RegExp('Photo 2 of 3')), findsOneWidget);
    semantics.dispose();
  });

  group('two or three photos', () {
    for (final from in ['me', 'kaitlyn']) {
      testWidgets('overlap in a loose column, newest on top ($from)', (
        tester,
      ) async {
        await _open(tester, _group(3, from: from));
        final rects = [for (var i = 0; i < 3; i++) tester.getRect(_photoAt(i))];
        for (var i = 1; i < 3; i++) {
          expect(rects[i].top, greaterThan(rects[i - 1].top));
          expect(rects[i].overlaps(rects[i - 1]), isTrue);
        }
        // The middle one is pushed toward the center of the screen.
        from == 'me'
            ? expect(rects[1].right, lessThan(rects[0].right - 20))
            : expect(rects[1].left, greaterThan(rects[0].left + 20));
        expect(find.textContaining('Photos'), findsNothing);
      });
    }

    testWidgets('each opens on its own', (tester) async {
      final (_, calls) = await _open(tester, _group(3));
      for (var i = 0; i < 3; i++) {
        await tester.tap(_photoAt(i));
        await _settle(tester);
      }
      expect(calls.opened, [('g1', 0), ('g1', 1), ('g1', 2)]);
    });

    testWidgets('a double tap reacts to that photo only', (tester) async {
      final (_, calls) = await _open(tester, _group(3));
      await tester.tap(_photoAt(1));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(_photoAt(1));
      await _settle(tester);
      expect(calls.reactions.single.$1, 'g1');
      expect(calls.reactions.single.$3, 1);
      expect(calls.opened, isEmpty);
    });

    testWidgets('a reaction sits on its own photo, and a tap takes it back', (
      tester,
    ) async {
      final (_, calls) = await _open(
        tester,
        _group(3, reactions: {'me#1': '😍', 'kaitlyn#2': '👍'}),
      );
      final badge = find.byKey(const Key('reaction-badge-g1#1'));
      expect(
        tester.getRect(badge).overlaps(tester.getRect(_photoAt(1))),
        isTrue,
      );
      expect(find.byKey(const Key('reaction-badge-g1')), findsNothing);
      expect(find.byKey(const Key('reaction-badge-g1#2')), findsOneWidget);
      await tester.tap(badge);
      await _settle(tester);
      expect(calls.reactions, [('g1', '', 1)]);
    });

    testWidgets('swiping one replies to that photo', (tester) async {
      final (_, calls) = await _open(tester, _group(3));
      await tester.drag(_photoAt(1), const Offset(-90, 0));
      await _settle(tester);
      expect(find.byKey(const Key('reply-cancel')), findsOneWidget);
      await tester.enterText(find.byKey(const Key('composer')), 'this one');
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send')));
      await _settle(tester);
      final (_, reply) = calls.sent.single;
      expect((reply!.id, reply.photo, reply.kind), ('g1', 1, 'photo'));
    });

    testWidgets('the menu says how much an unsend takes away', (tester) async {
      await _open(tester, _group(3));
      await tester.longPress(_photoAt(1));
      await _settle(tester);
      expect(find.text('Unsend 3 photos'), findsOneWidget);
    });

    testWidgets('one time for the group, on the last photo', (tester) async {
      await _open(tester, _group(3));
      final time = tester.getRect(find.text('10:05 AM'));
      expect(tester.getRect(_photoAt(2)).contains(time.center), isTrue);
    });

    testWidgets('only the photo that is uploading shows progress', (
      tester,
    ) async {
      final (c, _) = await _open(
        tester,
        _group(3, sendStatus: SendStatus.sending, local: {1, 2}),
      );
      c.read(uploadProgressProvider.notifier).set('local-1', 0.4);
      await tester.pump();
      final ring = find.byType(CircularProgressIndicator);
      expect(
        tester.widget<CircularProgressIndicator>(ring).value,
        moreOrLessEquals(0.4),
      );
      expect(find.descendant(of: _photoAt(1), matching: ring), findsOneWidget);
    });

    testWidgets('after a failure, the photos still missing are marked and a '
        'tap retries', (tester) async {
      final (_, calls) = await _open(
        tester,
        _group(3, sendStatus: SendStatus.failed, local: {1}),
      );
      final mark = find.byKey(const Key('photo-not-sent'));
      expect(find.descendant(of: _photoAt(1), matching: mark), findsOneWidget);
      expect(mark, findsOneWidget);
      await tester.tap(_photoAt(1));
      await _settle(tester);
      expect(calls.retried, ['g1']);
      expect(calls.opened, isEmpty);
    });
  });

  group('four or more photos', () {
    testWidgets('stack up under a count, with the first in front', (
      tester,
    ) async {
      final (_, calls) = await _open(tester, _group(7));
      expect(find.text('7 Photos'), findsOneWidget);
      expect(_photoAt(0), findsOneWidget);
      expect(_photoAt(1), findsNothing);
      expect(
        tester.getRect(find.text('7 Photos')).bottom,
        lessThan(tester.getRect(_photoAt(0)).top),
      );
      await tester.tap(_photoAt(0));
      await _settle(tester);
      expect(calls.opened, [('g1', 0)]);
    });

    testWidgets('the count opens them all, and replying there quotes the one '
        'picked', (tester) async {
      await _open(tester, _group(7));
      await tester.tap(find.text('7 Photos'));
      await _settle(tester);
      expect(find.byType(PhotoGridPage), findsOneWidget);
      await tester.longPress(find.byKey(const Key('grid-photo-2')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('action-reply')));
      await _settle(tester);
      expect(find.byType(PhotoGridPage), findsNothing);
      expect(find.byKey(const Key('reply-cancel')), findsOneWidget);
      expect(find.text('Photo'), findsOneWidget);
    });

    testWidgets('a mix of photos and videos is counted as items', (
      tester,
    ) async {
      final m = _group(4);
      final video = AttachmentDescriptor.fromJson({
        ..._photo('v').toJson(),
        'mime': 'video/mp4',
      });
      await _open(tester, m.copyWith(album: [...m.album.take(3), video]));
      expect(find.text('4 Items'), findsOneWidget);
    });

    testWidgets('a reaction to a photo further back still shows', (
      tester,
    ) async {
      await _open(tester, _group(7, reactions: {'kaitlyn#4': '😍'}));
      expect(
        find.descendant(
          of: find.byKey(const Key('reaction-badge-g1')),
          matching: find.text('😍'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('progress covers the whole stack', (tester) async {
      final (c, _) = await _open(
        tester,
        _group(4, sendStatus: SendStatus.sending, local: {2, 3}),
      );
      c.read(uploadProgressProvider.notifier).set('local-2', 0.5);
      await tester.pump();
      expect(
        tester
            .widget<CircularProgressIndicator>(
              find.byType(CircularProgressIndicator),
            )
            .value,
        moreOrLessEquals(2.5 / 4),
      );
    });

    testWidgets('a caption sits in its own bubble below, with the time', (
      tester,
    ) async {
      await _open(tester, _group(7, caption: 'the lake'));
      expect(
        tester.getRect(find.byKey(const Key('bubble-bg-g1'))).top,
        greaterThan(tester.getRect(_photoAt(0)).bottom),
      );
      expect(find.text('10:05 AM'), findsOneWidget);
    });
  });
}
