import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/staged_attachment.dart';
import 'package:littlelove/conversation/bubble_background.dart';
import 'package:littlelove/conversation/conversation_page.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/reply_ref.dart';
import 'package:littlelove/conversation/staged_media_store.dart';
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

/// A 1x1 PNG, so the preview has something real to decode.
final _png = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9'
  'awAAAABJRU5ErkJggg==',
);

StagedAttachment _staged(String name) =>
    StagedAttachment(bytes: _png, filename: name, mime: 'image/png');

const _photo = AttachmentDescriptor(
  blobKey: 'blob-1',
  contentKeyB64: '',
  nonceB64: '',
  mime: 'image/jpeg',
  filename: 'IMG_1.jpg',
  size: 10,
  width: 1200,
  height: 900,
  durationMs: null,
  thumbB64: '',
);

Msg _msg({
  String id = 'p1',
  String from = 'me',
  String caption = '',
  SendStatus sendStatus = SendStatus.sent,
  ReplyRef? replyTo,
  Map<String, String> reactions = const {},
}) => Msg(
  id: id,
  from: from,
  to: 'r1',
  body: caption,
  ts: DateTime(2026, 6, 13, 10, 5),
  clientMsgId: from == 'me' ? id : null,
  sendStatus: sendStatus,
  attachment: _photo,
  replyTo: replyTo,
  reactions: reactions,
);

ProviderContainer _container() {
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
    ],
  );
  addTearDown(c.dispose);
  return c;
}

Future<void> _open(
  WidgetTester tester,
  ProviderContainer c, {
  void Function(Msg, int)? onOpen,
  void Function(String)? onRetry,
}) async {
  await c.read(accountProvider.future);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        theme: buildAppTheme(AppPalette.light),
        home: ConversationPage(
          room: _room,
          selfUsername: 'me',
          onSend: (_, _) {},
          onPickMedia: () async => const [],
          onSendMedia: (_, _, _) async => true,
          onOpenMedia: onOpen,
          onRetry: onRetry,
        ),
      ),
    ),
  );
  await tester.pump(const Duration(seconds: 1));
}

Finder _inBox(Finder f) =>
    find.descendant(of: find.byKey(const Key('composer-box')), matching: f);

