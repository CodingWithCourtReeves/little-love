import 'dart:convert';

import '../attachment/attachment_descriptor.dart';
import '../channel/channel_picture.dart';
import '../wire/frames.dart';
import 'link_preview.dart';
import 'reply_ref.dart';

/// Parse the optional `replyTo` quote reference shared by the renderable
/// content kinds (text/file/audio). Absent or malformed → null.
ReplyRef? _replyOf(Map<String, Object?> j) {
  final r = j['replyTo'];
  return r is Map ? ReplyRef.fromJson(Map<String, Object?>.from(r)) : null;
}

/// Parse a `channel_update` picture. Anything malformed or unrecognised is an
/// [UnknownPicture] rather than a throw, so a newer build can't break decode.
ChannelPicture _pictureOf(Object? pic) {
  if (pic is! Map) return const UnknownPicture({});
  final map = Map<String, Object?>.from(pic);
  try {
    return ChannelPicture.fromJson(map);
  } on FormatException {
    return UnknownPicture(map);
  } on TypeError {
    return UnknownPicture(map);
  }
}

/// The decrypted plaintext layer of a message (spec §3). Versioned so future
/// kinds can be added. Text and file are the only kinds in this iteration.
sealed class MessageContent {
  const MessageContent();

  String encode();

  /// Whether the partner's phone counts this as an unread message, only tells
  /// them about it, or stays quiet. Call log rows and channel changes are
  /// timeline events, not conversation turns.
  SendNotify get notify => switch (this) {
    TextContent() ||
    FileContent() ||
    PhotosContent() ||
    AudioContent() => SendNotify.message,
    ReactionContent(:final emoji) =>
      emoji.isEmpty ? SendNotify.silent : SendNotify.reaction,
    DeleteContent() ||
    EditContent() ||
    CallContent() ||
    ChannelUpdateContent() => SendNotify.silent,
    // Never sent by this build; only ever received.
    UnsupportedContent() => SendNotify.message,
  };

  /// Decode a decrypted plaintext string. Any string that is not a valid v1
  /// envelope is treated as legacy/plain text (back-compat with pre-envelope
  /// sends and with the cannot-decrypt sentinel, which renders as text).
  static MessageContent decode(String raw) {
    try {
      final j = jsonDecode(raw);
      if (j is Map<String, Object?> && j['v'] == 1) {
        switch (j['kind']) {
          case 'file':
            final cap = j['caption'] as String?;
            return FileContent(
              AttachmentDescriptor.fromJson(j),
              caption: (cap == null || cap.isEmpty) ? null : cap,
              replyTo: _replyOf(j),
            );
          case 'photos':
            return PhotosContent._decode(j) ?? UnsupportedContent(raw);
          case 'audio':
            final cap = j['caption'] as String?;
            return AudioContent(
              AttachmentDescriptor.fromJson(j),
              caption: (cap == null || cap.isEmpty) ? null : cap,
              replyTo: _replyOf(j),
            );
          case 'reaction':
            return ReactionContent(
              targetId: (j['target'] as String?) ?? '',
              emoji: (j['emoji'] as String?) ?? '',
              photo: photoIndexOf(j['photo']),
            );
          case 'delete':
            return DeleteContent(targetId: (j['target'] as String?) ?? '');
          case 'edit':
            final p = j['preview'];
            return EditContent(
              targetId: (j['target'] as String?) ?? '',
              text: (j['text'] as String?) ?? '',
              preview: p is Map
                  ? LinkPreview.fromJson(Map<String, Object?>.from(p))
                  : null,
            );
          case 'call':
            return CallContent(
              callId: (j['call_id'] as String?) ?? '',
              outcome: (j['outcome'] as String?) ?? 'completed',
              durationS: (j['duration_s'] as num?)?.toInt() ?? 0,
              video: j['video'] == true,
              startedAt:
                  DateTime.tryParse(
                    (j['started_at'] as String?) ?? '',
                  )?.toUtc() ??
                  DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            );
          case 'channel_update':
            final pic = j['picture'];
            return ChannelUpdateContent(
              picture: pic == null ? null : _pictureOf(pic),
              name: j['name'] as String?,
            );
          case 'text':
            final p = j['preview'];
            return TextContent(
              (j['text'] as String?) ?? '',
              preview: p is Map
                  ? LinkPreview.fromJson(Map<String, Object?>.from(p))
                  : null,
              replyTo: _replyOf(j),
            );
        }
        // A v1 envelope of a kind this build doesn't know (from a newer app).
        return UnsupportedContent(raw);
      }
    } catch (_) {
      // fall through to plain-text
    }
    return TextContent(raw);
  }
}

