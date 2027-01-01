import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/app_lock/app_lock_controller.dart';
import 'package:littlelove/app_lock/looking.dart';

class _Lock extends AppLockController {
  @override
  AppLockStatus build() => AppLockStatus.unlocked;
  void become(AppLockStatus s) => state = s;
  @override
  // ignore: avoid_renaming_method_parameters
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {}
}

void main() {
  testWidgets('looking means in front and unlocked', (tester) async {
    final container = ProviderContainer(
      overrides: [appLockProvider.overrideWith(_Lock.new)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const LookingObserver(child: SizedBox()),
      ),
    );
    await tester.pump();
    final lock = container.read(appLockProvider.notifier) as _Lock;
    bool looking() => container.read(lookingProvider);
    expect(looking(), isTrue);

    // With the lock turned off, the lock never changes: the background must
    // count on its own.
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    await tester.pump();
    expect(looking(), isFalse);

    lock.become(AppLockStatus.locked);
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    await tester.pump();
    expect(looking(), isFalse, reason: 'in front, but behind the lock screen');

    lock.become(AppLockStatus.unlocked);
    await tester.pump();
    expect(looking(), isTrue);
  });
}
