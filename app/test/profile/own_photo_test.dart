import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/profile/own_photo.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _PathProvider extends PathProviderPlatform {
  _PathProvider(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationDocumentsPath() async => dir;
}

void main() {
  late Directory dir;

  setUp(() {
    final saved = PathProviderPlatform.instance;
    dir = Directory.systemTemp.createTempSync('own_photo');
    PathProviderPlatform.instance = _PathProvider(dir.path);
    addTearDown(() {
      PathProviderPlatform.instance = saved;
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
  });

  test('deletes every profile photo and nothing else', () async {
    (await newOwnPhotoFile()).writeAsStringSync('now');
    File('${dir.path}/avatar_1.jpg').writeAsStringSync('left by an update');
    final other = File('${dir.path}/avatar_notes.jpg')..writeAsStringSync('');
    await deleteOwnPhotos();
    expect(dir.listSync().map((f) => f.path), [other.path]);
  });

  test('no folder is no problem', () async {
    dir.deleteSync();
    await deleteOwnPhotos();
  });
}
