import 'package:flutter/material.dart';

/// The round play mark over a video's still frame.
class PlayBadge extends StatelessWidget {
  const PlayBadge({super.key, this.size = 52});
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: const Color(0x6B140C12),
      shape: BoxShape.circle,
      border: Border.all(color: const Color(0xBFFFFFFF), width: 1.5),
    ),
    child: Icon(
      Icons.play_arrow_rounded,
      color: Colors.white,
      size: size * 0.58,
    ),
  );
}
