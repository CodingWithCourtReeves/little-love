import '../attachment/attachment_descriptor.dart';
import '../conversation/link_preview.dart';
import '../conversation/message_content.dart';
import '../conversation/reply_ref.dart';

/// `read` means the partner has opened the chat and seen this message (the
/// double-heart state); it only ever applies to my own outgoing messages.
enum SendStatus { sent, sending, failed, read }

class Msg {
  Msg({
    required this.id,
    required this.from,
    required this.to,
    required this.body,
    required this.ts,
    this.replayed = false,
    this.clientMsgId,
    this.sendStatus = SendStatus.sent,
    this.attachment,
    this.album = const [],
    this.linkPreview,
    this.reactions = const {},
    this.callOutcome,
    this.edited = false,
    this.replyTo,
    this.channelUpdate,
    this.unsupportedBody,
  });

  final String id;
  final String from;
  final String to;

  /// Plain text Day-1a/b; a base64 ciphertext envelope Day-1c.
  /// At the Dart layer in Day-1a we treat it as opaque string.
  final String body;
  final DateTime ts;
  final bool replayed;

  /// Set on optimistic local inserts. Null for messages constructed straight
  /// from a server frame for a peer.
  final String? clientMsgId;

  final SendStatus sendStatus;

  /// Present when this message carries a `kind:"file"` attachment instead of
  /// (or alongside) text. Holds the per-file key + metadata + inline thumb.
  final AttachmentDescriptor? attachment;

  /// Every photo and video of a group sent together (`kind:"photos"`), in
  /// order; [attachment] is then the first of them. Empty for anything else.
  final List<AttachmentDescriptor> album;

  /// The photos and videos this message shows: the [album], or the one
  /// [attachment]. Empty for text and voice memos.
  List<AttachmentDescriptor> get media => album.isNotEmpty
      ? album
      : [if (attachment case final a? when !a.isAudio) a];

  /// Present when a text message carried a link preview (see [LinkPreview]).
  /// Rides inside the encrypted body, like [attachment].
  final LinkPreview? linkPreview;

  /// Reactions on this message, keyed by reactor username → emoji. Applied from
  /// inbound `kind:"reaction"` messages (see [MessageStore.applyReaction]); not
  /// part of the wire/persisted form of this message — reactions replay as
  /// their own messages.
  ///
  /// A reaction on a later photo of an [album] has its own key
  /// ([reactionKey]); read them with [reactionsOn].
  final Map<String, String> reactions;

  /// Whether the server has it, so both phones know it by [id]. Until then
  /// nothing can point at it: a reaction or a quote would name an id the
  /// partner has never seen.
  bool get isConfirmed =>
      sendStatus == SendStatus.sent || sendStatus == SendStatus.read;

  /// This message as it is in [messages] now, across the swap of its local id
  /// for the server's. Null once it is gone.
  Msg? liveIn(List<Msg> messages) {
    for (final m in messages) {
      if (m.id == id) return m;
      if (clientMsgId != null && m.clientMsgId == clientMsgId) return m;
    }
    return null;
  }

  /// The [reactions] key for [username]'s reaction on photo [photo]. The first
  /// photo keeps the plain username, as every stored reaction already has. `#`
  /// can't occur in a username (server/src/accounts.rs `username_ok`).
  static String reactionKey(String username, int photo) =>
      photo == 0 ? username : '$username#$photo';

  /// The username and photo in a [reactionKey].
  static (String, int) parseReactionKey(String key) => switch (key.split('#')) {
    [final who, final photo, ...] => (who, int.tryParse(photo) ?? -1),
    _ => (key, 0),
  };

  /// Username to emoji for the reactions on photo [photo] (0 for any message
  /// that isn't a group).
  Map<String, String> reactionsOn(int photo) => {
    for (final MapEntry(:key, :value) in reactions.entries)
      if (parseReactionKey(key) case (final who, final on) when on == photo)
        who: value,
  };

  /// Set when this message is a call-log entry (`kind:"call"`): the call outcome
  /// — completed | missed | declined | cancelled | busy | failed. Drives a
  /// distinct call-row UI (missed/declined render in red). Ingest-time only,
  /// like [attachment]; re-derived from the body on the server replay.
  final String? callOutcome;

  /// True once this text message has been edited by its author (drives the
  /// "edited" marker). Applied from inbound `kind:"edit"` messages (see
  /// [MessageStore.applyEdit]); like [reactions] it is not part of the wire/
  /// persisted form of the *message* — edits replay as their own messages.
  final bool edited;

  /// Set when this message is a reply quoting an earlier one; carried inside
  /// the encrypted body (like [linkPreview]/[attachment]) and persisted in the
  /// local cache. The UI renders a quote header from it (see [ReplyRef]).
  final ReplyRef? replyTo;

  /// Set when this row is a channel picture/name change (`kind:"channel_update"`).
  /// Rendered as a timeline event; the row [body] is `''` so it is never
  /// FTS-indexed.
  final ChannelUpdateContent? channelUpdate;

  /// Raw decrypted plaintext of a message this build can't render (a newer
  /// `kind`). Kept so a later build can re-decode it; the row is hidden.
  final String? unsupportedBody;

  /// A centred timeline row (call log, channel change) rather than a bubble.
  bool get isTimelineEvent => callOutcome != null || channelUpdate != null;

  /// Not rendered at all (see [unsupportedBody]).
  bool get isHidden => unsupportedBody != null;

  factory Msg.fromJson(Map<String, Object?> json) {
    return Msg(
      id: json['id'] as String,
      from: json['from'] as String,
      to: json['to'] as String,
      body: json['body'] as String,
      ts: DateTime.parse(json['ts'] as String).toUtc(),
      replayed: (json['replayed'] as bool?) ?? false,
    );
  }

  Map<String, Object?> toJson() {
    final m = <String, Object?>{
      'type': 'msg',
      'id': id,
      'from': from,
      'to': to,
      'body': body,
      'ts': ts.toUtc().toIso8601String(),
    };
    if (replayed) m['replayed'] = true;
    return m;
  }

  Msg copyWith({
    String? id,
    String? clientMsgId,
    SendStatus? sendStatus,
    AttachmentDescriptor? attachment,
    List<AttachmentDescriptor>? album,
    LinkPreview? linkPreview,
    Map<String, String>? reactions,
    String? callOutcome,
    bool? edited,
    ReplyRef? replyTo,
    ChannelUpdateContent? channelUpdate,
    String? unsupportedBody,
  }) {
    return Msg(
      id: id ?? this.id,
      from: from,
      to: to,
      body: body,
      ts: ts,
      replayed: replayed,
      clientMsgId: clientMsgId ?? this.clientMsgId,
      sendStatus: sendStatus ?? this.sendStatus,
      attachment: attachment ?? this.attachment,
      album: album ?? this.album,
      linkPreview: linkPreview ?? this.linkPreview,
      reactions: reactions ?? this.reactions,
      callOutcome: callOutcome ?? this.callOutcome,
      edited: edited ?? this.edited,
      replyTo: replyTo ?? this.replyTo,
      channelUpdate: channelUpdate ?? this.channelUpdate,
      unsupportedBody: unsupportedBody ?? this.unsupportedBody,
    );
  }
}

class Hello {
  Hello({required this.since});
  final DateTime since;

  Map<String, Object?> toJson() => {
    'type': 'hello',
    'since': since.toUtc().toIso8601String(),
  };
}
