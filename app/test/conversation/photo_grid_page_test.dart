import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/photo_grid_page.dart';
import 'package:littlelove/conversation/save_media.dart';
import 'package:littlelove/theme/app_palette.dart';
import 'package:littlelove/wire/message.dart';

AttachmentDescriptor _photo(int i, {bool local = false}) =>
    AttachmentDescriptor(
      blobKey: local ? 'local-$i' : 'blob-$i',
      contentKeyB64: '',
      nonceB64: '',
      mime: 'image/jpeg',
      filename: '',
      size: 1,
      width: 900,
      height: 1200,
      durationMs: null,
      thumbB64: '',
    );

Msg _group({
  Map<String, String> reactions = const {},
  SendStatus sendStatus = SendStatus.sent,
  Set<int> local = const {},
}) => Msg(
  id: 'g1',
  clientMsgId: sendStatus == SendStatus.sent ? null : 'g1',
  sendStatus: sendStatus,
  from: 'kaitlyn',
  to: 'r1',
  body: '',
  ts: DateTime(2026, 6, 13, 10, 5),
  attachment: _photo(0, local: local.contains(0)),
  album: [for (var i = 0; i < 5; i++) _photo(i, local: local.contains(i))],
  reactions: reactions,
);

typedef _Calls = ({
  List<int> opened,
  List<(int, String)> reacted,
  List<String> saved,
  List<int?> popped,
  List<String> retried,
});

