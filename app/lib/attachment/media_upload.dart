import '../conversation/message_content.dart';
import '../conversation/reply_ref.dart';
import '../wire/message.dart';
import 'attachment_descriptor.dart';

/// Photos and videos on their way out: sent by the user, not yet all in the
/// bucket. Kept in [MessageDb] so closing the app loses nothing, and turned
/// into an ordinary outbox send once every item is up.
///
/// An item still waiting [AttachmentDescriptor.isLocal]; one that is up has
/// its real bucket key.
class MediaUpload {
  const MediaUpload({
    required this.clientMsgId,
    required this.roomId,
    required this.createdAt,
    required this.items,
    this.caption,
    this.replyTo,
    this.failed = false,
  });

  final String clientMsgId;
  final String roomId;
  final DateTime createdAt;
  final List<AttachmentDescriptor> items;
  final String? caption;
  final ReplyRef? replyTo;

  /// Waiting for the user to tap retry, not for a connection.
  final bool failed;

  /// The message this becomes.
  MessageContent get content => items.length == 1
      ? FileContent(items.single, caption: caption, replyTo: replyTo)
      : PhotosContent(items, caption: caption, replyTo: replyTo);

  /// Inverse of [content], for reading a stored row back. Null if it holds
  /// anything but photos.
  static MediaUpload? fromContent(
    MessageContent content, {
    required String clientMsgId,
    required String roomId,
    required DateTime createdAt,
    required bool failed,
  }) {
    final (items, caption, replyTo) = switch (content) {
      FileContent(:final descriptor, :final caption, :final replyTo) => (
        [descriptor],
        caption,
        replyTo,
      ),
      PhotosContent(:final items, :final caption, :final replyTo) => (
        items,
        caption,
        replyTo,
      ),
      _ => (const <AttachmentDescriptor>[], null, null),
    };
    if (items.isEmpty) return null;
    return MediaUpload(
      clientMsgId: clientMsgId,
      roomId: roomId,
      createdAt: createdAt,
      items: items,
      caption: caption,
      replyTo: replyTo,
      failed: failed,
    );
  }

  MediaUpload copyWith({List<AttachmentDescriptor>? items, bool? failed}) =>
      MediaUpload(
        clientMsgId: clientMsgId,
        roomId: roomId,
        createdAt: createdAt,
        items: items ?? this.items,
        caption: caption,
        replyTo: replyTo,
        failed: failed ?? this.failed,
      );

  /// The message in the chat while this is on its way.
  Msg toMsg(String me) => Msg(
    id: clientMsgId,
    from: me,
    to: roomId,
    body: caption ?? '',
    ts: createdAt,
    clientMsgId: clientMsgId,
    sendStatus: failed ? SendStatus.failed : SendStatus.sending,
    attachment: items.first,
    album: items.length > 1 ? items : const [],
    replyTo: replyTo,
  );
}
