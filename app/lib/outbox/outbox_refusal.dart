import '../conversation/message_store.dart';
import '../wire/message.dart';
import 'outbox_store.dart';

/// Show a send as failed because the server refused it with [code], or would.
///
/// The row stays in the outbox so "tap to retry" has something to send, and
/// carries the refusal so the bubble still reads as failed after a restart
/// (see [OutboxRow.refused]). Without this the bubble says "Still sending…"
/// forever: a refused send is never echoed.
///
/// No-op when the outbox has no row for [clientMsgId] (already echoed or
/// cancelled). A reaction, edit or unsend has no bubble of its own, so for
/// those only the row changes.
Future<void> refuseOutboxSend({
  required OutboxStore store,
  required MessageStore Function(String roomId) messages,
  required String clientMsgId,
  required String code,
}) async {
  final row = await store.lookup(clientMsgId);
  if (row == null) return;
  await store.markAttempt(
    clientMsgId,
    error: '${OutboxRow.refusedPrefix}$code',
  );
  messages(row.roomId).updateStatus(clientMsgId, SendStatus.failed);
}