Future<(ProviderContainer, _Calls)> _open(
  WidgetTester tester,
  Msg m, {
  FutureOr<void> Function(AttachmentDescriptor)? onSave,
}) async {
  tester.view
    ..physicalSize = const Size(402, 874)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final calls = (
    opened: <int>[],
    reacted: <(int, String)>[],
    saved: <String>[],
    popped: <int?>[],
    retried: <String>[],
  );
  final c = ProviderContainer(
    overrides: [
      mediaSaverProvider.overrideWithValue((d) async {
        await onSave?.call(d);
        calls.saved.add(d.blobKey);
      }),
    ],
  );
  addTearDown(c.dispose);
  c.read(messageStoreProvider('r1').notifier).add(m);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        theme: buildAppTheme(AppPalette.light),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => calls.popped.add(
              await Navigator.of(context).push(
                PhotoGridPage.route(
                  roomId: 'r1',
                  msg: m,
                  selfUsername: 'me',
                  onOpen: (_, i) => calls.opened.add(i),
                  onReact: (_, i, emoji) => calls.reacted.add((i, emoji)),
                  onRetry: calls.retried.add,
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return (c, calls);
}

Finder _cell(int i) => find.byKey(Key('grid-photo-$i'));

void main() {
  testWidgets('shows every photo in two columns under a count', (tester) async {
    await _open(tester, _group());
    expect(find.text('5 Photos'), findsOneWidget);
    final a = tester.getRect(_cell(0)), b = tester.getRect(_cell(1));
    expect(a.top, b.top);
    expect(a.right, lessThan(b.left));
    expect(tester.getRect(_cell(2)).top, greaterThan(a.bottom));
  });

  testWidgets('a tap opens that photo', (tester) async {
    final (_, calls) = await _open(tester, _group());
    await tester.tap(_cell(3));
    await tester.pumpAndSettle();
    expect(calls.opened, [3]);
  });

  testWidgets('with nothing selected, save takes all and reply quotes the '
      'group', (tester) async {
    final (_, calls) = await _open(tester, _group());
    await tester.tap(find.text('Save all'));
    await tester.pump();
    await tester.pump();
    expect(calls.saved, [for (var i = 0; i < 5; i++) 'blob-$i']);
    await tester.pumpAndSettle(const Duration(seconds: 1));
    await tester.tap(find.byKey(const Key('grid-reply')));
    await tester.pumpAndSettle();
    expect(calls.popped, [0]);
  });

  testWidgets('selecting saves only those, and replies to one', (tester) async {
    final (_, calls) = await _open(tester, _group());
    await tester.tap(find.text('Select'));
    await tester.pump();
    await tester.tap(_cell(1));
    await tester.tap(_cell(4));
    await tester.pumpAndSettle();
    expect(calls.opened, isEmpty);
    // Two can't be quoted at once.
    await tester.tap(find.byKey(const Key('grid-reply')));
    await tester.pumpAndSettle();
    expect(calls.popped, isEmpty);
    await tester.tap(find.text('Save 2'));
    await tester.pump();
    await tester.pump();
    expect(calls.saved, ['blob-1', 'blob-4']);
    await tester.pumpAndSettle(const Duration(seconds: 1));

    await tester.tap(find.text('Select'));
    await tester.pump();
    await tester.tap(_cell(2));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('grid-reply')));
    await tester.pumpAndSettle();
    expect(calls.popped, [2]);
  });

  testWidgets('a save that stops partway says how many went, and trying again '
      'saves only the rest', (tester) async {
    var full = true;
    final (_, calls) = await _open(
      tester,
      _group(),
      onSave: (d) {
        if (full && d.blobKey == 'blob-2') {
          throw const FileSystemException('full');
        }
      },
    );
    await tester.tap(find.text('Save all'));
    await tester.pumpAndSettle();
    expect(find.text("Saved 2 of 5. Couldn't save the rest."), findsOneWidget);
    full = false;
    await tester.pumpAndSettle(const Duration(seconds: 5));
    await tester.tap(find.text('Save 3'));
    await tester.pump();
    await tester.pump();
    expect(calls.saved, [for (var i = 0; i < 5; i++) 'blob-$i']);
    await tester.pumpAndSettle(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
  });

  testWidgets('a photo that finishes uploading during a save of them all is '
      'saved from its new file', (tester) async {
    late ProviderContainer c;
    final (container, calls) = await _open(
      tester,
      _group(sendStatus: SendStatus.sending, local: {4}),
      onSave: (d) {
        if (d.blobKey != 'blob-0') return;
        c.read(messageStoreProvider('r1').notifier).updateMedia('g1', [
          for (var i = 0; i < 5; i++) _photo(i),
        ]);
      },
    );
    c = container;
    await tester.tap(find.text('Save all'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(calls.saved, [for (var i = 0; i < 5; i++) 'blob-$i']);
  });

  testWidgets('leaving during a save of them all still saves every one', (
    tester,
  ) async {
    final gate = Completer<void>();
    final (_, calls) = await _open(
      tester,
      _group(),
      onSave: (d) => d.blobKey == 'blob-1' ? gate.future : null,
    );
    await tester.tap(find.text('Save all'));
    await tester.pump();
    Navigator.of(tester.element(_cell(0))).pop();
    await tester.pumpAndSettle();
    expect(_cell(0), findsNothing);
    gate.complete();
    await tester.pumpAndSettle();
    expect(calls.saved, [for (var i = 0; i < 5; i++) 'blob-$i']);
  });

  testWidgets('before the server has it there is no reacting or replying, and '
      'a tap on a failed photo sends the group again', (tester) async {
    final (_, calls) = await _open(
      tester,
      _group(sendStatus: SendStatus.failed, local: {1}),
    );
    await tester.longPress(_cell(0));
    await tester.pumpAndSettle();
    expect(find.text('👍'), findsNothing);
    expect(find.byKey(const Key('action-reply')), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('grid-reply')));
    await tester.pumpAndSettle();
    expect(calls.popped, isEmpty);
    await tester.tap(_cell(1));
    await tester.pumpAndSettle();
    expect(calls.retried, ['g1']);
    expect(calls.opened, isEmpty);
  });

  testWidgets('the buttons fit with very large text', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _open(tester, _group());
    expect(tester.takeException(), isNull);
  });

  testWidgets('press and hold reacts to that photo, and the badge sits on it', (
    tester,
  ) async {
    final (c, calls) = await _open(tester, _group(reactions: {'me#2': '😂'}));
    expect(
      find.descendant(of: _cell(2), matching: find.text('😂')),
      findsOneWidget,
    );
    await tester.longPress(_cell(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('👍'));
    await tester.pumpAndSettle();
    expect(calls.reacted, [(1, '👍')]);
    // Live: a reaction arriving now shows.
    c
        .read(messageStoreProvider('r1').notifier)
        .applyReaction('g1', 'kaitlyn', '😢', photo: 3);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: _cell(3), matching: find.text('😢')),
      findsOneWidget,
    );
  });

  testWidgets('closes when the message is unsent', (tester) async {
    final (c, calls) = await _open(tester, _group());
    c
        .read(messageStoreProvider('r1').notifier)
        .applyDelete('g1', requestedBy: 'kaitlyn');
    await tester.pumpAndSettle();
    expect(find.byType(PhotoGridPage), findsNothing);
    expect(calls.popped, [null]);
  });
}
