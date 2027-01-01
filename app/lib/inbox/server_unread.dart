import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Room id → how many messages are unread there, as last told by the server
/// ([UnreadFrame]). The server's count is the one every push carries, so
/// showing anything else makes the badge and the home list disagree. A room is
/// missing until the server has sent its count this session.
class ServerUnreadNotifier extends Notifier<Map<String, int>> {
  @override
  Map<String, int> build() => const {};

  void set(String roomId, int count) {
    ref.read(freshUnreadProvider.notifier)._add(roomId);
    if (state[roomId] == count) return;
    state = Map.unmodifiable({...state, roomId: count});
  }

  /// The connection was replaced, or the app was away. The counts stay on
  /// screen, but may be behind until the server sends them again
  /// ([freshUnreadProvider]).
  void expire() => ref.read(freshUnreadProvider.notifier)._clear();

  /// Drop a deleted channel's count.
  void forget(String roomId) {
    if (!state.containsKey(roomId)) return;
    state = Map.unmodifiable({...state}..remove(roomId));
  }
}

/// The rooms whose count came in over the current connection, since the app was
/// last opened. The badge is only set from these: a push may have changed it
/// while this phone was offline or away, and an older count would undo that.
class FreshUnreadNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};

  void _add(String roomId) {
    if (!state.contains(roomId)) state = Set.unmodifiable({...state, roomId});
  }

  void _clear() {
    if (state.isNotEmpty) state = const {};
  }
}

final freshUnreadProvider = NotifierProvider<FreshUnreadNotifier, Set<String>>(
  FreshUnreadNotifier.new,
);

final serverUnreadProvider =
    NotifierProvider<ServerUnreadNotifier, Map<String, int>>(
      ServerUnreadNotifier.new,
    );
