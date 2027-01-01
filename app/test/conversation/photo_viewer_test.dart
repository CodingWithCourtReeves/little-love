import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/photo_viewer.dart';
import 'package:littlelove/conversation/save_media.dart';
import 'package:littlelove/theme/app_palette.dart';
import 'package:littlelove/wire/message.dart';

AttachmentDescriptor _photo(int i) => AttachmentDescriptor(
  blobKey: 'blob-$i',
  contentKeyB64: '',
  nonceB64: '',
  mime: 'image/jpeg',
  filename: 'IMG_$i.jpg',
  size: 1,
  width: 900,
  height: 1200,
  durationMs: null,
  thumbB64: '',
);

Msg _msg(int count, {String from = 'kaitlyn'}) => Msg(
  id: 'g1',
  from: from,
  to: 'r1',
  body: '',
  ts: DateTime(2026, 6, 13, 10, 5),
  attachment: _photo(0),
  album: count == 1 ? const [] : [for (var i = 0; i < count; i++) _photo(i)],
);

Future<(ProviderContainer, List<String>)> _open(
  WidgetTester tester,
  Msg m, {
  int photo = 0,
}) async {
  tester.view
    ..physicalSize = const Size(402, 874)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final saved = <String>[];
  final c = ProviderContainer(
    overrides: [
      mediaSaverProvider.overrideWithValue((d) async => saved.add(d.blobKey)),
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
            onPressed: () => Navigator.of(context).push(
              PhotoViewer.route(
                roomId: 'r1',
                msg: m,
                photo: photo,
                selfUsername: 'me',
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await _settle(tester);
  return (c, saved);
}

/// Not pumpAndSettle: the loading spinner never stops in a test.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('opens on the tapped photo and swipes to the others', (
    tester,
  ) async {
    final (_, saved) = await _open(tester, _msg(3), photo: 1);
    expect(find.textContaining('2 of 3'), findsOneWidget);
    await tester.fling(find.byType(PhotoViewer), const Offset(-300, 0), 1500);
    await _settle(tester);
    expect(find.textContaining('3 of 3'), findsOneWidget);
    await tester.tap(find.byTooltip('Save to Photos'));
    await tester.pump();
    expect(saved, ['blob-2']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('says who sent it and when, not the file name', (tester) async {
    await _open(tester, _msg(1));
    expect(find.text('Kaitlyn'), findsOneWidget);
    expect(find.textContaining('10:05 AM'), findsOneWidget);
    expect(find.textContaining('IMG_'), findsNothing);
    expect(find.textContaining(' of '), findsNothing);
  });

  testWidgets('mine says You', (tester) async {
    await _open(tester, _msg(1, from: 'me'));
    expect(find.text('You'), findsOneWidget);
  });

  testWidgets('a swipe down closes it, a small one does not', (tester) async {
    await _open(tester, _msg(3));
    await tester.timedDrag(
      find.byType(PhotoViewer),
      const Offset(0, 60),
      const Duration(milliseconds: 600),
    );
    await _settle(tester);
    expect(find.byType(PhotoViewer), findsOneWidget);
    await tester.drag(find.byType(PhotoViewer), const Offset(0, 300));
    await _settle(tester);
    expect(find.byType(PhotoViewer), findsNothing);
  });

  testWidgets('a tap hides the bar and shows it again', (tester) async {
    await _open(tester, _msg(3));
    double opacity() => tester
        .widget<AnimatedOpacity>(find.byKey(const Key('viewer-bar')))
        .opacity;
    await tester.tap(find.byType(PageView));
    await _settle(tester);
    expect(opacity(), 0);
    await tester.tap(find.byType(PageView));
    await _settle(tester);
    expect(opacity(), 1);
  });

  testWidgets('a hidden bar comes back on a video, which has no tap to spare '
      'for it', (tester) async {
    final video = AttachmentDescriptor(
      blobKey: 'clip',
      contentKeyB64: '',
      nonceB64: '',
      mime: 'video/mp4',
      filename: '',
      size: 1,
      width: 900,
      height: 1200,
      durationMs: null,
      thumbB64: '',
    );
    final m = Msg(
      id: 'g1',
      from: 'kaitlyn',
      to: 'r1',
      body: '',
      ts: DateTime(2026, 6, 13, 10, 5),
      attachment: _photo(0),
      album: [_photo(0), video],
    );
    await _open(tester, m);
    await tester.tap(find.byType(PageView));
    await _settle(tester);
    await tester.fling(find.byType(PhotoViewer), const Offset(-300, 0), 1500);
    await _settle(tester);
    expect(
      tester
          .widget<AnimatedOpacity>(find.byKey(const Key('viewer-bar')))
          .opacity,
      1,
    );
  });

  testWidgets('closes when the message is unsent', (tester) async {
    final (c, _) = await _open(tester, _msg(3));
    c
        .read(messageStoreProvider('r1').notifier)
        .applyDelete('g1', requestedBy: 'kaitlyn');
    await _settle(tester);
    expect(find.byType(PhotoViewer), findsNothing);
  });
}