class TextContent extends MessageContent {
  const TextContent(this.text, {this.preview, this.replyTo});
  final String text;

  /// Optional link preview fetched by the sender for the first URL in [text]
  /// and carried inside the encrypted body (see [LinkPreview]). Null when there
  /// is no link, or the fetch found nothing usable.
  final LinkPreview? preview;

  /// Set when this text is a reply quoting an earlier message (see [ReplyRef]).
  final ReplyRef? replyTo;

  @override
  String encode() => jsonEncode({
    'v': 1,
    'kind': 'text',
    'text': text,
    if (preview != null) 'preview': preview!.toJson(),
    if (replyTo != null) 'replyTo': replyTo!.toJson(),
  });
}

/// A reaction to another message in the room. It is delivered as an ordinary
/// E2EE message (fanned out per recipient) referencing the target's server
/// message id; the receiver applies it onto the target instead of rendering a
/// bubble, so reactions never appear in the timeline or bump unread state. An
/// empty [emoji] removes this sender's reaction (toggle off).
class ReactionContent extends MessageContent {
  const ReactionContent({
    required this.targetId,
    required this.emoji,
    this.photo = 0,
  });
  final String targetId;
  final String emoji;

  /// Which photo of a group this is on; 0 for any other message.
  final int photo;

  @override
  String encode() => jsonEncode({
    'v': 1,
    'kind': 'reaction',
    'target': targetId,
    'emoji': emoji,
    if (photo > 0) 'photo': photo,
  });
}

/// An unsend ("delete for everyone"): removes the message identified by
/// [targetId] from every member's timeline. Delivered as an ordinary E2EE
/// message (fanned out per recipient) referencing the target's server message
/// id; the receiver applies it as a tombstone instead of rendering a bubble,
/// so it never appears in the timeline. The server keeps the original row, but
/// it replays after the target, so each side re-applies the tombstone on
/// reconnect — no separate persistence needed.
class DeleteContent extends MessageContent {
  const DeleteContent({required this.targetId});
  final String targetId;

  @override
  String encode() => jsonEncode({'v': 1, 'kind': 'delete', 'target': targetId});
}

/// An edit of a previously sent text message: replaces the body (and any link
/// preview) of the message identified by [targetId] with [text]/[preview].
/// Delivered as an ordinary E2EE message (fanned out per recipient) referencing
/// the target's server message id; the receiver applies it onto the target
/// instead of rendering a bubble, so it never appears in the timeline. Only the
/// target's author may edit it — the receiver enforces this on the apply path
/// (both partners share the room key, so either side could craft this frame
/// naming any id). The server keeps the original row + the edit; the edit
/// replays after its target, so each side re-applies it on reconnect — no
/// separate persistence needed. Text messages only.
class EditContent extends MessageContent {
  const EditContent({required this.targetId, required this.text, this.preview});
  final String targetId;
  final String text;

  /// Re-fetched link preview for the first URL in the edited [text] (or null if
  /// the edit removed the URL), carried in the encrypted body like
  /// [TextContent.preview].
  final LinkPreview? preview;

  @override
  String encode() => jsonEncode({
    'v': 1,
    'kind': 'edit',
    'target': targetId,
    'text': text,
    if (preview != null) 'preview': preview!.toJson(),
  });
}

/// A call-log entry — the record of a completed/missed/declined call. Emitted
/// as an ordinary E2EE message through the existing send path when a call ends,
/// so it persists, syncs, badges, and replays with zero new server storage. The
/// receiver renders a call row (direction relative to `from`) and dedupes by
/// [callId] so a both-sides-emit race collapses to one entry.
class CallContent extends MessageContent {
  const CallContent({
    required this.callId,
    required this.outcome,
    required this.durationS,
    required this.startedAt,
    this.video = false,
  });

  final String callId;

  /// One of: completed, missed, declined, cancelled, busy, failed.
  final String outcome;

