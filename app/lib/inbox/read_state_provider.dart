import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app_lock/looking.dart';
import '../conversation/message_store.dart';
import '../diagnostics/crash_reporting.dart';
import '../identity/providers.dart';
import '../wire/live_connection.dart';
import 'inbox_state.dart';
import 'read_report.dart';
import 'server_unread.dart';

/// In-memory + persisted map of roomId → last-read message timestamp.
/// Hydrated from [ReadStateStore] on first build; every [markRead] writes
/// through to disk so the marker survives app restarts.
class ReadStateNotifier extends Notifier<Map<String, DateTime>> {
  /// False until the saved markers are in [state]. A save before then would
  /// replace the file with only the rooms marked so far, losing the rest.
  bool _loaded = false;

  /// A mark landed before the load finished, so the merged result needs saving.
  bool _savePending = false;

  /// Set once this notifier is replaced (sign-out), so a load finishing late
  /// can't write the previous account's markers back after they were cleared.
  bool _disposed = false;

  @override
  Map<String, DateTime> build() {
    ref.onDispose(() => _disposed = true);
    // Hydrate asynchronously; until the file loads we treat everything as
    // unmarked (conservative: shows unread rather than hiding it).
    unawaited(_hydrate());
    return const {};
  }

  Future<void> _hydrate() async {
    final store = ref.read(readStateStoreProvider);
    var loaded = const <String, DateTime>{};
    try {
      loaded = await store.load();
    } catch (e, st) {
      // Unreadable is treated like empty, so marks still work and get saved.
      reportFault(e, st, context: 'read_state_load');
    }
    if (_disposed) return;
    _loaded = true;
    // Per-room newest wins. A mark made during the load is usually newer, but a
    // server-supplied one ([markRead] with `at`) can be older than the file.
    final merged = {...loaded};
    state.forEach((room, ts) {
      final saved = merged[room];
      if (saved == null || ts.isAfter(saved)) merged[room] = ts;
    });
    if (merged.isNotEmpty) state = Map.unmodifiable(merged);
    if (_savePending) _save();
  }

  void markRead(String roomId, {DateTime? at}) {
    final ts = (at ?? DateTime.now().toUtc());
    final existing = state[roomId];
    if (existing != null && !ts.isAfter(existing)) return;
    final next = Map<String, DateTime>.from(state)..[roomId] = ts;
    state = Map.unmodifiable(next);
    if (_loaded) {
      _save();
    } else {
      _savePending = true;
    }
  }

  /// Write through; fire-and-forget is fine: the in-memory state is the source
  /// of truth for this session, and the server restores it on the next connect
  /// if this write is lost.
  void _save() {
    _savePending = false;
    unawaited(
      ref.read(readStateStoreProvider).save(state).catchError((
        Object e,
        StackTrace st,
      ) {
        reportFault(e, st, context: 'read_state_save');
      }),
    );
  }

  /// Drop [roomId]'s marker (a deleted channel), writing through like
  /// [markRead]. No-op if it has none.
  void forget(String roomId) {
    if (!state.containsKey(roomId)) return;
    state = Map.unmodifiable(Map<String, DateTime>.from(state)..remove(roomId));
    ref.read(readStateStoreProvider).save(state);
  }
}

final readStateProvider =
    NotifierProvider<ReadStateNotifier, Map<String, DateTime>>(
      ReadStateNotifier.new,
    );

/// True iff [roomId] has a message newer than its last-read marker (or any
/// message at all when there is no marker yet).
final roomUnreadProvider = Provider.family<bool, String>((ref, roomId) {
  final messages = ref.watch(messageStoreProvider(roomId));
  if (messages.isEmpty) return false;
  final newest = messages
      .map((m) => m.ts)
      .reduce((a, b) => a.isAfter(b) ? a : b);
  final lastRead = ref.watch(readStateProvider)[roomId];
  if (lastRead == null) return true;
  return newest.isAfter(lastRead);
});

/// True iff any room the user is in — other than [excludeRoomId] — is unread.
/// Used for the header pill's "unread elsewhere" dot. Takes a single
/// [String] key (not a list) so the family caches/reuses scopes correctly;
/// the room set is derived internally from [inboxStateProvider].
final anyUnreadProvider = Provider.family<bool, String>((ref, excludeRoomId) {
  final rooms = ref.watch(inboxStateProvider).rooms;
  for (final r in rooms) {
    if (r.roomId == excludeRoomId) continue;
    if (ref.watch(roomUnreadProvider(r.roomId))) return true;
  }
  return false;
});

