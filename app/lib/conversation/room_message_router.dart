import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app_lock/looking.dart';
import '../attachment/attachment_descriptor.dart';
import '../attachment/attachment_download.dart';
import '../audio/message_feedback.dart';
import '../calling/call_controller.dart';
import '../calling/call_log.dart';
import '../channel/channel_picture.dart';
import '../channel/channel_update_sender.dart';
import '../channel/pending_channel_actions.dart';
import '../diagnostics/crash_reporting.dart';
import '../identity/current_identity.dart';
import '../identity/providers.dart';
import '../inbox/active_room_provider.dart';
import '../inbox/inbox_state.dart';
import '../inbox/read_report.dart';
import '../inbox/read_state_provider.dart';
import '../inbox/select_room.dart';
import '../inbox/room.dart';
import '../inbox/room_deletion_events.dart';
import '../inbox/room_removal.dart';
import '../inbox/server_unread.dart';
import '../outbox/outbox_refusal.dart';
import '../outbox/outbox_store.dart';
import '../pairing/encryption.dart';
import '../profile/profile_publish_cache.dart';
import '../profile/profile_service.dart';
import '../profile/profile_store.dart';
import '../push/push_registration.dart';
import '../wire/frames.dart';
import '../wire/live_connection.dart';
import '../wire/message.dart';
import 'incoming_banner_provider.dart';
import 'love_tap.dart';
import 'message_content.dart';
import 'message_db.dart';
import 'message_store.dart';
import 'presence_state.dart';
import 'room_hydration_state.dart';
import 'room_key_cache.dart';
import 'typing_state.dart';

/// Listens to the live WSS connection and dispatches v0.3 room-phase frames
/// into the inbox + per-room message stores. Auto-subscribes to each room as
/// it appears so the server starts replay + live delivery.
class RoomMessageRouter {
  RoomMessageRouter({required this.ref});

  /// Move to [next], the live socket (null when there isn't one). Runs in the
  /// same turn the connection provider notifies, like [CallController], so this
  /// router is already listening when the socket hands over its buffered frames.
  /// Idempotent for the same socket: a reconnect's loading state still carries
  /// the old one. Resets what was per-socket: the server sends the room list
  /// again on a new socket, and rooms must be re-subscribed from it.
  void attach(LiveConnection? next) {
    // A connection made while signing out still belongs to the old account.
    if (_stopped) _refused = next ?? _refused;
    if (identical(next, _refused)) next = null;
    if (identical(next, _conn)) return;
    unawaited(_sub?.cancel());
    _cancelMarkReadTimers();
    _subscribed.clear();
    _live.clear();
    ref.read(serverUnreadProvider.notifier).expire();
    _conn = next;
    _sub = next?.incoming.listen(_receive);
  }

  /// Stop handling messages (sign-out), and return once nothing here can save
  /// one any more, so a wipe after it misses nothing. [start] ends it.
  Future<void> stop() async {
    _stopped = true;
    attach(_conn);
    await idle();
    _unsaved.clear();
    _caughtUp.clear();
  }

  /// Returns once no frame is being handled.
  @visibleForTesting
  Future<void> idle() async {
    while (_handling.isNotEmpty) {
      await Future.wait([..._handling]);
    }
  }

  /// Follow connections again, from the next new one: the one it was stopped on
  /// has lost frames, and belongs to the account that signed out.
  void start() => _stopped = false;

  bool _stopped = false;

  /// The last connection seen while stopped; never followed again.
  LiveConnection? _refused;

  /// Frames being handled right now, for [stop] to wait for.
  final Set<Future<void>> _handling = {};

  Future<void> _receive(RoomServerFrame f) async {
    // A partner's photo can take a minute to download, too long to hold up a
    // sign-out. It is only kept in memory, and the download itself saves
    // nothing once the cache is wiped.
    if (f is ProfileFrame) return _onFrame(f);
    final done = Completer<void>();
    _handling.add(done.future);
    try {
      await _onFrame(f);
    } finally {
      _handling.remove(done.future);
      done.complete();
    }
  }

  final Ref ref;
  LiveConnection? _conn;
  StreamSubscription<RoomServerFrame>? _sub;
  final Set<String> _subscribed = {};

  /// Rooms whose Subscribe has gone out on [_conn].
  final Set<String> _live = {};
  // Per-room debounce for the "viewing this room → tell the server I've read up
  // to the latest message" frame. Coalesces a replay burst into a single
  // MarkRead and rechecks selection when it fires (so it survives the
  // cold-launch race where messages replay just before the room auto-selects).
  final Map<String, Timer> _markReadDebounce = {};

  /// Rooms deleted this session. A frame for one that arrives after its
  /// `RoomDeleted` (a typing ping or receipt already in flight) is dropped,
  /// so it can't re-create the room's state.
  final Set<String> _deletedRooms = {};

  /// Content being applied right now, per room. A deletion waits for these
  /// before purging, so a write that got past the [_deletedRooms] check
  /// before the deletion can't land after the wipe.
  final Map<String, Set<Future<void>>> _applying = {};

  /// The last message in line per room, see [_inTurn].
  final Map<String, Future<void>> _turns = {};

  /// Ids the server replayed that aren't saved here, per room: one being
  /// handled, or one that couldn't be. The room's high-water mark stays before
  /// them, so they are asked for again.
  final Map<String, Set<String>> _unsaved = {};