  /// Connected duration in seconds (0 for unconnected calls).
  final int durationS;

  /// Whether this was a video call (vs audio). Absent on the wire for audio
  /// calls (v1-compatible — older entries read as audio).
  final bool video;
  final DateTime startedAt;

  @override
  String encode() => jsonEncode({
    'v': 1,
    'kind': 'call',
    'call_id': callId,
    'outcome': outcome,
    'duration_s': durationS,
    if (video) 'video': true,
    'started_at': startedAt.toUtc().toIso8601String(),
  });
}

class FileContent extends MessageContent {
  const FileContent(this.descriptor, {this.caption, this.replyTo});
  final AttachmentDescriptor descriptor;

  /// Optional text sent alongside the file, drawn in a bubble of its own under
  /// the picture. One message with the file, so it is one unread. Null/empty
  /// when the attachment has no caption.
  final String? caption;

  /// Set when this attachment is a reply quoting an earlier message.
  final ReplyRef? replyTo;

  @override
  String encode() => jsonEncode({
    'v': 1,
    'kind': 'file',
    if (caption != null && caption!.isNotEmpty) 'caption': caption,
    if (replyTo != null) 'replyTo': replyTo!.toJson(),
    ...descriptor.toJson(),
  });
}

/// Photos and videos sent together: one message, so one unread and one
/// notification. One on its own is a [FileContent].
class PhotosContent extends MessageContent {
  const PhotosContent(this.items, {this.caption, this.replyTo});

  static const maxItems = maxPhotosPerMessage;

  /// In the order they were picked. Never empty.
  final List<AttachmentDescriptor> items;
  final String? caption;
  final ReplyRef? replyTo;

  /// Null when [j] has no usable items, so the caller can keep the raw message
  /// hidden instead of showing its JSON (keys included) as text.
  static PhotosContent? _decode(Map<String, Object?> j) {
    try {
      final items = [
        for (final i in j['items'] as List)
          AttachmentDescriptor.fromJson(Map<String, Object?>.from(i as Map)),
      ];
      if (items.isEmpty) return null;
      final cap = j['caption'] as String?;
      return PhotosContent(
        items,
        caption: (cap == null || cap.isEmpty) ? null : cap,
        replyTo: _replyOf(j),
      );
    } on TypeError {
      return null;
    }
  }

  @override
  String encode() => jsonEncode({
    'v': 1,
    'kind': 'photos',
    'items': [for (final d in items) d.toJson()],
    if (caption != null && caption!.isNotEmpty) 'caption': caption,
    if (replyTo != null) 'replyTo': replyTo!.toJson(),
  });
}

/// A voice memo. Same wire shape as [FileContent] but rendered as an audio
/// player bubble. The [AttachmentDescriptor] carries the AAC `.m4a` blob key,
/// per-file key, duration, and the 64-peak waveform. Full audio bytes live in
/// R2; only the descriptor rides in the encrypted body.
class AudioContent extends MessageContent {
  const AudioContent(this.descriptor, {this.caption, this.replyTo});
  final AttachmentDescriptor descriptor;
  final String? caption;

  /// Set when this voice memo is a reply quoting an earlier message.
  final ReplyRef? replyTo;

  @override
  String encode() => jsonEncode({
    'v': 1,
    'kind': 'audio',
    if (caption != null && caption!.isNotEmpty) 'caption': caption,
    if (replyTo != null) 'replyTo': replyTo!.toJson(),
    ...descriptor.toJson(),
  });
}

/// A change to the channel's picture or name. Delivered as an ordinary E2EE
/// message; exactly one of [picture] / [name] is set.
class ChannelUpdateContent extends MessageContent {
  const ChannelUpdateContent({this.picture, this.name});
  final ChannelPicture? picture;
  final String? name;

  @override
  String encode() => jsonEncode({
    'v': 1,
    'kind': 'channel_update',
    if (picture != null) 'picture': picture!.toJson(),
    if (name != null) 'name': name,
  });
}

/// A v1 envelope whose kind this build doesn't recognise. Keeps the raw
/// plaintext so it can be persisted and re-decoded by a newer build.
class UnsupportedContent extends MessageContent {
  const UnsupportedContent(this.raw);
  final String raw;

  @override
  String encode() => raw;
}
