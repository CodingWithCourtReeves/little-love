import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../attachment/staged_attachment.dart';
import '../attachment/thumbnail.dart';
import '../theme/app_palette.dart';
import 'play_badge.dart';

/// The photos and videos waiting to send, inside the message box above the
/// text, with a thin line between the two (iMessage's layout, #124). Each
/// keeps its own shape; more than fit scroll sideways.
class StagedMediaStrip extends StatelessWidget {
  const StagedMediaStrip({
    super.key,
    required this.items,
    required this.onRemove,
  });

  final List<StagedAttachment> items;

  /// Takes the item at this index out of the send.
  final void Function(int index) onRemove;

  /// Height of every preview; the width follows the picture's shape. Smaller on
  /// a phone held sideways, where the keyboard leaves little room.
  static double previewHeight(BuildContext context) =>
      MediaQuery.sizeOf(context).height < 500 ? 64 : 140;

  /// The gap around the previews. The message box's corner radius (22) less
  /// this is the previews' own radius, so the two curves run parallel.
  static const double _inset = 6;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          key: const Key('staging-tray'),
          height: previewHeight(context) + _inset * 2,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(_inset),
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(width: _inset),
            itemBuilder: (_, i) => _StagedPreview(
              // By item, not index: removing one must not hand its decoded
              // poster to the next.
              key: ObjectKey(items[i]),
              item: items[i],
              removeKey: Key('staged-remove-$i'),
              onRemove: () => onRemove(i),
            ),
          ),
        ),
        Container(
          key: const Key('staging-divider'),
          height: 0.5,
          margin: const EdgeInsets.symmetric(horizontal: 14),
          color: context.palette.textPrimary.withValues(alpha: 0.2),
        ),
      ],
    );
  }
}

/// One waiting photo or video with its remove button. A video shows a still
/// frame once it is read, over a plain fill until then.
class _StagedPreview extends StatefulWidget {
  const _StagedPreview({
    super.key,
    required this.item,
    required this.removeKey,
    required this.onRemove,
  });
  final StagedAttachment item;
  final Key removeKey;
  final VoidCallback onRemove;

  @override
  State<_StagedPreview> createState() => _StagedPreviewState();
}

class _StagedPreviewState extends State<_StagedPreview> {
  late final Future<Uint8List?> _poster = _buildPoster();

  Future<Uint8List?> _buildPoster() async {
    final path = widget.item.videoPath;
    if (path == null) return null;
    try {
      return (await buildVideoThumbnail(path)).jpeg;
    } catch (_) {
      // Safe to ignore: the plain fill and play badge still show a video.
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: ColoredBox(
        color: context.palette.bgSurfaceAlt,
        // Holds a narrow or still-loading picture open wide enough for the
        // remove button, and stops a panorama filling the whole box.
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 80, maxWidth: 250),
          child: Stack(
            children: [
              if (widget.item.isVideo)
                FutureBuilder<Uint8List?>(
                  future: _poster,
                  builder: (_, snap) => snap.data == null
                      ? SizedBox(
                          width: 80,
                          height: StagedMediaStrip.previewHeight(context),
                        )
                      : _picture(snap.data!),
                )
              else
                _picture(widget.item.bytes),
              if (widget.item.isVideo)
                const Positioned.fill(
                  child: Center(child: PlayBadge(size: 36)),
                ),
              Positioned(
                top: 0,
                right: 0,
                child: Semantics(
                  button: true,
                  label: widget.item.isVideo ? 'Remove video' : 'Remove photo',
                  child: GestureDetector(
                    key: widget.removeKey,
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.onRemove,
                    // A 44pt target around a 26pt button.
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 6, 12),
                      child: Container(
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.close,
                          size: 17,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Decoded at the size it is shown (140pt on a 3x screen), not full size: a
  /// multi-pick of large photos would otherwise hold tens of MB apiece just to
  /// draw previews, enough for iOS to kill the app on a 3 GB iPhone.
  Widget _picture(Uint8List bytes) => Image.memory(
    bytes,
    height: StagedMediaStrip.previewHeight(context),
    fit: BoxFit.cover,
    cacheHeight: 420,
    gaplessPlayback: true,
  );
}