  /// How far each room's high-water mark has moved in this run of the app.
  final Map<String, String> _caughtUp = {};

  /// Run [work] once everything before it in [roomId] is done. Messages are
  /// handled in the order the server sent them, or a reaction could look for
  /// its message before that one is saved, and be lost.
  Future<void> _inTurn(String roomId, Future<void> Function() work) async {
    final before = _turns[roomId];
    final done = Completer<void>();
    _turns[roomId] = done.future;
    await before;
    try {
      await work();
    } finally {
      if (identical(_turns[roomId], done.future)) _turns.remove(roomId);
      done.complete();
    }
  }

  /// The room a room-scoped frame names, for the [_deletedRooms] check.
  /// Frames that never name a deleted room (room lists, profiles, calls,
  /// grants) map to null.
  static String? _roomOf(RoomServerFrame f) => switch (f) {
    RoomRenamedFrame(:final roomId) ||
    MemberLeftFrame(:final roomId) ||
    MessageFrame(:final roomId) ||
    ReadFrame(:final roomId) ||
    UnreadFrame(:final roomId) ||
    TypingFrame(:final roomId) => roomId,
    _ => null,
  };

  /// Someone is looking at the app again. Pushes may have moved the badge while
  /// they weren't, and iOS can be slow to say that the connection died, so no
  /// count from before is trusted: subscribe again, which ends with the room's
  /// count.
  void onLooking() {
    ref.read(serverUnreadProvider.notifier).expire();
    for (final roomId in [..._live]) {
      unawaited(
        _sendSubscribe(roomId).catchError(
          (Object e, StackTrace st) =>
              reportFault(e, st, context: 'resubscribe'),
        ),
      );
    }
    // What arrived in the open chat in the meantime is on screen now.
    final open = ref.read(activeRoomProvider);
    if (open != null) markRoomRead(ref, open);
  }

  void _scheduleMarkRead(String roomId) {
    _markReadDebounce[roomId]?.cancel();
    _markReadDebounce[roomId] = Timer(const Duration(milliseconds: 400), () {
      _markReadDebounce.remove(roomId);
      if (ref.read(activeRoomProvider) == roomId) {
        markRoomRead(ref, roomId);
      }
    });
  }

  Future<void> _onFrame(RoomServerFrame f) async {
    final scoped = _roomOf(f);
    if (scoped != null && _deletedRooms.contains(scoped)) return;
    switch (f) {
      case RoomsFrame(:final rooms):
        // This router outlives sockets, so the awaits below can resume after
        // [attach] has moved on. A stale list stops there: the new socket sends
        // its own, possibly for a different account after a sign-out.
        final socket = _conn;
        final mapped = rooms
            .map(
              (r) => Room(
                roomId: r.roomId,
                name: r.name,
                members: r.members,
                createdAt: r.createdAt,
              ),
            )
            .toList(growable: false);
        // Publish the list before any await: frames are handled concurrently,
        // and the ones the server sends right behind Rooms (the partner's
        // Profile, Presence) look their room up in the inbox. Publishing after
        // a db read drops them.
        ref.read(inboxStateProvider.notifier).setRooms(mapped);
        // A channel deleted while this phone was offline is simply missing
        // from the list: wipe what's left of it here, before hydration.
        await _sweepDeletedRooms(mapped);
        // Load every room's local history before the inbox reads as synced,
        // so the home list's first frame already has each row's preview and
        // the channels in activity order: no "No messages yet" flash and no
        // rows reordering as rooms load one by one. A db that won't open is
        // reported and the inbox still syncs, as it did before.
        for (final r in mapped) {
          try {
            await _hydrate(r.roomId);
          } catch (e, st) {
            reportFault(e, st, context: 'room_hydrate');
          }
        }
        if (!identical(socket, _conn)) return;
        // The authoritative room list has landed and loaded — the inbox is now
        // synced, so an empty list reads as "unpaired" rather than "still
        // loading".
        ref.read(inboxSyncedProvider.notifier).state = true;
        for (final r in mapped) {
          if (!identical(socket, _conn)) return;
          await _subscribe(r.roomId);
        }
        // Re-assert my own profile to the partner now that the room list (and
        // thus the couple room) is known. Covers a pre-pairing edit and every
        // reconnect; idempotent + latest-wins on the receiver. Reuses the cached
        // avatar descriptor, so no photo re-upload.
        unawaited(
          _republishMyProfile().catchError(
            (Object e, StackTrace st) =>
                reportFault(e, st, context: 'profile_republish'),
          ),
        );

      case RoomCreatedFrame(:final roomId, :final name, :final members):
        _upsertRoom(roomId, name, members);
        await _subscribe(roomId);
        final choice = ref
            .read(pendingChannelActionsProvider)
            .takeCreated(name);
        if (choice != null) unawaited(_applyCreatedPicture(roomId, choice));

      case InviteConsumedFrame(:final roomId, :final name, :final members):
        _upsertRoom(roomId, name, members);
        await _subscribe(roomId);

      case RoomRenamedFrame(:final roomId, :final name):
        ref.read(inboxStateProvider.notifier).renameRoom(roomId, name);
        if (ref.read(pendingChannelActionsProvider).takeRename(roomId, name)) {
          unawaited(_sendRenameLine(roomId, name));
        }

      case MemberLeftFrame(:final roomId, :final username):
        ref.read(inboxStateProvider.notifier).removeMember(roomId, username);
        ref.read(roomKeyCacheProvider).invalidate(roomId);

      case RoomDeletedFrame(:final roomId, :final deletedBy):
        await applyDeletion(roomId, deletedBy: deletedBy);

      case MessageFrame():
        await _ingestMessage(f);

      case ReadFrame(:final roomId, :final messageIds):
        ref.read(messageStoreProvider(roomId).notifier).markRead(messageIds);
        unawaited(_persistRead(messageIds));

      case ReadMarkerFrame(:final roomId, :final readUpTo):
        // The server's record of what I've read repairs a lost local marker.
        // [ReadStateNotifier.markRead] only ever moves a marker forward. No
        // MarkRead back: this says nothing about what's on screen now.
        ref.read(readStateProvider.notifier).markRead(roomId, at: readUpTo);

      case UnreadFrame(:final roomId, :final count, :final readUpTo):
        // The count first: confirming the read uncovers it.
        ref.read(serverUnreadProvider.notifier).set(roomId, count);
        final report = ref.read(readReportProvider.notifier);
        if (readUpTo != null) report.confirmed(roomId, readUpTo);
        // Something in the open chat still counts, such as a reaction from a
        // build that doesn't label them, which came in before this session.
        if (count > 0 && ref.read(activeRoomProvider) == roomId) {
          markRoomRead(ref, roomId);
        } else if (readUpTo == null) {
          report.resend(roomId);
        }

      case TypingFrame(:final roomId, :final typing):
        // 1:1 rooms: the only other member is the partner, so a relayed Typing
        // frame is always "the partner is typing" in this room.
        ref.read(typingProvider(roomId).notifier).setTyping(typing);

      case PresenceFrame(:final user, :final online, :final lastSeen):
        // Server-authoritative partner online/offline + last-seen, keyed by
        // username. `lastSeen` is set only when offline.
        ref
            .read(presenceProvider(user).notifier)
            .set(online, lastSeen: lastSeen);

      case ProfileFrame():
        await _ingestProfile(f);

      case RoomErrorFrame(:final code, :final clientMsgId?):
        reportFault(
          StateError('server refused a send: $code'),
          StackTrace.current,
          context: 'send_refused',
        );
        await refuseOutboxSend(
          store: await ref.read(outboxStoreProvider.future),
          messages: (roomId) => ref.read(messageStoreProvider(roomId).notifier),
          clientMsgId: clientMsgId,
          code: code,
        );

      case InviteCreatedFrame():
      case RoomErrorFrame():
      case UploadGrantedFrame():
      case DownloadGrantedFrame():
      case CallTurnGrantFrame():
      case CallInviteFrame():
      case CallAnswerFrame():
      case CallIceFrame():
      case CallHangupFrame():
        // Owned by LivePairingTransport / attachment upload+download flows /
        // the call controller (which subscribes to call frames directly).
        break;
    }
  }

