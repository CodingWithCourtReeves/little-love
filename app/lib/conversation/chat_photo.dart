import 'dart:typed_data';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../attachment/attachment_descriptor.dart';
import '../attachment/media_file.dart';
import '../theme/app_palette.dart';

/// The picture of a photo or video, filling its box: from this phone when it
/// is here, otherwise a blurred placeholder while it downloads.
///
/// Shows the preview file, which is sharp at chat size. Photos sent before
/// previews existed fall back to the full file, and videos that old to the
/// small still frame in their message (a video is never downloaded just to
/// draw it).
class ChatPhoto extends StatelessWidget {
  const ChatPhoto(this.item, {super.key});

  final AttachmentDescriptor item;

  AttachmentDescriptor? get _source {
    if (item.isVideo) return item.previewFile;
    return item.isLocal ? item : item.previewFile ?? item;
  }

  @override
  Widget build(BuildContext context) => MediaFile(
    item: _source,
    builder: (context, media) {
      final placeholder = _Placeholder(
        key: const ValueKey('placeholder'),
        thumbB64: item.thumbB64,
        // One sent with a preview carries only a few dozen pixels.
        blur: item.preview != null,
      );
      return Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: context.palette.bgSurfaceAlt),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            layoutBuilder: (current, previous) =>
                Stack(fit: StackFit.expand, children: [...previous, ?current]),
            child: switch (media.file) {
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
          if (media.retry case final retry?)
            GestureDetector(
              onTap: retry,
              child: const ColoredBox(
                color: Colors.black26,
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
    },
  );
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
