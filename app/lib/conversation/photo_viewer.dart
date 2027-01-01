import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../attachment/attachment_descriptor.dart';
import '../attachment/media_file.dart';
import '../attachment/video_view.dart';
import '../profile/profile_store.dart';
import '../wire/message.dart';
import 'chat_photo.dart';
import 'message_store.dart';
import 'photo_grid_page.dart';
import 'save_media.dart';
import 'time_format.dart';

/// A message's photos and videos, full screen on black: swipe sideways for the
/// others of its group, pinch or double tap to zoom, swipe down to close.
class PhotoViewer extends ConsumerStatefulWidget {
  const PhotoViewer({
    super.key,
    required this.roomId,
    required this.msg,
    required this.photo,
    required this.selfUsername,
  });

  final String roomId;

  /// The message as it was when opened. The viewer follows the live one (an
  /// upload finishing renames its files), and closes if that is unsent.
  final Msg msg;

  /// Which photo to start on.
  final int photo;
  final String selfUsername;

  /// Fades in over the chat, which shows through while it is dragged away.
  static Route<void> route({
    required String roomId,
    required Msg msg,
    required int photo,
    required String selfUsername,
  }) => PageRouteBuilder<void>(
    opaque: false,
    pageBuilder: (_, _, _) => PhotoViewer(
      roomId: roomId,
      msg: msg,
      photo: photo,
      selfUsername: selfUsername,
    ),
    transitionsBuilder: (_, animation, _, child) =>
        FadeTransition(opacity: animation, child: child),
  );