  /// Decrypt a relayed partner profile and apply it to the ProfileStore. The
  /// pairwise key is salted by the canonical couple-room id (see [coupleRoomFor]),
  /// so we resolve the same room the publisher used. A Profile can arrive before
  /// the room list reconciles; if so we drop it — the connect-time replay (and
  /// any later live publish) re-delivers it once the room is present.
  Future<void> _ingestProfile(ProfileFrame f) async {
    final account = await ref.read(accountProvider.future);
    if (account == null) return;
    final room = coupleRoomFor(
      ref.read(inboxStateProvider).rooms,
      account.username,
    );
    if (room == null) return;
    final me = await ref.read(currentIdentityProvider.future);
    final store = ref.read(profileStoreProvider);
    await handleIncomingProfile(
      f,
      coupleRoom: room,
      me: me,
      selfUsername: account.username,
      cache: ref.read(roomKeyCacheProvider),
      store: store,
      receivedAt: DateTime.now().toUtc(),
    );
    // Fetch + decrypt the partner's avatar blob (named by the descriptor) so the
    // room list / chat header can render it. Cached by blob key, so an unchanged
    // avatar resolves instantly on a reconnect.
    final descriptor = store.forUsername(f.user)?.avatar;
    final conn = _conn;
    if (descriptor != null && conn != null) {
      try {
        final file = await fetchAndDecrypt(conn: conn, descriptor: descriptor);
        store.setAvatarFile(f.user, file);
      } catch (_) {
        // Best-effort: keep the initials fallback if the blob can't be fetched.
      }
    }
  }

  Room? _roomById(String roomId) {
    for (final r in ref.read(inboxStateProvider).rooms) {
      if (r.roomId == roomId) return r;
    }
    return null;
  }

  /// Sends the picture picked in the new-channel sheet, now that the server
  /// has confirmed the room. The sender reports its own failures.
  Future<void> _applyCreatedPicture(
    String roomId,
    ChannelPictureChoice choice,
  ) async {
    try {
      final account = await ref.read(accountProvider.future);
      final room = _roomById(roomId);
      if (account == null || room == null) return;
      await ref
          .read(channelUpdateSenderProvider)
          .applyChoice(
            room: room,
            selfUsername: account.username,
            choice: choice,
          );
    } catch (e, st) {
      reportFault(e, st, context: 'channel_created_picture');
    }
  }

