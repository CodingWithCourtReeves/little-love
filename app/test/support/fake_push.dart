import 'dart:async';

import 'package:littlelove/push/push_registration.dart';
import 'package:littlelove/push/push_service.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';

class FakePushConnection implements LiveConnection {
  final List<Map<String, Object?>> sent = [];
  List<Map<String, Object?>> kind(String k) => [
    for (final m in sent)
      if (m['kind'] == k) m,
  ];
  @override
  Stream<RoomServerFrame> get incoming => const Stream.empty();
  @override
  void send(Object payload) => sent.add(payload as Map<String, Object?>);
  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() async {}
}

class FakePushService implements PushService {
  void Function(String, String)? token;
  void Function(String)? tap;
  String? pendingLaunch;
  void Function()? onUnregister;
  final List<String> calls = [];

  @override
  void onToken(void Function(String hexToken, String environment) cb) =>
      token = cb;
  @override
  void onTap(void Function(String roomId) cb) => tap = cb;
  @override
  void onVoipToken(void Function(String hexToken, String environment) cb) {}
  @override
  Future<String?> voipToken() async => 'VOIP';
  @override
  Future<String> apnsEnvironment() async => 'sandbox';
  @override
  Future<bool> requestPermission() async {
    calls.add('requestPermission');
    return true;
  }

  @override
  Future<String?> takePendingLaunchRoom() async {
    final room = pendingLaunch;
    pendingLaunch = null;
    return room;
  }

  @override
  Future<void> setPalette(String key) async {}
  @override
  Future<void> setPartnerName(String name) async {}
  @override
  Future<void> setBadge(int count) async => calls.add('badge $count');
  @override
  Future<void> clearRoom(String roomId) async => calls.add('clear $roomId');
  @override
  Future<void> keepOnlyUnread({
    required List<String> unread,
    required List<String> rooms,
  }) async => calls.add('keep $unread of $rooms');
  @override
  Future<void> unregister() async {
    onUnregister?.call();
    calls.add('unregister');
  }
}

class MemoryDeviceIds implements DeviceIdStore {
  final Map<String, String> _values = {};
  @override
  Future<String?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, String value) async => _values[key] = value;
}
