import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Where a newly picked profile photo of my own is saved.
Future<File> newOwnPhotoFile() async => File(
  p.join(
    (await getApplicationDocumentsDirectory()).path,
    'avatar_${DateTime.now().millisecondsSinceEpoch}.jpg',
  ),
);

final _ownPhotoName = RegExp(r'^avatar_\d+\.jpg$');

/// Delete every profile photo of my own (sign-out). Found by name and not by
/// the path saved with the account: iOS moves the app's folder on an update,
/// and that path then points nowhere.
Future<void> deleteOwnPhotos() async {
  final dir = await getApplicationDocumentsDirectory();
  if (!await dir.exists()) return;
  await for (final f in dir.list(followLinks: false)) {
    if (f is! File || !_ownPhotoName.hasMatch(p.basename(f.path))) continue;
    try {
      await f.delete();
    } on FileSystemException catch (_) {
      // Keep going: the others should still be deleted.
    }
  }
}

/// A provider so widget tests (fake-async zone, where real file I/O never
/// completes) can swap in a no-op.
final ownPhotoWipeProvider = Provider<Future<void> Function()>(
  (_) => deleteOwnPhotos,
);
