import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';

import '../attachment/attachment_descriptor.dart';
import '../attachment/attachment_download.dart';
import '../attachment/media_actions.dart';
import '../theme/love_toast.dart';
import '../wire/live_connection.dart';

/// Saves one photo or video to the phone's own Photos library.
typedef MediaSaver = Future<void> Function(AttachmentDescriptor item);

final mediaSaverProvider = Provider<MediaSaver>(
  (ref) => (item) async {
    var file = await cachedMediaFile(item);
    if (!await file.exists()) {
      // Only this phone has it, so there is nothing to download.
      if (item.isLocal) throw StateError('the file is gone');
      final conn = ref.read(liveConnectionProvider).valueOrNull;
      if (conn == null) throw StateError('no connection');
      file = await fetchAndDecrypt(conn: conn, descriptor: item);
    }
    await saveToGallery(file, item);
  },
);

/// Save [count] photos in order and say how it went. Stops at the first that
/// fails. Returns how many were saved, so trying again can start after those: a
/// photo saved twice is in the library twice.
///
/// [itemAt] is asked just before each one is saved, because an upload that
/// finishes meanwhile renames the file. Null means the message is gone.
Future<int> saveMedia(
  BuildContext context,
  MediaSaver save,
  int count,
  AttachmentDescriptor? Function(int) itemAt,
) async {
  var saved = 0;
  try {
    while (saved < count) {
      final item = itemAt(saved);
      if (item == null) throw StateError('the message is gone');
      await save(item);
      saved++;
    }
    if (context.mounted) {
      showLoveToast(context, 'Saved to Photos', icon: Icons.check);
    }
  } catch (e) {
    if (!context.mounted) return saved;
    final denied = e is GalException && e.type == GalExceptionType.accessDenied;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          denied
              ? 'Allow Little Love to add photos in iOS Settings, then try '
                    'again.'
              : saved > 0
              ? "Saved $saved of $count. Couldn't save the rest."
              : "Couldn't save to Photos.",
        ),
      ),
    );
  }
  return saved;
}