  /// Sends "renamed the channel to X" once the server confirmed my rename.
  Future<void> _sendRenameLine(String roomId, String name) async {
    try {
      final account = await ref.read(accountProvider.future);
      final room = _roomById(roomId);
      if (account == null || room == null) return;
      await ref
          .read(channelUpdateSenderProvider)
          .sendRenameLine(
            room: room,
            selfUsername: account.username,
            name: name,
          );
    } catch (e, st) {
      reportFault(e, st, context: 'channel_rename_line');
    }
  }

  /// Apply the deletion of [roomId] by [deletedBy] on this phone: announce it,
  /// take it out of the inbox, end a call in it, and wipe its data once any
  /// write already under way for it has finished. Runs for `RoomDeleted`,
  /// and for my own delete of a room the server says is already gone. Once
  /// per room per session.
  Future<void> applyDeletion(String roomId, {required String deletedBy}) async {
    if (!_deletedRooms.add(roomId)) return;
    var name = '';
    for (final r in ref.read(inboxStateProvider).rooms) {
      if (r.roomId == roomId) name = r.name;
    }
    // Announce before hiding: HomeScreen closes an open chat on either, and
    // only the announcement can say who deleted it.
    ref
        .read(roomDeletionsProvider.notifier)
        .emit(
          RoomDeletion(roomId: roomId, roomName: name, deletedBy: deletedBy),
        );
    // Hide before ending a call: with the room gone from the inbox, the
    // hangup's call log has no room to be queued for.
    hideRoom(ref, roomId);
    _endCallIn(roomId);
    _subscribed.remove(roomId);
    _markReadDebounce.remove(roomId)?.cancel();
    for (final work in [...?_applying.remove(roomId)]) {
      try {
        await work;
      } catch (_) {
        // Reported by the frame's own handler; here it only has to end.
      }
    }
    _forgetCatchUp(roomId);
    await purgeRoomLocally(ref, roomId);
    // The purge forgot the published avatar (it may have lived in this
    // room); re-assert the profile so it lands in a room that exists.
    unawaited(
      _republishMyProfile().catchError(
        (Object e, StackTrace st) =>
            reportFault(e, st, context: 'profile_republish'),
      ),
    );
  }

  /// Wipe local rooms the server no longer lists (deleted while offline),
  /// including queued sends for a room with no cached history (they'd fail
  /// with `UnknownRoom` on every connect). Never on an empty list: an old
  /// server sends one when its room query fails, and the sweep would wipe
  /// drafts, unsent sends and Delete for Me ids that can't be rebuilt. A
  /// current server drops the connection instead, so a non-empty list is
  /// complete; it isn't checked for the partner chat, which an old build let
  /// couples rename.
  Future<void> _sweepDeletedRooms(List<Room> listed) async {
    if (listed.isEmpty) return;
    final known = {for (final r in listed) r.roomId};
    try {
      final db = await ref.read(messageDbProvider.future);
      final outbox = await ref.read(outboxStoreProvider.future);
      final local = {
        ...await db.roomIds(),
        for (final row in await outbox.pending()) row.roomId,
      };
      for (final id in local) {
        if (known.contains(id)) continue;
        // In turn: a message still being saved would bring its mark back.
        await _inTurn(id, () async {
          _forgetCatchUp(id);
          await purgeRoomLocally(ref, id);
        });
      }
    } catch (e, st) {
      reportFault(e, st, context: 'room_sweep');
    }
  }

  /// End a call ringing or connected in a room that was just deleted. Only
  /// when the call controller already exists: if nothing created it, there's
  /// no call.
  void _endCallIn(String roomId) {
    if (!ref.exists(callControllerProvider)) return;
    final calls = ref.read(callControllerProvider);
    if (calls.roomId != roomId) return;
    unawaited(
      calls
          .hangup(reason: 'room_deleted')
          .catchError(
            (Object e, StackTrace st) =>
                reportFault(e, st, context: 'room_delete_call'),
          ),
    );
  }

  /// Re-publish my own profile (display name + cached avatar) to my partner on
  /// connect. No-ops before pairing or when nothing has been set.
  Future<void> _republishMyProfile() async {
    final account = await ref.read(accountProvider.future);
    if (account == null) return;
    if (account.displayName == null && account.avatarPath == null) return;
    final conn = ref.read(liveConnectionProvider).valueOrNull;
    final rooms = ref.read(inboxStateProvider).rooms;
    final room = coupleRoomFor(rooms, account.username);
    if (conn == null || room == null) return;
    final cache = ref.read(profilePublishCacheProvider);
    // Upload the avatar on connect if it hasn't landed yet (e.g. the upload
    // failed earlier on a flaky connection). This is the stable post-connect
    // window, so a previously-stuck photo finally syncs here. Best-effort: fall
    // back to whatever's cached if this attempt also fails.
    AttachmentDescriptor? avatar;
    try {
      avatar = await ensureAvatarUploaded(
        conn: conn,
        room: room,
        avatarPath: account.avatarPath,
        cache: cache,
      );
    } catch (_) {
      avatar = await cache.avatar();
      // I have a photo but neither it nor a cached copy is reachable (a
      // channel delete forgets the cache). Publishing now would tell my
      // partner I removed it; keep their last copy until a later connect.
      if (avatar == null) return;
    }
    final me = await ref.read(currentIdentityProvider.future);
    await assembleAndPublishProfile(
      conn: conn,
      rooms: rooms,
      selfUsername: account.username,
      displayName: account.displayName,
      me: me,
      keyCache: ref.read(roomKeyCacheProvider),
      avatar: avatar,
      avatarKey: avatar?.blobKey,
    );
  }