  @override
  ConsumerState<PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends ConsumerState<PhotoViewer> {
  late final _pages = PageController(initialPage: widget.photo);
  late int _at = widget.photo;
  var _barShown = true;
  var _saving = false;

  /// Zoomed in, a drag moves the photo instead of turning the page.
  var _zoomed = false;

  /// How far down the photo has been dragged to close it.
  var _pull = 0.0;
  var _pulling = false;

  static const _closeAfter = 110.0;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  Future<void> _save(AttachmentDescriptor item) async {
    setState(() => _saving = true);
    await saveMedia(context, ref.read(mediaSaverProvider), 1, (_) => item);
    if (mounted) setState(() => _saving = false);
  }

  void _endPull(DragEndDetails d) {
    if (_pull > _closeAfter || (d.primaryVelocity ?? 0) > 900) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _pull = 0;
      _pulling = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final provider = messageStoreProvider(widget.roomId);
    ref.listen(provider, (_, messages) {
      if (widget.msg.liveIn(messages) == null) closeRoute(context);
    });
    final m = widget.msg.liveIn(ref.watch(provider)) ?? widget.msg;
    final items = m.media;
    final ts = m.ts.toLocal();
    final use24h = MediaQuery.alwaysUse24HourFormatOf(context);
    final shown = 1 - (_pull / 500).clamp(0.0, 0.7);
    return AnnotatedRegion(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: Colors.black.withValues(alpha: shown),
        body: Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              onVerticalDragStart: _zoomed
                  ? null
                  : (_) => setState(() => _pulling = true),
              onVerticalDragUpdate: _zoomed
                  ? null
                  : (d) =>
                        setState(() => _pull = math.max(0, _pull + d.delta.dy)),
              onVerticalDragEnd: _zoomed ? null : _endPull,
              child: AnimatedContainer(
                duration: _pulling
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                transform: Matrix4.translationValues(0, _pull, 0),
                child: PageView.builder(
                  controller: _pages,
                  // Loads the neighbors too, so a swipe lands on a photo that
                  // is already there.
                  allowImplicitScrolling: true,
                  physics: _zoomed
                      ? const NeverScrollableScrollPhysics()
                      : null,
                  onPageChanged: (i) => setState(() {
                    _at = i;
                    // A tap on a video plays it, so nothing there could bring
                    // a hidden bar back.
                    if (items[i].isVideo) _barShown = true;
                  }),
                  itemCount: items.length,
                  itemBuilder: (_, i) => Semantics(
                    image: !items[i].isVideo,
                    label: mediaLabel(items, i),
                    child: items[i].isVideo
                        ? _VideoPage(item: items[i], current: i == _at)
                        : _PhotoPage(
                            item: items[i],
                            onTap: () => setState(() => _barShown = !_barShown),
                            onZoom: (zoomed) {
                              if (zoomed != _zoomed) {
                                setState(() => _zoomed = zoomed);
                              }
                            },
                          ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: IgnorePointer(
                ignoring: !_barShown,
                child: AnimatedOpacity(
                  key: const Key('viewer-bar'),
                  opacity: _barShown && _pull == 0 ? 1 : 0,
                  duration: const Duration(milliseconds: 160),
                  child: _Bar(
                    who: m.from == widget.selfUsername
                        ? 'You'
                        : displayNameFor(
                            ref.watch(profileStoreProvider),
                            m.from,
                          ),
                    detail: [
                      '${dayLabel(ts, now: DateTime.now())} '
                          '${clockTime(ts, use24h: use24h)}',
                      if (items.length > 1) '${_at + 1} of ${items.length}',
                    ].join(' · '),
                    saving: _saving,
                    onSave: () => unawaited(_save(items[_at])),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Close, who and when, save: on a shade so they read over any photo.
class _Bar extends StatelessWidget {
  const _Bar({
    required this.who,
    required this.detail,
    required this.saving,
    required this.onSave,
  });

  final String who;
  final String detail;
  final bool saving;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Colors.black87, Colors.transparent],
      ),
    ),
    child: SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 4, 20),
        child: Row(
          children: [
            IconButton(
              tooltip: 'Close',
              color: Colors.white,
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.of(context).pop(),
            ),
            Expanded(
              child: Column(
                children: [
                  Text(
                    who,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Save to Photos',
              color: Colors.white,
              icon: saving
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.download_rounded),
              onPressed: saving ? null : onSave,
            ),
          ],
        ),
      ),
    ),
  );
}

class _PhotoPage extends StatefulWidget {
  const _PhotoPage({
    required this.item,
    required this.onTap,
    required this.onZoom,
  });

  final AttachmentDescriptor item;
  final VoidCallback onTap;
  final ValueChanged<bool> onZoom;

  @override
  State<_PhotoPage> createState() => _PhotoPageState();
}

class _PhotoPageState extends State<_PhotoPage> {
  final _zoom = TransformationController();
  Offset _tapped = Offset.zero;

  static const _doubleTapZoom = 2.5;

  /// The most a photo is decoded at, each way. Plenty to zoom into, where a
  /// 48 megapixel original would take 190 MB of memory, times three pages.
  static const _maxDecode = 3000;

  @override
  void initState() {
    super.initState();
    _zoom.addListener(() => widget.onZoom(_isZoomed));
  }

  bool get _isZoomed => _zoom.value.getMaxScaleOnAxis() > 1.01;

  @override
  void dispose() {
    _zoom.dispose();
    super.dispose();
  }

  void _onDoubleTap() {
    const by = _doubleTapZoom - 1;
    _zoom.value = _isZoomed
        ? Matrix4.identity()
        // Keeps the tapped point where it is.
        : (Matrix4.identity()
            ..translateByDouble(-_tapped.dx * by, -_tapped.dy * by, 0, 1)
            ..scaleByDouble(_doubleTapZoom, _doubleTapZoom, 1, 1));
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.item;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onDoubleTapDown: (t) => _tapped = t.localPosition,
      onDoubleTap: _onDoubleTap,
      child: InteractiveViewer(
        transformationController: _zoom,
        maxScale: 6,
        child: MediaFile(
          item: d,
          builder: (_, media) => _Loading(
            media: media,
            what: 'photo',
            child: Stack(
              fit: StackFit.expand,
              children: [
                // The chat's own sharp-enough version, until the real one.
                if (d.width > 0 && d.height > 0)
                  Center(
                    child: AspectRatio(
                      aspectRatio: d.width / d.height,
                      child: ChatPhoto(d),
                    ),
                  ),
                if (media.file case final file?)
                  Image(
                    image: ResizeImage(
                      FileImage(file),
                      width: _maxDecode,
                      height: _maxDecode,
                      policy: ResizeImagePolicy.fit,
                    ),
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    filterQuality: FilterQuality.medium,
                    // The chat's version stays visible underneath.
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _VideoPage extends StatefulWidget {
  const _VideoPage({required this.item, required this.current});
  final AttachmentDescriptor item;

  /// On screen now. A neighbor waits: a video can be 256 MB.
  final bool current;

  @override
  State<_VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<_VideoPage> {
  late var _wanted = widget.current;

  @override
  void didUpdateWidget(_VideoPage old) {
    super.didUpdateWidget(old);
    if (widget.current) _wanted = true;
  }

  @override
  Widget build(BuildContext context) => MediaFile(
    item: _wanted ? widget.item : null,
    builder: (_, media) => switch (media.file) {
      final file? => VideoView(file: file, playing: widget.current),
      null => _Loading(
        media: media,
        what: 'video',
        child: Center(
          child: AspectRatio(
            aspectRatio: widget.item.width > 0 && widget.item.height > 0
                ? widget.item.width / widget.item.height
                : 16 / 9,
            child: ChatPhoto(widget.item),
          ),
        ),
      ),
    },
  );
}

/// [child] with a spinner while its file downloads, or a way to try again.
class _Loading extends StatelessWidget {
  const _Loading({
    required this.media,
    required this.what,
    required this.child,
  });

  final MediaFileState media;
  final String what;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      child,
      if (media.downloading)
        const Center(
          child: SizedBox.square(
            dimension: 34,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              color: Colors.white,
            ),
          ),
        ),
      if (media.retry case final retry?)
        Center(
          child: Container(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
            decoration: BoxDecoration(
              color: Colors.black54,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  "Couldn't load this $what.",
                  style: const TextStyle(color: Colors.white),
                ),
                TextButton(
                  onPressed: retry,
                  child: const Text(
                    'Try again',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
    ],
  );
}
