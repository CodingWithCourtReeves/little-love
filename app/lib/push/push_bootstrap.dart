import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app_lock/looking.dart';
import '../identity/providers.dart';
import '../inbox/active_room_provider.dart';
import '../inbox/inbox_state.dart';
import '../inbox/read_state_provider.dart';
import '../inbox/server_unread.dart';
import 'push_registration.dart';

/// One-time push wiring, run after the inbox has a partner room. Requests
/// notification permission, starts token registration, writes the palette key,
/// and routes notification taps (live + cold-launch) to the matching room.
///
/// Exposed as a provider so the inbox screen can `watch` it once a room exists;
/// Riverpod caches the result, so the body runs once per signed-in account.
final pushBootstrapProvider = Provider<void>((ref) {
  final push = ref.watch(pushServiceProvider);
  // Instantiating the registration provider starts its onToken listener, which
  // sends RegisterPush over the live socket once a token arrives. Null when
  // nobody is signed in: the home screen still watches this while an account
  // signs out, and asking for permission then would register the phone again.
  if (ref.watch(pushRegistrationProvider) == null) return;

  // One palette today; the future switcher overwrites this key.
  push.setPalette('twilight');
  // Ask permission; registration fires via onToken once it's granted.
  push.requestPermission();

  // Stash the partner's name locally so a VoIP-wake CallKit screen can name the
  // caller without the push carrying it. Couples app → exactly one partner.
  final self = ref.read(accountProvider).valueOrNull?.username;
  final rooms = ref.read(inboxStateProvider).rooms;
  if (self != null && rooms.isNotEmpty) {
    for (final m in rooms.first.members) {
      if (m.username != self) {
        push.setPartnerName(m.username);
        break;
      }
    }
  }

  // A tapped notification's chat that isn't in the room list yet, such as a
  // channel made while the app was closed.
  String? waiting;

  void openRoom(String roomId) {
    waiting = null;
    final rooms = ref.read(inboxStateProvider).rooms;
    if (rooms.any((r) => r.roomId == roomId)) {
      // Hand the room to HomeScreen, which pushes its ConversationPage. The
      // page marks the room read on mount, so no separate mark-read here.
      ref.read(requestedRoomProvider.notifier).state = roomId;
    } else {
      waiting = roomId;
    }
  }

  ref.listen(inboxStateProvider, (_, _) {
    if (waiting case final roomId?) openRoom(roomId);
  });

  // Live taps (app already running).
  push.onTap((roomId) {
    openRoom(roomId);
    // iOS buffers every tap for a cold launch. This one is handled, so drop it
    // or it would open again the next time this provider runs.
    push.takePendingLaunchRoom();
  });
  // Cold-launch tap was buffered natively — drain it once now that we're ready.
  push.takePendingLaunchRoom().then((roomId) {
    if (roomId != null) openRoom(roomId);
  });
});

/// Keeps the app-icon badge and Notification Center in step with what is
/// unread. Both are left as the last push set them until the counts can be
/// trusted ([knownTotalUnreadProvider]), then set on every change, and again
/// each time the app is opened or reconnects. Keyed by username (forwarded to
/// [knownTotalUnreadProvider]).
final badgeSyncProvider = Provider.family<void, String>((ref, selfUsername) {
  if (ref.watch(signingOutProvider)) return;
  final push = ref.read(pushServiceProvider);

  // The open chat's notifications go at once, reactions included. Also when
  // coming back to it: one can arrive just after the app was left.
  void clearOpen() {
    final open = ref.read(activeRoomProvider);
    if (open != null && ref.read(lookingProvider)) push.clearRoom(open);
  }

  ref.listen(activeRoomProvider, (_, _) => clearOpen());
  ref.listen(lookingProvider, (_, _) => clearOpen());

  final count = ref.watch(knownTotalUnreadProvider(selfUsername));
  if (count == null) return;
  push.setBadge(count);
  final rooms = [for (final r in ref.watch(inboxStateProvider).rooms) r.roomId];
  // The server's own counts, not what the list shows: that is 0 while a read
  // waits to be confirmed, even if something newer came after it.
  final counts = ref.watch(serverUnreadProvider);
  push.keepOnlyUnread(
    unread: [
      for (final id in rooms)
        if ((counts[id] ?? 0) > 0) id,
    ],
    rooms: rooms,
  );
});
