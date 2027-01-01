/// How several photos sent together are laid out (#124, after iMessage): two
/// or three in a loose overlapping column ([PhotoCollage]), more in a pile
/// with a count above it ([PhotoPile], [PhotoCount]).
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../attachment/attachment_descriptor.dart';
import '../theme/app_palette.dart';
import 'chat_photo.dart';
import 'chat_separator.dart';
import 'photo_tile.dart';

/// The most photos that are all shown in the chat. More become a pile.
const maxCollagePhotos = 3;

/// Two or three photos, each in its own shape, overlapping and a little
/// crooked. [mine] hangs them from the right edge, else from the left.
class PhotoCollage extends StatelessWidget {
  const PhotoCollage({
    super.key,
    required this.items,
    required this.mine,
    required this.photo,
    required this.badge,
  });

  final List<AttachmentDescriptor> items;
  final bool mine;

  /// Builds photo [i] at [size], gestures included.
  final Widget Function(int i, Size size) photo;

  /// The reactions on photo [i], or null for none.
  final Widget? Function(int i) badge;

  static const double _maxWidth = 190;
  static const double _maxHeight = 230;
  static const double _overlap = 28;

  /// Per photo: how far in from the edge, and how crooked in degrees.
  static const _places = [(0.0, 1.2), (60.0, -0.8), (16.0, 1.6)];

  /// How far a badge hangs off its photo's corner. Kept free around the
  /// photos, since a badge outside this widget couldn't be tapped.
  static const double _hang = 10;

  @override
  Widget build(BuildContext context) {
    final sizes = [
      for (final d in items)
        PhotoTile.sizeOf(d, maxWidth: _maxWidth, maxHeight: _maxHeight),
    ];
    var width = 0.0;
    var y = _hang;
    final tops = <double>[];
    for (final (i, size) in sizes.indexed) {
      width = math.max(width, _places[i].$1 + size.width + _hang);
      tops.add(y);
      y += size.height - _overlap;
    }
    Widget place(int i, {required double out, required Widget child}) =>
        Positioned(
          top: tops[i] - out,
          left: mine ? null : _places[i].$1,
          right: mine ? _places[i].$1 : null,
          child: child,
        );
    return SizedBox(
      width: width,
      height: y + _overlap,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          for (final (i, size) in sizes.indexed)
            place(
              i,
              out: 0,
              child: Transform.rotate(
                angle: _places[i].$2 * math.pi / 180 * (mine ? 1 : -1),
                child: photo(i, size),
              ),
            ),
          // After every photo, so the next one can't cover them.
          for (final (i, size) in sizes.indexed)
            if (badge(i) case final b?)
              place(
                i,
                out: _hang,
                child: Container(
                  width: size.width + _hang,
                  alignment: mine ? Alignment.topLeft : Alignment.topRight,
                  child: b,
                ),
              ),
        ],
      ),
    );
  }
}

/// A pile of photos: [front] with the edges of the next few showing to the
/// right of it.
class PhotoPile extends StatelessWidget {
  const PhotoPile({
    super.key,
    required this.items,
    required this.size,
    required this.front,
  });

  final List<AttachmentDescriptor> items;

  /// The size of [front].
  final Size size;
  final Widget front;

  static const int _behind = 3;
  static const double _step = 9;

  @override
  Widget build(BuildContext context) {
    final behind = math.min(_behind, items.length - 1);
    return SizedBox(
      width: size.width + behind * _step,
      height: size.height,
      child: Stack(
        children: [
          for (var i = behind; i > 0; i--)
            Positioned(
              left: i * _step,
              top: size.height * 0.022 * i,
              width: size.width,
              height: size.height * (1 - 0.044 * i),
              child: Transform.rotate(
                angle: i * 0.7 * math.pi / 180,
                child: DecoratedBox(
                  // A thin edge, so photos of the same color stay apart.
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(PhotoTile.radius),
                    border: Border.all(
                      color: context.palette.bgSurface.withValues(alpha: 0.5),
                      width: 0.5,
                    ),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(PhotoTile.radius),
                    child: ChatPhoto(items[i]),
                  ),
                ),
              ),
            ),
          Positioned(left: 0, top: 0, child: front),
        ],
      ),
    );
  }
}

/// "7 Photos" above a pile, with a grid icon. Opens all of them.
///
/// On a scrim like [ChatSeparator], for the same reason: no single text color
/// is readable on the bare wallpaper.
class PhotoCount extends StatelessWidget {
  const PhotoCount({super.key, required this.items, required this.onTap});

  final List<AttachmentDescriptor> items;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Semantics(
      button: true,
      child: GestureDetector(
        key: const Key('photo-count'),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        // The padding makes the target taller than the chip.
        child: Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 6),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: p.bgSurface.withValues(alpha: ChatSeparator.scrimAlpha),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.grid_view_rounded, size: 14, color: p.separatorText),
                const SizedBox(width: 5),
                Text(
                  mediaCountLabel(items, title: true),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: p.separatorText,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
