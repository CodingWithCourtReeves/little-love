import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/attachment_download.dart';
import 'package:path/path.dart' as p;

AttachmentDescriptor _d(String blobKey, {String filename = 'a.jpg'}) =>
    AttachmentDescriptor(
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

  test('a real key keeps its extension', () {
    expect(
      mediaFileIn(dir, _d('01ABC', filename: 'x.PNG')).path,
      '/cache/01ABC.png',
    );
  });
}