  /// Fire-and-forget, so it reports its own failure. The in-memory rows have
  /// already flipped, and read state is re-sent on the next connect.
  Future<void> _persistRead(List<String> ids) async {
    try {
      final db = await ref.read(messageDbProvider.future);
      await db.markRead(ids);
    } catch (e, st) {
      reportFault(e, st, context: 'persist_read');
    }
  }

  void _upsertRoom(String roomId, String name, List<Member> members) {
    final current = ref.read(inboxStateProvider).rooms.toList();
    current.removeWhere((r) => r.roomId == roomId);
    current.add(
      Room(
        roomId: roomId,
        name: name,
        members: members,
        createdAt: DateTime.now().toUtc(),
      ),
    );
    ref.read(inboxStateProvider.notifier).setRooms(current);
  }

  /// Hydrate the in-memory store from the local projection so history is on
  /// screen instantly (and offline), then mark the room hydrated. Once per
  /// room: a reconnect's RoomsFrame doesn't reload over live state.
  Future<void> _hydrate(String roomId) async {
    if (_deletedRooms.contains(roomId)) return;
    if (ref.read(roomHydratedProvider(roomId))) return;
    final db = await ref.read(messageDbProvider.future);
    // Before the rows, see [MessageStore.seedChanges].
    final changes = await db.appliedChanges();
    final cached = await db.messagesFor(roomId);
    final deletedForMe = await db.deletedForMeIds();
    final unsentBy = await db.unsentBy();
    // Deleted while the history loaded: don't rebuild the purged store.
    if (_deletedRooms.contains(roomId)) return;
    final store = ref.read(messageStoreProvider(roomId).notifier);
    // Before Subscribe, so a replay can't bring back what was deleted, or an
    // older version of what was changed.
    store.seedDeletedForMe(deletedForMe);
    store.seedUnsent(unsentBy);
    store.seedChanges(changes);
    if (cached.isNotEmpty) {
      store.setAll([
        for (final m in cached)
          if (!m.isHidden) m,
      ]);
    }
    // A hidden row may be a kind this build now understands: re-decode it and
    // apply it as a replay. Rooms not yet known (no inbox entry) are skipped;
    // the row stays cached for the next hydrate.
    Room? room;
    for (final r in ref.read(inboxStateProvider).rooms) {
      if (r.roomId == roomId) room = r;
    }
    var reapplied = false;
    if (room != null) {
      for (final m in cached) {
        if (!m.isHidden) continue;
        final content = MessageContent.decode(m.unsupportedBody!);
        if (content is UnsupportedContent) continue;
        await _applyContent(
          MessageFrame(
            id: m.id,
            roomId: roomId,
            from: m.from,
            ts: m.ts,
            body: '',
            replayed: true,
          ),
          room,
          content,
        );
        reapplied = true;
      }
    }
    // And while a hidden row was re-applied.
    if (_deletedRooms.contains(roomId)) return;
    if (reapplied) {
      // Re-applied rows were appended; restore timeline order (stable on ties).
      final rows = [...ref.read(messageStoreProvider(roomId))];
      final order = {for (var i = 0; i < rows.length; i++) rows[i].id: i};
      rows.sort((a, b) {
        final c = a.ts.compareTo(b.ts);
        return c != 0 ? c : order[a.id]!.compareTo(order[b.id]!);
      });
      store.setAll(rows);
    }
    ref.read(roomHydratedProvider(roomId).notifier).markHydrated();
  }

  Future<void> _subscribe(String roomId) async {
    if (_deletedRooms.contains(roomId)) return;
    final socket = _conn;
    if (!_subscribed.add(roomId)) return;
    // Hydration MUST complete before the Subscribe is sent, so server replay
    // frames land on top of the hydrated buffer rather than racing it — the
    // server doesn't replay until it gets the Subscribe.
    await _hydrate(roomId);
    if (!identical(socket, _conn)) return;
    await _sendSubscribe(roomId);
  }

  Future<void> _sendSubscribe(String roomId) async {
    final socket = _conn;
    final db = await ref.read(messageDbProvider.future);
    // Resume from the local high-water-mark: the server replays only the delta
    // (null on first run → a full seed).
    final hwm = await db.highWaterMark(roomId);
    // The newest cached message may be a kind this build keeps hidden; reading
    // the chat covers it too.
    final report = ref.read(readReportProvider.notifier);
    if (hwm != null) report.received(roomId, hwm);
    // Before the server sends its count, which a read made offline overrules.
    await report.loaded;
    if (_deletedRooms.contains(roomId)) return;
    if (!identical(socket, _conn)) return;
    if (socket == null) return;
    _live.add(roomId);
    socket.send(SubscribeFrame(roomId: roomId, sinceMessageId: hwm).toJson());
  }

