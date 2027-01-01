import 'package:flutter/services.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';

/// Dart side of the native push bridge (`little_love/push`). Wraps permission
/// requests, the cold-launch room handoff, the host→Dart token/tap events, and
/// the App Group palette write.
class PushService {
  PushService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('little_love/push') {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  void Function(String hexToken, String environment)? _onToken;
  void Function(String roomId)? _onTap;

  /// Ask the OS for notification permission. Returns whether it was granted.
  Future<bool> requestPermission() async {
    final granted = await _channel.invokeMethod<bool>('requestPermission');
    return granted ?? false;
  }

  /// Drain a room id captured from a notification tap that cold-launched the
  /// app. Returns null if there was none.
  Future<String?> takePendingLaunchRoom() =>
      _channel.invokeMethod<String?>('takePendingLaunchRoom');

  /// Write the selected palette key into the shared App Group so the
  /// Notification Service Extension renders the matching artwork. Today always
  /// 'twilight'; the future palette switcher calls this with the new key.
  Future<void> setPalette(String key) =>
      _channel.invokeMethod<void>('setPalette', key);

  /// Stash the partner's display name in the shared App Group so a VoIP-wake
  /// CallKit screen can name the caller locally — the name never rides the push
  /// (keeps call metadata off APNs, matching content-free message pushes).
  Future<void> setPartnerName(String name) =>
      _channel.invokeMethod<void>('setPartnerName', name);

  /// Set the app-icon badge to the current unread count. Pushes set it for the
  /// background/quit case; this clears/decrements it as the user reads.
  Future<void> setBadge(int count) =>
      _channel.invokeMethod<void>('setBadge', count);

  /// Take [roomId]'s notifications out of Notification Center: the chat has been
  /// read.
  Future<void> clearRoom(String roomId) =>
      _channel.invokeMethod<void>('clearRoom', roomId);

  /// Take out what has been dealt with elsewhere: everything from a chat that
  /// isn't in [rooms] any more, and new-message notifications from a chat that
  /// isn't in [unread]. "Reacted to a message" stays until its chat is opened,
  /// since it doesn't count as unread and nothing in the app points to it.
  Future<void> keepOnlyUnread({
    required List<String> unread,
    required List<String> rooms,
  }) => _channel.invokeMethod<void>('keepOnlyUnread', {
    'unread': unread,
    'rooms': rooms,
  });

  /// Stop this phone receiving notifications and calls, and clear the badge, the
  /// notifications already delivered and the partner's name. Works offline: iOS
  /// drops the token, and the server forgets it the next time Apple refuses it.
  /// [requestPermission] registers again.
  Future<void> unregister() => _channel.invokeMethod<void>('unregister');

  /// The APNs environment (`sandbox`/`production`) for this build, resolved
  /// natively from the embedded profile. Used to register the VoIP token.
  Future<String> apnsEnvironment() async =>
      (await _channel.invokeMethod<String>('apnsEnvironment')) ?? 'sandbox';

  /// The PushKit VoIP device token, pulled from the CallKit plugin (which
  /// buffers it from `PKPushRegistry`). Empty/null until PushKit delivers it —
  /// callers retry. This pull avoids the native push→Dart race where the early
  /// `didUpdate` fires before the Dart handler is listening.
  Future<String?> voipToken() async {
    final token = await FlutterCallkitIncoming.getDevicePushTokenVoIP();
    return token is String ? token : token?.toString();
  }

  /// Register a callback for APNs token delivery / refresh. The environment
  /// (`sandbox` / `production`) is resolved natively from the signing profile.
  void onToken(void Function(String hexToken, String environment) cb) =>
      _onToken = cb;

  /// Register a callback for a live notification tap (app already running).
  void onTap(void Function(String roomId) cb) => _onTap = cb;

  /// Register a callback for PushKit VoIP token delivery / refresh. Distinct
  /// from [onToken]: a device has separate alert and VoIP tokens. Environment is
  /// resolved natively from the same signing profile.
  void onVoipToken(void Function(String hexToken, String environment) cb) =>
      _onVoipToken = cb;

  void Function(String hexToken, String environment)? _onVoipToken;

  Future<Object?> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'onToken':
        final args = call.arguments as Map?;
        final t = args?['token'] as String?;
        final env = args?['environment'] as String? ?? 'sandbox';
        if (t != null) _onToken?.call(t, env);
        return null;
      case 'onVoipToken':
        final args = call.arguments as Map?;
        final t = args?['token'] as String?;
        final env = args?['environment'] as String? ?? 'sandbox';
        if (t != null) _onVoipToken?.call(t, env);
        return null;
      case 'onTap':
        final r = call.arguments as String?;
        if (r != null) _onTap?.call(r);
        return null;
      default:
        return null;
    }
  }
}
