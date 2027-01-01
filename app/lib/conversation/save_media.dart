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
      final conn = ref.read(liveConnectionProvider).valueOrNull;
      if (conn == null) throw StateError('no connection');
      file = await fetchAndDecrypt(conn: conn, descriptor: item);
    }
    await saveToGallery(file, item);
  },
);

/// Save [items] and say how it went. Stops at the first that fails.
Future<void> saveMedia(
  BuildContext context,
  MediaSaver save,
  List<AttachmentDescriptor> items,
) async {
  try {
    for (final item in items) {
      await save(item);
    }
    if (!context.mounted) return;
    showLoveToast(context, 'Saved to Photos', icon: Icons.check);
  } catch (e) {
    if (!context.mounted) return;
    final denied = e is GalException && e.type == GalExceptionType.accessDenied;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          denied
              ? 'Allow Little Love to add photos in iOS Settings, then try again.'
              : "Couldn't save to Photos.",
        ),
      ),
    );
  }
}