/// Unread incoming messages in one room: the server's count
/// ([serverUnreadProvider]), the same one a push puts on the badge, or 0 once
/// the room has been read but the server hasn't confirmed it yet
/// ([readReportProvider]). Until the
/// server has sent one, counted here: my partner's messages newer than the
/// room's last-read marker (all of them when there is no marker yet). Call-log
/// rows don't count: like reactions and edits they aren't conversation turns
/// (REVIEW.md, "Non-timeline kinds ... don't bump unread"). The app-icon
/// badge ([totalUnreadProvider]), the conversation back-button badge
/// ([unreadElsewhereCountProvider]) and the home row's count all sum this, so
/// those three never disagree. (The older yes/no [roomUnreadProvider] uses a
/// looser rule and drives none of them.) Keyed by the (me, roomId) record so the family caches per
/// room.
final roomUnreadCountProvider =
    Provider.family<int, ({String me, String roomId})>((ref, key) {
      final counted = ref.watch(
        serverUnreadProvider.select((counts) => counts[key.roomId]),
      );
      if (counted != null) {
        final readWaiting = ref.watch(
          readReportProvider.select((reads) => reads.containsKey(key.roomId)),
        );
        return readWaiting ? 0 : counted;
      }
      final marker = ref.watch(
        readStateProvider.select((markers) => markers[key.roomId]),
      );
      var count = 0;
      for (final m in ref.watch(messageStoreProvider(key.roomId))) {
        if (m.from == key.me || m.isTimelineEvent) continue;
        if (marker == null || m.ts.isAfter(marker)) count++;
      }
      return count;
    });

/// Total unread incoming messages across all rooms — drives the app-icon badge.
/// Sums [roomUnreadCountProvider] over every room. Keyed by username so the
/// family caches correctly.
final totalUnreadProvider = Provider.family<int, String>((ref, selfUsername) {
  var total = 0;
  for (final r in ref.watch(inboxStateProvider).rooms) {
    total += ref.watch(
      roomUnreadCountProvider((me: selfUsername, roomId: r.roomId)),
    );
  }
  return total;
});

/// [totalUnreadProvider] while it can be trusted, null otherwise: someone is
/// looking, the phone is connected, and the server has sent every room's count
/// since both became true. The app-icon badge waits for this; at any other time
/// the pushes own it. Launching used to set it to 0 before the chats had
/// loaded, which also emptied Notification Center.
final knownTotalUnreadProvider = Provider.family<int?, String>((
  ref,
  selfUsername,
) {
  if (!ref.watch(lookingProvider)) return null;
  // While reconnecting, the connection provider still holds the dead one.
  if (!ref.watch(connectionUpProvider)) return null;
  if (!ref.watch(inboxSyncedProvider)) return null;
  final fresh = ref.watch(freshUnreadProvider);
  for (final r in ref.watch(inboxStateProvider).rooms) {
    if (!fresh.contains(r.roomId)) return null;
  }
  return ref.watch(totalUnreadProvider(selfUsername));
});

/// Count of unread incoming messages in rooms *other than [roomId]*. Drives the
/// conversation back-button badge — "while I'm in this thread, how many messages
/// are waiting in my other threads." Excludes the user's own ([me]) messages and
/// the named room (the conversation passes its own id, so the room you're in
/// never counts even before its auto-read lands). Keyed by the (me, roomId)
/// record so the family caches per conversation.
///
/// Deliberately does *not* watch `activeRoomProvider`: the conversation clears
/// that on dispose, which would dirty this provider during teardown and leave a
/// pending refresh. Taking the room id as a parameter sidesteps that entirely.
final unreadElsewhereCountProvider =
    Provider.family<int, ({String me, String roomId})>((ref, key) {
      var total = 0;
      for (final r in ref.watch(inboxStateProvider).rooms) {
        if (r.roomId == key.roomId) continue;
        total += ref.watch(
          roomUnreadCountProvider((me: key.me, roomId: r.roomId)),
        );
      }
      return total;
    });
