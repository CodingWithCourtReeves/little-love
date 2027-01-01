import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../conversation/message_db.dart';
import '../conversation/message_store.dart';
import '../diagnostics/crash_reporting.dart';
import '../wire/frames.dart';
import '../wire/live_connection.dart';

/// Tells the server what has been read, and keeps telling it until it says it
/// knows. The state is what is still waiting: room id → the newest message id
/// read there.
///
/// A `MarkRead` sent once is lost when there is no connection, or when one
/// drops with the frame in flight. The server then keeps counting the messages
/// as unread, and every later push carries that count. So a read is saved
/// ([MessageDb.savePendingRead]) until an [UnreadFrame] confirms it, and sent
/// again on every new connection, after a relaunch included.
class ReadReportNotifier extends Notifier<Map<String, String>> {
  /// Newest id received per room, whether or not the chat shows a row for it.
  /// Reactions, edits and unsends have none, and a build that doesn't label
  /// its sends leaves the server counting them.
  final Map<String, String> _received = {};

  /// Newest id per room the server has confirmed, so it isn't reported again.
  final Map<String, String> _confirmed = {};

  LiveConnection? _conn;
  bool _disposed = false;

  /// Completes once the reads saved by an earlier run are in the state.
  late Future<void> loaded;

  @override
  Map<String, String> build() {
    _disposed = false;
    // Riverpod keeps this object when the provider is invalidated (sign-out).
    _received.clear();
    _confirmed.clear();
    ref.onDispose(() => _disposed = true);
    ref.listen<AsyncValue<LiveConnection>>(liveConnectionProvider, (_, next) {
      // An error (signed out) can still carry the old, dead connection.
      final conn = next.hasError ? null : next.valueOrNull;
      if (identical(conn, _conn)) return;
      _conn = conn;
      _sendAll();
    });
    final now = ref.read(liveConnectionProvider);
    _conn = now.hasError ? null : now.valueOrNull;
    loaded = _load();
    return const {};
  }

  Future<void> _load() async {
    try {
      final db = await ref.read(messageDbProvider.future);
      final saved = await db.pendingReads();
      if (_disposed || saved.isEmpty) return;
      final merged = {...saved};
      state.forEach((room, id) {
        final old = merged[room];
        if (old == null || id.compareTo(old) > 0) merged[room] = id;
      });
      state = Map.unmodifiable(merged);
      _sendAll();
    } catch (e, st) {
      // Reads made from here on are still reported, just not across a relaunch.
      if (!_disposed) reportFault(e, st, context: 'pending_reads_load');
    }
  }

  /// Note that [id] arrived in [roomId]. Reading the chat then covers it, even
  /// if it has no row.
  void received(String roomId, String id) {
    final old = _received[roomId];
    if (old == null || id.compareTo(old) > 0) _received[roomId] = id;
  }

  /// Everything received in [roomId] so far has been read.
  void report(String roomId) {
    final upTo = _newest(roomId);
    if (upTo == null) return;
    final confirmed = _confirmed[roomId];
    if (confirmed != null && upTo.compareTo(confirmed) <= 0) return;
    if (state[roomId] != upTo) {
      state = Map.unmodifiable({...state, roomId: upTo});
      _persist((db) => db.savePendingRead(roomId, upTo));
    }
    _send(roomId, upTo);
  }

  /// The newest server id known in [roomId]. Ids are ULIDs, which sort by time.
  String? _newest(String roomId) {
    String? newest = _received[roomId];
    void consider(String? id) {
      if (id == null) return;
      final n = newest;
      if (n == null || id.compareTo(n) > 0) newest = id;
    }

    for (final m in ref.read(messageStoreProvider(roomId))) {
      // A message still being sent has a UUID for an id, which sorts after
      // every ULID and would mark messages nobody has seen.
      if (m.id != m.clientMsgId) consider(m.id);
    }
    consider(ref.read(messageStoreProvider(roomId).notifier).deletedForMeUpTo);
    return newest;
  }

  /// The server has saved that [roomId] is read up to [upTo].
  void confirmed(String roomId, String upTo) {
    final old = _confirmed[roomId];
    if (old == null || upTo.compareTo(old) > 0) _confirmed[roomId] = upTo;
    _persist((db) => db.removePendingRead(roomId, upTo));
    final waiting = state[roomId];
    if (waiting == null || waiting.compareTo(upTo) > 0) return;
    state = Map.unmodifiable({...state}..remove(roomId));
  }

  /// Drop everything about a deleted channel. Its saved read goes with
  /// [MessageDb.purgeRoom].
  void forget(String roomId) {
    _received.remove(roomId);
    _confirmed.remove(roomId);
    if (!state.containsKey(roomId)) return;
    state = Map.unmodifiable({...state}..remove(roomId));
  }

  /// Send [roomId]'s waiting read again, if there is one: the server just
  /// counted the room without having confirmed it.
  void resend(String roomId) {
    final upTo = state[roomId];
    if (upTo != null) _send(roomId, upTo);
  }

  void _sendAll() => state.forEach(_send);

  void _send(String roomId, String upTo) =>
      _conn?.send(MarkReadFrame(roomId: roomId, upToMessageId: upTo).toJson());

  void _persist(Future<void> Function(MessageDb db) write) {
    unawaited(
      ref
          .read(messageDbProvider.future)
          .then(write)
          .catchError(
            (Object e, StackTrace st) =>
                reportFault(e, st, context: 'pending_reads_save'),
          ),
    );
  }
}

final readReportProvider =
    NotifierProvider<ReadReportNotifier, Map<String, String>>(
      ReadReportNotifier.new,
    );