  Future<void> _ingestMessage(MessageFrame f) async {
    if (f.clientMsgId case final clientMsgId?) {
      // The server has it, so it must never be sent again. Not in turn: behind
      // a long catch-up, a lost connection would send it twice. If the app dies
      // before the message is saved, catching up brings it.
      final confirmed = _confirmSent(clientMsgId)..ignore();
      return _inTurn(f.roomId, () async {
        await confirmed;
        await _ingestContent(f);
      });
    }
    await _inTurn(f.roomId, () async {
      await _ingestContent(f);
      // Whatever it was, a row, a reaction, an edit or a kind this build can't
      // read, reading the chat covers it from now on. Not before: it may have
      // waited its turn, unseen.
      if (_deletedRooms.contains(f.roomId)) return;
      ref.read(readReportProvider.notifier).received(f.roomId, f.id);
    });
    if (_deletedRooms.contains(f.roomId)) return;
    // In the open chat it is read now. Otherwise the server could go on
    // counting it, and every push after would say so.
    if (f.replayed) {
      // Debounced, so a full replay burst sends one MarkRead.
      _scheduleMarkRead(f.roomId);
    } else if (ref.read(activeRoomProvider) == f.roomId) {
      markRoomRead(ref, f.roomId);
    }
  }

  /// My own message came back from the server: nothing may send it again. Its
  /// bubble stays as it is until its turn, which gives it its server id:
  /// "sent" offers Unsend and Edit, and those have to name it.
  Future<void> _confirmSent(String clientMsgId) async {
    try {
      // First: an upload left behind, with no outbox row, would be queued again.
      final db = await ref.read(messageDbProvider.future);
      await db.removeUpload(clientMsgId);
    } finally {
      final outbox = await ref.read(outboxStoreProvider.future);
      await outbox.remove(clientMsgId);
    }
  }

  /// Everything saved here of [roomId] is about to be wiped, so none of it
  /// counts as caught up on any more.
  void _forgetCatchUp(String roomId) {
    _unsaved.remove(roomId);
    _caughtUp.remove(roomId);
  }

  Future<void> _ingestContent(MessageFrame f) async {
    if (f.replayed) {
      // Asked for twice: subscribing again can happen while still catching up.
      final caughtUp = _caughtUp[f.roomId];
      if (caughtUp != null && f.id.compareTo(caughtUp) <= 0) return;
      _unsaved.putIfAbsent(f.roomId, () => {}).add(f.id);
    }
    final inbox = ref.read(inboxStateProvider);
    Room? room;
    for (final r in inbox.rooms) {
      if (r.roomId == f.roomId) {
        room = r;
        break;
      }
    }
    if (room == null) return;
    final sender = room.memberByUsername(f.from);
    if (sender == null) return;
    final me = await ref.read(currentIdentityProvider.future);
    final key = await ref
        .read(roomKeyCacheProvider)
        .getOrDeriveFor(
          roomId: room.roomId,
          peerX25519PubBase64: sender.x25519PubBase64,
          me: me,
        );
    final plaintext = await decryptIncoming(key, f.body);
    // A decrypt failure returns the sentinel; render it as text verbatim
    // rather than trying to parse it as an envelope.
    final content = plaintext == cannotDecryptSentinel
        ? const TextContent(cannotDecryptSentinel)
        : MessageContent.decode(plaintext);
    await _applyContent(f, room, content, catchingUp: f.replayed);
  }

  /// Everything after decrypt+decode: route [content] into the store and the
  /// local projection. Also used by [_hydrate] to re-apply a cached row whose
  /// kind an older build couldn't read. Tracked in [_applying] while it runs.
  ///
  /// [catchingUp]: the server replayed it, so the room's high-water mark can
  /// move to it once it and everything before it is saved.
  Future<void> _applyContent(
    MessageFrame f,
    Room room,
    MessageContent content, {
    bool catchingUp = false,
  }) async {
    Future<void> apply() async {
      final saved = await _applyContentNow(f, room, content);
      if (saved && catchingUp) await _caughtUpOn(f);
    }

    final work = apply();
    final inFlight = _applying.putIfAbsent(f.roomId, () => {})..add(work);
    try {
      await work;
    } finally {
      inFlight.remove(work);
    }
  }

  /// [f] is saved. Move the room's high-water mark to it, unless one before it
  /// isn't. The server replays in id order, and only from the mark on.
  Future<void> _caughtUpOn(MessageFrame f) async {
    final unsaved = _unsaved[f.roomId]?..remove(f.id);
    if (unsaved != null && unsaved.any((id) => id.compareTo(f.id) < 0)) return;
    final db = await ref.read(messageDbProvider.future);
    await db.advanceHighWaterMark(f.roomId, f.id);
    _caughtUp[f.roomId] = f.id;
  }

