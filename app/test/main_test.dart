import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/app_lock/app_lock_controller.dart';
import 'package:littlelove/app_lock/looking.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/main.dart';

class _Unlocked extends AppLockController {
  @override
  AppLockStatus build() => AppLockStatus.unlocked;
  @override
  // ignore: avoid_renaming_method_parameters
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {}
}

void main() {
  testWidgets('the app knows when nobody is looking', (tester) async {
    // Reads, the badge and the chime all depend on this being mounted.
    final container = ProviderContainer(
      overrides: [
        appLockProvider.overrideWith(_Unlocked.new),
        accountProvider.overrideWith((_) => Completer<LocalAccount?>().future),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const LittleLoveApp(),
      ),
    );
    await tester.pump();
    expect(container.read(lookingProvider), isTrue);
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    await tester.pump();
    expect(container.read(lookingProvider), isFalse);
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
  });
}
