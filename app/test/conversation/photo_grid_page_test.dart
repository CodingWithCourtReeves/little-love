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

AttachmentDescriptor _photo(int i) => AttachmentDescriptor(
  blobKey: 'blob-$i',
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

Msg _group({Map<String, String> reactions = const {}}) => Msg(
  id: 'g1',
  from: 'kaitlyn',
  to: 'r1',
  body: '',
  ts: DateTime(2026, 6, 13, 10, 5),
  attachment: _photo(0),
  album: [for (var i = 0; i < 5; i++) _photo(i)],
  reactions: reactions,
);

typedef _Calls = ({
  List<int> opened,
  List<(int, String)> reacted,
  List<String> saved,
  List<int?> popped,
});

Future<(ProviderContainer, _Calls)> _open(WidgetTester tester, Msg m) async {
  tester.view
    ..physicalSize = const Size(402, 874)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final calls = (
    opened: <int>[],
    reacted: <(int, String)>[],
    saved: <String>[],
    popped: <int?>[],
  );
  final c = ProviderContainer(
    overrides: [
      mediaSaverProvider.overrideWithValue((d) async {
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

  testWidgets('a failed save says so and can be tried again', (tester) async {
    final m = _group();
    final c = ProviderContainer(
      overrides: [
        mediaSaverProvider.overrideWithValue(
          (_) async => throw const FileSystemException('full'),
        ),
      ],
    );
    addTearDown(c.dispose);
    c.read(messageStoreProvider('r1').notifier).add(m);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          theme: buildAppTheme(AppPalette.light),
          home: PhotoGridPage(
            roomId: 'r1',
            msg: m,
            selfUsername: 'me',
            onOpen: (_, _) {},
          ),
        ),
      ),
    );
    await tester.tap(find.text('Save all'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't save to Photos."), findsOneWidget);
    expect(find.text('Save all'), findsOneWidget);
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
