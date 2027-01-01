import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../attachment/attachment_descriptor.dart';
import '../attachment/attachment_download.dart';
import '../theme/app_palette.dart';
import '../wire/live_connection.dart';

/// The picture of a photo or video, filling its box: from this phone when it
/// is here, otherwise a blurred placeholder while it downloads.
///
/// Shows the preview file, which is sharp at chat size. Photos sent before
/// previews existed fall back to the full file, and videos that old to the
/// small still frame in their message (a video is never downloaded just to
/// draw it).
class ChatPhoto extends ConsumerStatefulWidget {
  const ChatPhoto(this.item, {super.key});

  final AttachmentDescriptor item;

  @override
  ConsumerState<ChatPhoto> createState() => _ChatPhotoState();
}

class _ChatPhotoState extends ConsumerState<ChatPhoto> {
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

  /// The file to show; null for an old video, which has only its still frame.
  AttachmentDescriptor? get _target {
    final d = widget.item;
    if (d.isVideo) return d.previewFile;
    return d.isLocal ? d : d.previewFile ?? d;
  }

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void didUpdateWidget(ChatPhoto old) {
    super.didUpdateWidget(old);
    if (old.item.blobKey == widget.item.blobKey) return;
    // A finished upload swaps the local key for the real one: the old picture
    // stays up until the new file is found. Anything else is another photo.
    if (!old.item.isLocal) _file = null;
    _find();
  }

  void _find() {
    _missing = false;
    _fetching = false;
    _failedOn = null;
    final target = _target;
    if (target == null) return;
    if (_known[target.blobKey] case final file?) {
      _file = file;
    } else {
      unawaited(_lookOnPhone(target));
    }
  }

  Future<void> _lookOnPhone(AttachmentDescriptor target) async {
    File? found;
    try {
      final file = await cachedMediaFile(target);
      if (await file.exists()) found = file;
    } on Exception catch (_) {
      // Same as not being there. If the key itself is bad, the download says
      // so and the placeholder stays.
    }
    if (!mounted || _target?.blobKey != target.blobKey) return;
    setState(() {
      if (found != null) {
        _show(target, found);
      } else {
        _missing = !target.isLocal;
      }
    });
  }

  void _show(AttachmentDescriptor target, File file) {
    _missing = false;
    _file = file;
    if (!target.isLocal) _known[target.blobKey] = file;
  }

  Future<void> _fetch(LiveConnection conn) async {
    final target = _target;
    if (!mounted || target == null || !_missing) return;
    try {
      final file = await fetchAndDecrypt(conn: conn, descriptor: target);
      if (!mounted || _target?.blobKey != target.blobKey) return;
      setState(() => _show(target, file));
    } catch (_) {
      // Shown as a tap to retry; a new connection also tries again.
      if (!mounted || _target?.blobKey != target.blobKey) return;
      setState(() => _failedOn = conn);
    } finally {
      _fetching = false;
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
    final placeholder = _Placeholder(
      key: const ValueKey('placeholder'),
      thumbB64: widget.item.thumbB64,
      // One sent with a preview carries only a few dozen pixels.
      blur: widget.item.preview != null,
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: context.palette.bgSurfaceAlt),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 200),
          layoutBuilder: (current, previous) =>
              Stack(fit: StackFit.expand, children: [...previous, ?current]),
          child: switch (_file) {
            null => placeholder,
            final file => Image.file(
              file,
              key: const ValueKey('picture'),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              filterQuality: FilterQuality.medium,
              // The widest a photo is drawn here, on a 3x screen.
              cacheWidth: 720,
              errorBuilder: (_, _, _) => placeholder,
            ),
          },
        ),
        if (failed)
          GestureDetector(
            onTap: () => setState(() => _failedOn = null),
            child: const ColoredBox(
              color: Color(0x40000000),
              child: Center(
                child: Icon(
                  Icons.refresh,
                  color: Colors.white,
                  size: 28,
                  semanticLabel: 'Download again',
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// The tiny picture carried inside the message itself.
class _Placeholder extends StatefulWidget {
  const _Placeholder({super.key, required this.thumbB64, required this.blur});
  final String thumbB64;
  final bool blur;

  @override
  State<_Placeholder> createState() => _PlaceholderState();
}

class _PlaceholderState extends State<_Placeholder> {
  late Future<Uint8List> _bytes = decodeThumb(widget.thumbB64);

  @override
  void didUpdateWidget(_Placeholder old) {
    super.didUpdateWidget(old);
    if (old.thumbB64 != widget.thumbB64) _bytes = decodeThumb(widget.thumbB64);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: _bytes,
    builder: (_, snap) {
      // A missing or broken one leaves the plain fill behind this.
      if (!snap.hasData) return const SizedBox.expand();
      final image = Image.memory(
        snap.data!,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) => const SizedBox.expand(),
      );
      if (!widget.blur) return image;
      return ImageFiltered(
        imageFilter: ImageFilter.blur(
          sigmaX: 8,
          sigmaY: 8,
          tileMode: TileMode.mirror,
        ),
        child: image,
      );
    },
  );
}
