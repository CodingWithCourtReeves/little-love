import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_lock/app_lock_gate.dart';
import 'app_lock/looking.dart';
import 'app_lock/app_lock_settings.dart';
import 'calling/call_bootstrap.dart';
import 'calling/call_screen.dart';
import 'conversation/incoming_banner_host.dart';
import 'diagnostics/crash_reporting.dart';
import 'identity/dev_provision.dart';
import 'inbox/mock_fixtures.dart';
import 'screens/auth/auth_gate.dart';
import 'theme/app_palette.dart';
import 'theme/palette_provider.dart';

const _fixtures = String.fromEnvironment('LLOVE_FIXTURES', defaultValue: '');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // The channel symbol icons are Lucide (ISC); show their licence in the
  // About screen's licence page.
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks([
      'lucide',
    ], await rootBundle.loadString('assets/channel_symbols/LICENSE'));
  });
  // Read before the first frame so a cold start shows the lock (or not)
  // without a flash of the other.
  final lockSettings = await AppLockSettings.load();
  final container = ProviderContainer(
    overrides: [initialAppLockSettingsProvider.overrideWithValue(lockSettings)],
  );
  if (_fixtures == 'demo') {
    seedDemoFixtures(container);
  }
  // Dev-only: adopt a seeded identity from runtime env when the two-simulator
  // harness sets it. No-op in production (env vars unset). See provisionDevIdentity.
  await provisionDevIdentity(container);
  // Calls must work when a VoIP push wakes the app in the background, with no
  // screen built; see keepCallStackRunning.
  keepCallStackRunning(container);
  // Opt-in, content-scrubbed crash reporting. With reporting off (the default)
  // or no DSN compiled in, this just runs the app; with the user opted in it
  // wraps the run so Sentry captures errors from the first frame.
  await CrashReporting.bootstrap(
    () => runApp(
      UncontrolledProviderScope(
        container: container,
        child: const LittleLoveApp(),
      ),
    ),
  );
}

class LittleLoveApp extends ConsumerWidget {
  const LittleLoveApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The active palette follows the wallpaper each user picks; MaterialApp
    // cross-fades the theme (and its AppPalette extension) when it changes.
    final palette = ref.watch(paletteProvider);
    return MaterialApp(
      title: 'LittleLove',
      theme: buildAppTheme(palette),
      // Float the in-app call UI and the cross-room "new message" banner above
      // every route, with the app lock between them: it hides the chats and
      // banners but never a call. CallOverlay shows the same call screen on
      // both caller and callee (CallKit owns the ring + system UI) and is
      // transparent / pointer-passthrough until a call is live;
      // IncomingBannerHost slides a banner down when a partner messages a room
      // you're not viewing.
      // StackFit.expand gives the wrapped content tight fill constraints —
      // without it the Scaffold gets unbounded height and its body collapses
      // (black screen under the app bar).
      builder: (context, child) => Stack(
        fit: StackFit.expand,
        children: [
          LookingObserver(
            child: AppLockGate(
              child: IncomingBannerHost(
                child: child ?? const SizedBox.shrink(),
              ),
            ),
          ),
          const CallOverlay(),
        ],
      ),
      home: const AuthGate(),
    );
  }
}
