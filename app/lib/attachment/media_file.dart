import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../wire/live_connection.dart';
import 'attachment_descriptor.dart';
import 'attachment_download.dart';

/// Where a [MediaFile] stands. [retry] is set once a download has failed.
typedef MediaFileState = ({File? file, bool downloading, VoidCallback? retry});

/// Finds the decrypted file for [item] and hands it to [builder]: from this
/// phone when it is here, with no connection needed, otherwise by downloading
/// it as soon as there is one.
class MediaFile extends ConsumerStatefulWidget {
  const MediaFile({super.key, required this.item, required this.builder});

  /// Null finds nothing.
  final AttachmentDescriptor? item;
  final Widget Function(BuildContext context, MediaFileState state) builder;

  @override
  ConsumerState<MediaFile> createState() => _MediaFileState();
}

class _MediaFileState extends ConsumerState<MediaFile> {
  /// Files already found, by blob key, so a photo that scrolls back in draws
  /// on its first frame. Never holds a local key: those files get renamed.
  static final _known = <String, File>{};

  File? _file;

  /// Looked for on the phone and not there, so it has to be downloaded.
  var _missing = false;
  var _fetching = false;

  /// The connection the last download failed on. Not tried again on that one
  /// without a tap: every rebuild would hammer a flaky connection.
  LiveConnection? _failedOn;

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void didUpdateWidget(MediaFile old) {
    super.didUpdateWidget(old);
    if (old.item?.blobKey == widget.item?.blobKey) return;
    // A finished upload swaps the local key for the real one: the old picture
    // stays up until the new file is found. Anything else is another photo.
    if (!(old.item?.isLocal ?? false)) _file = null;
    _find();
  }

  void _find() {
    _missing = false;
    _fetching = false;
    _failedOn = null;
    final item = widget.item;
    if (item == null) return;
    // Still there? Signing out wipes the folder, and signing in again asks for
    // the same photos.
    if (_known[item.blobKey] case final file? when file.existsSync()) {
      _file = file;
    } else {
      unawaited(_lookOnPhone(item));
    }
  }

  bool _isCurrent(AttachmentDescriptor item) =>
      mounted && widget.item?.blobKey == item.blobKey;

  Future<void> _lookOnPhone(AttachmentDescriptor item) async {
    File? found;
    try {
      final file = await cachedMediaFile(item);
      if (await file.exists()) found = file;
    } on Exception catch (_) {
      // Same as not being there. If the key itself is bad, the download fails
      // on it too.
    }
    if (!_isCurrent(item)) return;
    setState(() {
      if (found != null) {
        _show(item, found);
      } else {
        _missing = !item.isLocal;
      }
    });
  }

  void _show(AttachmentDescriptor item, File file) {
    _missing = false;
    _file = file;
    if (!item.isLocal) _known[item.blobKey] = file;
  }

  Future<void> _fetch(LiveConnection conn) async {
    final item = widget.item;
    if (!mounted || item == null || !_missing) return;
    try {
      final file = await fetchAndDecrypt(conn: conn, descriptor: item);
      if (_isCurrent(item)) setState(() => _show(item, file));
    } catch (_) {
      // Offered as a retry; a new connection also tries again by itself.
      if (_isCurrent(item)) setState(() => _failedOn = conn);
    } finally {
      if (_isCurrent(item)) _fetching = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    var failed = false;
    if (_missing) {
      // Watched, so the download starts as soon as there is a connection.
      final conn = ref.watch(liveConnectionProvider).valueOrNull;
      failed = conn != null && identical(conn, _failedOn);
      if (conn != null && !failed && !_fetching) {
        _fetching = true;
        WidgetsBinding.instance.addPostFrameCallback((_) => _fetch(conn));
      }
    }
    return widget.builder(context, (
      file: _file,
      downloading: _missing && !failed,
      retry: failed ? () => setState(() => _failedOn = null) : null,
    ));
  }
}