  /// False if nothing was done with it, because its room was deleted or the
  /// account is signing out.
  Future<bool> _applyContentNow(
    MessageFrame f,
    Room room,
    MessageContent content,
  ) async {
    final db = await ref.read(messageDbProvider.future);
    // The room may have been deleted while this frame awaited its decrypt
    // (it passed the guard in [_onFrame] first). Re-check after the last
    // await and before touching the store, which the purge just disposed.
    // Signing out needs no more than what is already being written.
    if (_stopped || _deletedRooms.contains(f.roomId)) return false;
    final store = ref.read(messageStoreProvider(f.roomId).notifier);
    // A reaction isn't a timeline bubble: apply it onto its target and stop.
    if (content is ReactionContent) {
      store.applyReaction(
        content.targetId,
        f.from,
        content.emoji,
        photo: content.photo,
        changeId: f.id,
      );
      // The partner's reaction landing live in the open room gets a light tap
      // timed to its pop-in (#77). Same live-partner test as the chime
      // below (`clientMsgId == null && !replayed`); taking a reaction away is
      // silent. My own reactions buzz on the tap, in the page.
      if (f.clientMsgId == null &&
          !f.replayed &&
          content.emoji.isNotEmpty &&
          ref.read(lookingProvider) &&
          ref.read(activeRoomProvider) == f.roomId) {
        ref.read(messageFeedbackProvider).reactionReceived();
      }
      await db.applyReaction(
        content.targetId,
        f.from,
        content.emoji,
        photo: content.photo,
        changeId: f.id,
      );
      return true;
    }
    // A kind this build doesn't understand: keep the raw plaintext hidden in the
    // cache so a newer build can re-decode it. Never enters the timeline.
    if (content is UnsupportedContent) {
      await db.upsert(
        Msg(
          id: f.id,
          from: f.from,
          to: f.roomId,
          body: '',
          ts: f.ts,
          replayed: f.replayed,
          unsupportedBody: content.raw,
        ),
        roomId: f.roomId,
      );
      return true;
    }
    // A channel update only means something in a channel. In the partner chat,
    // or with nothing to change, it renders no row.
    if (content is ChannelUpdateContent) {
      final account = await ref.read(accountProvider.future);
      final inChannel =
          account != null && room.shape(account.username) == RoomShape.chat;
      if (!inChannel || (content.picture == null && content.name == null)) {
        return true;
      }
    }
    // An unsend isn't a timeline bubble either: tombstone its target and stop.
    // Only the message's author may unsend it — `applyDelete` drops a delete
    // whose `requestedBy` doesn't match the target's author (a spoofed delete,
    // possible because both partners share the room key).
    if (content is DeleteContent) {
      store.applyDelete(content.targetId, requestedBy: f.from);
      await db.applyDelete(content.targetId, requestedBy: f.from);
      return true;
    }
    // An edit isn't a timeline bubble either: rewrite its target's text/preview
    // and stop. Only the message's author may edit it — `applyEdit` drops an edit
    // whose `requestedBy` doesn't match the target's author (a spoofed edit,
    // possible because both partners share the room key).
    if (content is EditContent) {
      store.applyEdit(
        content.targetId,
        requestedBy: f.from,
        text: content.text,
        preview: content.preview,
        changeId: f.id,
      );
      await db.applyEdit(
        content.targetId,
        requestedBy: f.from,
        text: content.text,
        preview: content.preview,
        changeId: f.id,
      );
      return true;
    }
    // `read` is only set on the sender's own self-copy that the partner has
    // seen; replay it as the double-heart state. Otherwise default sent.
    final sendStatus = f.read ? SendStatus.read : SendStatus.sent;
    final msg = switch (content) {
      TextContent(:final text, :final preview, :final replyTo) => Msg(
        id: f.id,
        from: f.from,
        to: f.roomId,
        body: text,
        ts: f.ts,
        replayed: f.replayed,
        sendStatus: sendStatus,
        linkPreview: preview,
        replyTo: replyTo,
      ),
      FileContent(:final descriptor, :final caption, :final replyTo) => Msg(
        id: f.id,
        from: f.from,
        to: f.roomId,
        body: caption ?? '',
        ts: f.ts,
        replayed: f.replayed,
        attachment: descriptor,
        sendStatus: sendStatus,
        replyTo: replyTo,
      ),
      PhotosContent(:final items, :final caption, :final replyTo) => Msg(
        id: f.id,
        from: f.from,
        to: f.roomId,
        body: caption ?? '',
        ts: f.ts,
        replayed: f.replayed,
        attachment: items.first,
        album: items,
        sendStatus: sendStatus,
        replyTo: replyTo,
      ),
      // Voice memos carry the audio descriptor (incl. waveform) as the
      // attachment, same as a file; the bubble renders it as a player.
      AudioContent(:final descriptor, :final caption, :final replyTo) => Msg(
        id: f.id,
        from: f.from,
        to: f.roomId,
        body: caption ?? '',
        ts: f.ts,
        replayed: f.replayed,
        attachment: descriptor,
        sendStatus: sendStatus,
        replyTo: replyTo,
      ),
      // A call-log entry renders as a (currently text-style) timeline row.
      CallContent(:final outcome, :final durationS, :final video) => Msg(
        id: f.id,
        from: f.from,
        to: f.roomId,
        body: callLogSummary(outcome, durationS, video: video),
        ts: f.ts,
        replayed: f.replayed,
        sendStatus: sendStatus,
        callOutcome: outcome,
      ),
      // Handled by the early returns above; here only for exhaustiveness.
      ReactionContent() => throw StateError('reaction handled above'),
      DeleteContent() => throw StateError('delete handled above'),
      EditContent() => throw StateError('edit handled above'),
      // A channel picture/name change is a body-less timeline event row.
      ChannelUpdateContent() => Msg(
        id: f.id,
        from: f.from,
        to: f.roomId,
        body: '',
        ts: f.ts,
        replayed: f.replayed,
        sendStatus: sendStatus,
        channelUpdate: content,
      ),
      UnsupportedContent() => throw StateError('unsupported handled above'),
    };
    // Live self-copy of our own message: swap the optimistic echo (keyed by
    // clientMsgId) for this authoritative row instead of appending a duplicate.
    if (f.clientMsgId != null) {
      store.reconcile(f.clientMsgId!, msg);
      await db.reconcile(f.clientMsgId!, msg);
    } else {
      // Sending ends typing: clear the partner's typing flag in the same
      // update that adds their message, so the typing bubble collapses and the
      // new bubble appears in one layout pass instead of two (the second being
      // a separately-timed Typing:false frame) — which read as a flash.
      // Not for a replayed one: it was sent before they started typing.
      if (!f.replayed) {
        ref.read(typingProvider(f.roomId).notifier).setTyping(false);
      }
      store.add(msg);
      await db.upsert(msg, roomId: f.roomId);
      // `clientMsgId == null && !replayed` is precisely a live partner message
      // (my own live self-copy always carries a clientMsgId, handled above;
      // replays are covered by the open trigger and must not spam a MarkRead
      // per row, nor pop a banner).
      if (!f.replayed) {
        if (ref.read(activeRoomProvider) == f.roomId) {
          // The chat is on screen: a gentle incoming chime + light haptic so a
          // message landing while you're reading registers without a banner. A
          // call-log entry (emitted when a call ends) is not a message to chime
          // about — same exclusion the banner makes below.
          // Nor is there anything to chime about while the app is in the
          // background: the notification makes its own sound.
          if (ref.read(lookingProvider) &&
              content is! CallContent &&
              content is! ChannelUpdateContent) {
            // A love tap (#76) arrives as a heartbeat instead of the light tap.
            // A quoted reply isn't one: it renders as a bubble, not the heart.
            final loveTap =
                content is TextContent &&
                content.replyTo == null &&
                isLoveTap(content.text);
            ref.read(messageFeedbackProvider).received(loveTap: loveTap);
          }
        } else if (content is! CallContent &&
            content is! ChannelUpdateContent) {
          // A live message in a room that isn't on screen: pop an in-app banner
          // so partner activity in another thread isn't invisible while you're
          // reading a different one. A call-log entry (emitted when a call ends)
          // is deliberately excluded — banner-ing "call ended" in another room
          // is just noise, not a message you need to go read.
          _showIncomingBanner(room, f, content);
        }
      }
    }
    return true;
  }

