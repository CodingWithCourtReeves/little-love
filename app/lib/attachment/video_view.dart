import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

/// Plays a decrypted video [file] with its controls. Starts by itself when it
/// comes on screen, and pauses when it leaves ([playing]).
class VideoView extends StatefulWidget {
  const VideoView({super.key, required this.file, required this.playing});
  final File file;
  final bool playing;

  @override
  State<VideoView> createState() => _VideoViewState();
}

class _VideoViewState extends State<VideoView> {
  late final _video = VideoPlayerController.file(widget.file);
  var _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      await _video.initialize();
      if (!mounted) return;
      setState(() {});
      if (widget.playing) await _video.play();
    } catch (_) {
      // Don't spin forever if AVFoundation can't open the file.
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void didUpdateWidget(VideoView old) {
    super.didUpdateWidget(old);
    if (old.playing == widget.playing || !_video.value.isInitialized) return;
    widget.playing ? _resumeOrRestart(_video) : _video.pause();
  }

  @override
  void dispose() {
    _video.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return const Center(
        child: Text(
          "Can't play this video.",
          style: TextStyle(color: Colors.white70, fontSize: 14),
        ),
      );
    }
    if (!_video.value.isInitialized) {
      return const Center(
        child: CircularProgressIndicator(color: Colors.white),
      );
    }
    return _controls(_video);
  }

  /// Video surface plus controls: tap to play/pause, a centered play badge when
  /// paused, and a bottom bar with a play/pause button, a scrubbable progress
  /// slider, and elapsed/total time. `video_player`'s `VideoPlayer` is only the
  /// raw surface, so the controls are built here.
  Widget _controls(VideoPlayerController v) {
    return Stack(
      alignment: Alignment.center,
      children: [
        GestureDetector(
          onTap: () => setState(
            () => v.value.isPlaying ? v.pause() : _resumeOrRestart(v),
          ),
          child: Center(
            child: AspectRatio(
              aspectRatio: v.value.aspectRatio,
              child: VideoPlayer(v),
            ),
          ),
        ),
        ValueListenableBuilder<VideoPlayerValue>(
          valueListenable: v,
          builder: (_, val, _) => IgnorePointer(
            child: AnimatedOpacity(
              opacity: val.isPlaying ? 0.0 : 1.0,
              duration: const Duration(milliseconds: 180),
              child: Container(
                width: 66,
                height: 66,
                decoration: const BoxDecoration(
                  color: Color(0x66000000),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow_rounded,
                  color: Colors.white,
                  size: 46,
                ),
              ),
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Container(
            padding: EdgeInsets.fromLTRB(
              8,
              8,
              12,
              16 + MediaQuery.paddingOf(context).bottom,
            ),
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0x00000000), Color(0xB3000000)],
              ),
            ),
            child: ValueListenableBuilder<VideoPlayerValue>(
              valueListenable: v,
              builder: (_, val, _) => Row(
                children: [
                  IconButton(
                    icon: Icon(
                      val.isPlaying ? Icons.pause : Icons.play_arrow,
                      color: Colors.white,
                    ),
                    onPressed: () => setState(
                      () => val.isPlaying ? v.pause() : _resumeOrRestart(v),
                    ),
                  ),
                  Expanded(
                    child: VideoProgressIndicator(
                      v,
                      allowScrubbing: true,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      colors: const VideoProgressColors(
                        playedColor: Colors.white,
                        bufferedColor: Color(0x55FFFFFF),
                        backgroundColor: Color(0x33FFFFFF),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '${_fmt(val.position)} / ${_fmt(val.duration)}',
                    style: const TextStyle(color: Colors.white, fontSize: 11),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  // Tapping play after the clip ended should restart from the beginning.
  void _resumeOrRestart(VideoPlayerController v) {
    if (v.value.position >= v.value.duration) {
      v.seekTo(Duration.zero);
    }
    v.play();
  }

  static String _fmt(Duration d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.inMinutes)}:${two(d.inSeconds % 60)}';
  }
}
