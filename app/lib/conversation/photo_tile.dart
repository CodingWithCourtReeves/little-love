import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../attachment/attachment_descriptor.dart';
import '../attachment/media_uploader.dart';
import '../wire/message.dart';
import 'chat_photo.dart';
import 'play_badge.dart';
import 'status_marker.dart';

/// A photo or video in the chat: just the picture with rounded corners, in
/// its own shape. No bubble and no tail, like iMessage.
class PhotoTile extends StatelessWidget {
  const PhotoTile({
    super.key,
    required this.item,
    required this.size,
    required this.sendStatus,
    required this.label,
    List<AttachmentDescriptor>? sending,
    this.meta,
  }) : sending = sending ?? const [];

  final AttachmentDescriptor item;
  final Size size;
  final SendStatus sendStatus;

  /// What VoiceOver calls it.
  final String label;

  /// What the progress on this tile stands for: a whole stack on its front
  /// photo. Empty means just [item].
  final List<AttachmentDescriptor> sending;

  /// The time and sent/read mark, when they sit on the picture.
  final Widget? meta;

  static const double maxWidth = 240;
  static const double maxHeight = 300;
  static const double radius = 18;

  /// The size [d] is drawn at: its own shape inside the given limits. Only
  /// the extremes are cropped.
  static Size sizeOf(
    AttachmentDescriptor d, {
    double maxWidth = maxWidth,
    double maxHeight = maxHeight,
  }) {
    final shape = d.width > 0 && d.height > 0 ? d.width / d.height : 4 / 3;
    final aspect = shape.clamp(0.5, 1.9);
    final width = math.min(maxWidth, maxHeight * aspect);
    return Size(width, width / aspect);
  }

  @override
  Widget build(BuildContext context) {
    final covers = sending.isEmpty ? [item] : sending;
    return Semantics(
      image: true,
      label: label,
      child: SizedBox.fromSize(
        size: size,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(radius),
          child: Stack(
            fit: StackFit.expand,
            children: [
              ChatPhoto(item),
              if (item.isVideo) const Center(child: PlayBadge()),
              if (covers.any((d) => d.isLocal))
                switch (sendStatus) {
                  SendStatus.sending => _UploadRing(covers),
                  SendStatus.failed => const _NotSent(),
                  SendStatus.sent || SendStatus.read => const SizedBox.shrink(),
                },
              if (meta != null) Positioned(right: 8, bottom: 8, child: meta!),
            ],
          ),
        ),
      ),
    );
  }
}

/// How far the upload of [items] is. Nothing while it waits its turn or for a
/// connection: the clock on the message says that.
class _UploadRing extends ConsumerWidget {
  const _UploadRing(this.items);
  final List<AttachmentDescriptor> items;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final progress = ref.watch(
      uploadProgressProvider.select((uploading) {
        var sum = 0.0;
        var started = false;
        for (final d in items) {
          final sent = d.isLocal ? uploading[d.blobKey] : 1.0;
          if (sent == null) continue;
          started = true;
          sum += sent;
        }
        return started ? sum / items.length : null;
      }),
    );
    if (progress == null) return const SizedBox.shrink();
    return Center(
      child: Container(
        width: 46,
        height: 46,
        padding: const EdgeInsets.all(9),
        decoration: const BoxDecoration(
          color: Colors.black54,
          shape: BoxShape.circle,
        ),
        child: CircularProgressIndicator(
          value: progress,
          strokeWidth: 3,
          color: Colors.white,
          backgroundColor: Colors.white24,
          semanticsLabel: 'Uploading',
        ),
      ),
    );
  }
}

/// Over a photo that couldn't be uploaded. The tap belongs to the message's
/// own retry, so this only says which ones are missing.
class _NotSent extends StatelessWidget {
  const _NotSent();

  @override
  Widget build(BuildContext context) => const ColoredBox(
    key: Key('photo-not-sent'),
    color: Colors.black38,
    child: Center(
      child: Icon(
        Icons.refresh,
        color: Colors.white,
        size: 30,
        semanticLabel: 'Not sent',
      ),
    ),
  );
}

/// The time and sent/read mark on a dark chip, readable over any picture.
class PhotoMeta extends StatelessWidget {
  const PhotoMeta({super.key, required this.time, this.mark});
  final String time;
  final StatusMark? mark;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.black45,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(time, style: const TextStyle(fontSize: 10, color: Colors.white)),
          if (mark != null) ...[const SizedBox(width: 4), StatusMarker(mark!)],
        ],
      ),
    );
  }
}