  /// Publish the "message arrived in another room" banner event. Called only on
  /// the live, non-active, partner-message path (reactions/deletes already
  /// returned; self-copies carry a clientMsgId and never reach here).
  void _showIncomingBanner(Room room, MessageFrame f, MessageContent content) {
    final preview = switch (content) {
      TextContent(:final text) => text,
      FileContent(:final caption) =>
        (caption != null && caption.isNotEmpty) ? caption : '📷 Photo',
      PhotosContent(:final caption, :final items) =>
        caption ?? '📷 ${mediaCountLabel(items)}',
      AudioContent(:final caption) =>
        (caption != null && caption.isNotEmpty) ? caption : '🎤 Voice message',
      _ => '',
    };
    // Named room → its topic; otherwise the partner's display name (the DM).
    String name = room.name;
    if (name.isEmpty) {
      final dn = ref
          .read(profileStoreProvider)
          .forUsername(f.from)
          ?.displayName;
      name = (dn != null && dn.trim().isNotEmpty)
          ? dn.trim()
          : (f.from.isEmpty
                ? 'Your partner'
                : f.from[0].toUpperCase() + f.from.substring(1));
    }
    ref
        .read(incomingBannerProvider.notifier)
        .show(
          IncomingBanner(
            roomId: f.roomId,
            roomName: name,
            preview: preview,
            msgId: f.id,
          ),
        );
  }

  void _cancelMarkReadTimers() {
    for (final t in _markReadDebounce.values) {
      t.cancel();
    }
    _markReadDebounce.clear();
  }

  Future<void> dispose() async {
    _cancelMarkReadTimers();
    await _sub?.cancel();
  }
}

final roomMessageRouterProvider = Provider<RoomMessageRouter>((ref) {
  // Listen rather than watch, and keep one router across sockets. This provider
  // is first read from inside the connection provider's own listener
  // ([keepCallStackRunning]), and watching from there disposed the new router
  // at once, with the rebuild waiting for the next frame. Frames sent in that
  // gap were lost, the room list among them (the server sends it once per
  // connection), which left the home screen blank until a reconnect. With no
  // frames drawn, as behind the Face ID prompt, the gap lasted until it closed.
  final router = RoomMessageRouter(ref: ref);
  // First, so a router made in the middle of a sign-out (the app was offline
  // until then) never follows the old account's connection.
  ref.listen<bool>(signingOutProvider, (_, signingOut) {
    signingOut ? unawaited(router.stop()) : router.start();
  }, fireImmediately: true);
  ref.listen<AsyncValue<LiveConnection>>(
    liveConnectionProvider,
    // An error (signed out) can still carry the old, dead connection.
    (_, next) => router.attach(next.hasError ? null : next.valueOrNull),
    fireImmediately: true,
  );
  // Coming back to the app, or unlocking it.
  ref.listen<bool>(lookingProvider, (_, looking) {
    if (looking) router.onLooking();
  });
  ref.onDispose(router.dispose);
  return router;
});
