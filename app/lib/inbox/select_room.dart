import '../app_lock/looking.dart';
import 'read_report.dart';
import 'read_state_provider.dart';

/// Mark [roomId] read: here, and on the server as soon as it can be reached
/// ([ReadReportNotifier]). Clears the room's count and flips the partner's
/// bubbles to a double heart. Does nothing while nobody is looking at the app;
/// the router marks the open chat when they are again.
/// Accepts any Riverpod reader ([WidgetRef], [Ref], or [ProviderContainer]).
void markRoomRead(dynamic reader, String roomId) {
  if (!(reader.read(lookingProvider) as bool)) return;
  reader.read(readStateProvider.notifier).markRead(roomId);
  reader.read(readReportProvider.notifier).report(roomId);
}
