import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/attachment_download.dart';
import 'package:littlelove/conversation/chat_photo.dart';
import 'package:littlelove/theme/app_palette.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _PathProvider extends PathProviderPlatform {
  _PathProvider(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

/// Never answers; remembers what was asked for.
class _Conn implements LiveConnection {
  final asked = <String>[];
  final _frames = StreamController<RoomServerFrame>.broadcast();
  @override
  Stream<RoomServerFrame> get incoming => _frames.stream;
  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() => _frames.close();
  @override
  void send(Object payload) =>
      asked.add((payload as Map<String, Object?>)['blob_key'] as String);
}

AttachmentDescriptor _d(
  String key, {
  String mime = 'image/jpeg',
  String? preview,
}) => AttachmentDescriptor(
  blobKey: key,
  contentKeyB64: '',
  nonceB64: '',
  mime: mime,
  filename: '',
  size: 1,
  width: 4,
  height: 3,
  durationMs: null,
  thumbB64: '',
  preview: preview == null
      ? null
      : EncryptedBlob(blobKey: preview, keyB64: '', nonceB64: ''),
);

void main() {
  late Directory dir;
  late _Conn conn;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('chat_photo');
    final saved = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _PathProvider(dir.path);
    conn = _Conn();
    addTearDown(() {
      PathProviderPlatform.instance = saved;
      dir.deleteSync(recursive: true);
    });
  });

  /// Shows [d] and lets real file reads finish until [done].
  Future<void> show(
    WidgetTester tester,
    AttachmentDescriptor d, {
    required bool Function() done,
    bool online = true,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          liveConnectionProvider.overrideWith(
            (_) => online ? Future.value(conn) : Completer<_Conn>().future,
          ),
        ],
        child: MaterialApp(
          theme: buildAppTheme(AppPalette.light),
          home: ChatPhoto(d),
        ),
      ),
    );
    for (var i = 0; i < 200 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    expect(done(), isTrue);
  }

  /// Ends the download still waiting for an answer.
  Future<void> hangUp(WidgetTester tester) async {
    await tester.runAsync(conn.close);
    await tester.pump();
  }

  void cache(AttachmentDescriptor d) => mediaFileIn(
    Directory('${dir.path}/attachments')..createSync(),
    d,
  ).writeAsBytesSync(img.encodeJpg(img.Image(width: 4, height: 3)));

  String? shownFile(WidgetTester tester) {
    final f = find.byType(Image);
    if (f.evaluate().isEmpty) return null;
    final image = tester.widget<Image>(f.first).image;
    final file = image is ResizeImage ? image.imageProvider : image;
    return file is FileImage ? file.file.uri.pathSegments.last : null;
  }

  testWidgets('a picture seen before whose file is gone is downloaded again '
      '(signing out and back in)', (tester) async {
    final d = _d('wiped');
    cache(d);
    await show(tester, d, done: () => shownFile(tester) == 'wiped.jpg');
    await tester.pumpWidget(const SizedBox());
    Directory('${dir.path}/attachments').deleteSync(recursive: true);
    await show(tester, d, done: () => conn.asked.contains('wiped'));
    await hangUp(tester);
  });

  testWidgets('shows what is on the phone with no connection', (tester) async {
    final d = _d('full', preview: 'small');
    cache(d.previewFile!);
    await show(
      tester,
      d,
      online: false,
      done: () => shownFile(tester) == 'small.jpg',
    );
  });

  testWidgets('fetches the preview, not the full photo', (tester) async {
    await show(
      tester,
      _d('full', preview: 'elsewhere'),
      done: () => conn.asked.isNotEmpty,
    );
    expect(conn.asked, ['elsewhere']);
    await hangUp(tester);
  });

  testWidgets('an older photo with no preview fetches the full one', (
    tester,
  ) async {
    await show(tester, _d('full'), done: () => conn.asked.isNotEmpty);
    expect(conn.asked, ['full']);
    await hangUp(tester);
  });

  testWidgets('a video never downloads just to show its picture', (
    tester,
  ) async {
    cache(_d('small'));
    await show(
      tester,
      _d('full', mime: 'video/mp4', preview: 'small'),
      done: () => shownFile(tester) == 'small.jpg',
    );
    await show(tester, _d('old', mime: 'video/mp4'), done: () => true);
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => pumpEventQueue());
      await tester.pump();
    }
    expect(conn.asked, isEmpty);
  });

  testWidgets('a photo being sent shows its own file, and keeps showing while '
      'it turns into the uploaded one', (tester) async {
    final local = _d('local-1');
    cache(local);
    await show(tester, local, done: () => shownFile(tester) == 'local-1.jpg');
    final sent = _d('full', preview: 'small');
    cache(sent.previewFile!);
    var blank = false;
    await show(
      tester,
      sent,
      done: () {
        if (shownFile(tester) == null) blank = true;
        return shownFile(tester) == 'small.jpg';
      },
    );
    expect(blank, isFalse);
  });
}
