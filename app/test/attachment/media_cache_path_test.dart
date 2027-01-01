import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/attachment_download.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _PathProvider extends PathProviderPlatform {
  _PathProvider(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

AttachmentDescriptor _d(
  String blobKey, {
  String filename = 'a.jpg',
  EncryptedBlob? preview,
}) => AttachmentDescriptor(
  preview: preview,
  blobKey: blobKey,
  contentKeyB64: '',
  nonceB64: '',
  mime: 'image/jpeg',
  filename: filename,
  size: 1,
  width: 1,
  height: 1,
  durationMs: null,
  thumbB64: '',
);

/// The blob key and file name come from the partner's message.
void main() {
  final dir = Directory('/cache');

  test('a blob key that is a path is refused', () {
    for (final key in ['../messages', '/etc/passwd', 'a/b', '..', '', 'a.b']) {
      expect(
        () => mediaFileIn(dir, _d(key)),
        throwsFormatException,
        reason: key,
      );
    }
  });

  test('a file name cannot move the file either', () {
    for (final name in ['x./../../messages', 'x.db/../y', 'x.${'a' * 40}']) {
      final f = mediaFileIn(dir, _d('01ABC', filename: name));
      expect(p.dirname(f.path), dir.path, reason: name);
      expect(p.extension(f.path), '.jpg');
    }
  });

  test(
    'a preview key that is a path does not save the photo from deletion',
    () async {
      final support = Directory.systemTemp.createTempSync('media_cache');
      final saved = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _PathProvider(support.path);
      addTearDown(() {
        PathProviderPlatform.instance = saved;
        support.deleteSync(recursive: true);
      });
      for (final photo in [
        _d(
          '01ABC',
          preview: const EncryptedBlob(
            blobKey: '../x',
            keyB64: '',
            nonceB64: '',
          ),
        ),
        _d(
          '../x',
          preview: const EncryptedBlob(
            blobKey: '01ABC',
            keyB64: '',
            nonceB64: '',
          ),
        ),
      ]) {
        final file = await cachedMediaFile(_d('01ABC'));
        await file.writeAsString('photo');
        await evictCachedAttachment(photo);
        expect(await file.exists(), isFalse, reason: photo.blobKey);
      }
    },
  );

  test('a real key keeps its extension', () {
    expect(
      mediaFileIn(dir, _d('01ABC', filename: 'x.PNG')).path,
      '/cache/01ABC.png',
    );
  });
}
