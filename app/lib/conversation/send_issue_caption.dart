import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../theme/app_palette.dart';
import '../wire/live_connection.dart';
import 'chat_separator.dart';

/// How long a send can show the in-flight clock before its run gets a caption
/// saying so. Long enough to cover a slow link-preview fetch (capped at 7s) plus
/// a reconnect, short enough that a stalled send doesn't look fine forever.
const stuckSendAfter = Duration(seconds: 20);

/// The one caption under a run of my messages that has a send problem: a
/// failed send, or one stuck in flight past [stuckSendAfter]. Tapping it, or
/// the run's bubble, retries the run's failed sends (handled by the page).
///
/// Sits on a pill, like [ChatSeparator] and for the same reason: no single
/// text color is readable on the bare wallpaper.
///
/// There is no delivery ACK besides the server's echo, and a send stays in the
/// persistent outbox until that echo arrives, so a stuck send is **not**
/// flipped to failed: it will still go out on its own. The copy says what is
/// actually happening instead. Offline, both cases just wait for the socket
/// (the outbox drains on reconnect).
///
/// A stuck send is deliberately **not** retryable: the server doesn't dedupe
/// on `client_msg_id`, so re-sending one that is merely slow would deliver it
/// twice.
///
/// Watches the connection itself (rather than the page doing it) so only a
/// run with a problem rebuilds when the socket flaps.
class SendIssueCaption extends ConsumerWidget {
  const SendIssueCaption({super.key, required this.failed});

  /// True when the run holds a failed send; false when it's only stuck.
  final bool failed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final online = ref.watch(connectionUpProvider);
    final palette = context.palette;
    final quietFill = palette.bgSurface.withValues(
      alpha: ChatSeparator.scrimAlpha,
    );
    final (text, color, fill) = switch ((online, failed)) {
      (false, _) => (
        'Waiting for connection',
        palette.separatorText,
        quietFill,
      ),
      (true, true) => (
        "Couldn't send · tap to retry",
        palette.onDestructiveFill,
        palette.destructiveFill,
      ),
      (true, false) => ('Still sending…', palette.separatorText, quietFill),
    };
    return Padding(
      padding: const EdgeInsets.only(right: 16, top: 4, bottom: 2),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: fill,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          text,
          key: const Key('send-issue-caption'),
          style: TextStyle(color: color, fontSize: 11),
        ),
      ),
    );
  }
}