void main() {
  group('photos waiting to send', () {
    Future<ProviderContainer> openWithTwo(WidgetTester tester) async {
      final c = _container();
      c.read(stagedMediaProvider('r1').notifier).addAll([
        _staged('a.png'),
        _staged('b.png'),
      ]);
      await _open(tester, c);
      return c;
    }

    testWidgets('sit inside the message box, above a line and the text', (
      tester,
    ) async {
      await openWithTwo(tester);
      final tray = _inBox(find.byKey(const Key('staging-tray')));
      final line = _inBox(find.byKey(const Key('staging-divider')));
      final field = _inBox(find.byKey(const Key('composer')));
      expect(tray, findsOneWidget);
      expect(
        tester.getBottomLeft(tray).dy,
        lessThanOrEqualTo(tester.getTopLeft(line).dy),
      );
      expect(
        tester.getBottomLeft(line).dy,
        lessThanOrEqualTo(tester.getTopLeft(field).dy),
      );
    });

    testWidgets('ask for a comment, and send from inside the box', (
      tester,
    ) async {
      await openWithTwo(tester);
      expect(find.text('Add comment or Send'), findsOneWidget);
      expect(find.text('Message'), findsNothing);
      expect(_inBox(find.byKey(const Key('composer-send'))), findsOneWidget);
      expect(find.byKey(const Key('composer-mic')), findsNothing);
    });

    testWidgets('can be removed one at a time; removing the last brings the '
        'plain message box back', (tester) async {
      final c = await openWithTwo(tester);
      await tester.tap(find.byKey(const Key('staged-remove-0')));
      await tester.pump();
      expect(c.read(stagedMediaProvider('r1')).single.filename, 'b.png');

      await tester.tap(find.byKey(const Key('staged-remove-0')));
      await tester.pump();
      expect(find.byKey(const Key('staging-tray')), findsNothing);
      expect(find.byKey(const Key('staging-divider')), findsNothing);
      expect(find.text('Message'), findsOneWidget);
    });

    testWidgets('keep the keyboard up when they are added or removed', (
      tester,
    ) async {
      final c = _container();
      await _open(tester, c);
      await tester.tap(find.byKey(const Key('composer')));
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);

      c.read(stagedMediaProvider('r1').notifier).addAll([_staged('a.png')]);
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.tap(find.byKey(const Key('staged-remove-0')));
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);
    });
  });

  group('a photo in the chat', () {
    testWidgets('has no bubble behind it', (tester) async {
      final c = _container();
      c.read(messageStoreProvider('r1').notifier).add(_msg());
      await _open(tester, c);
      expect(find.byKey(const Key('photo-p1')), findsOneWidget);
      expect(find.byKey(const Key('bubble-bg-p1')), findsNothing);
      // Nothing is drawn around the picture: the photo is the whole message.
      expect(
        find.ancestor(
          of: find.byKey(const Key('photo-p1')),
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                [
                  AppPalette.light.bubbleUserBg,
                  AppPalette.light.bubblePartnerBg,
                ].contains((w.decoration! as BoxDecoration).color),
          ),
        ),
        findsNothing,
      );
    });

    for (final from in ['me', 'kaitlyn']) {
      testWidgets('puts its caption in a separate bubble below ($from)', (
        tester,
      ) async {
        final c = _container();
        c
            .read(messageStoreProvider('r1').notifier)
            .add(_msg(from: from, caption: 'look at this'));
        await _open(tester, c);
        final photo = tester.getRect(find.byKey(const Key('photo-p1')));
        final bubble = tester.getRect(find.byKey(const Key('bubble-bg-p1')));
        expect(
          find.descendant(
            of: find.byKey(const Key('bubble-bg-p1')),
            matching: find.textContaining('look at this', findRichText: true),
          ),
          findsOneWidget,
        );
        expect(bubble.top, greaterThan(photo.bottom));
        // The two line up on the sender's side: the bubble's own rect also
        // holds its tail, which hangs past the edge.
        from == 'me'
            ? expect(
                photo.right,
                moreOrLessEquals(bubble.right - BubbleBackground.tailGutter),
              )
            : expect(
                photo.left,
                moreOrLessEquals(bubble.left + BubbleBackground.tailGutter),
              );
        // One time for the message, on the caption.
        expect(find.text('10:05 AM'), findsOneWidget);
      });
    }

    testWidgets('keeps a reaction on its corner, however long the caption is', (
      tester,
    ) async {
      final c = _container();
      c
          .read(messageStoreProvider('r1').notifier)
          .add(
            _msg(
              from: 'kaitlyn',
              caption: 'a caption that runs on well past the photo itself',
              reactions: {'me': '😍'},
            ),
          );
      await _open(tester, c);
      final photo = tester.getRect(find.byKey(const Key('photo-p1')));
      final badge = tester.getRect(find.byKey(const Key('reaction-badge-p1')));
      expect(
        tester.getRect(find.byKey(const Key('bubble-bg-p1'))).right,
        greaterThan(photo.right),
      );
      expect(badge.overlaps(photo), isTrue);
    });

    testWidgets('a reply shows its quote above the photo', (tester) async {
      final c = _container();
      c
          .read(messageStoreProvider('r1').notifier)
          .add(
            _msg(
              replyTo: const ReplyRef(
                id: 'x',
                author: 'kaitlyn',
                kind: 'text',
                text: 'show me',
              ),
            ),
          );
      await _open(tester, c);
      expect(
        tester.getBottomLeft(find.byKey(const Key('reply-quote-p1'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const Key('photo-p1'))).dy),
      );
    });

    testWidgets('opens when tapped, or retries if it failed', (tester) async {
      final opened = <(String, int)>[];
      final retried = <String>[];
      final c = _container();
      final store = c.read(messageStoreProvider('r1').notifier)..add(_msg());
      await _open(
        tester,
        c,
        onOpen: (m, i) => opened.add((m.id, i)),
        onRetry: retried.add,
      );
      await tester.tap(find.byKey(const Key('photo-p1')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(opened, [('p1', 0)]);
      expect(retried, isEmpty);

      store.updateStatus('p1', SendStatus.failed);
      await tester.pump();
      await tester.tap(find.byKey(const Key('photo-p1')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(opened, hasLength(1));
      expect(retried, ['p1']);
    });
  });
}
