/// Whether someone is looking at the app right now. A message only counts as
/// read while they are: iOS keeps the connection open for a while after the
/// app leaves the screen, and a message arriving then has not been seen.
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_lock_controller.dart';

/// True while the app is in front and unlocked. [LookingObserver] keeps it up
/// to date.
class LookingNotifier extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool looking) => state = looking;
}

final lookingProvider = NotifierProvider<LookingNotifier, bool>(
  LookingNotifier.new,
);

/// Feeds [lookingProvider] from the app's lifecycle and the app lock. Sits at
/// the root, so it hears every change from launch on.
class LookingObserver extends ConsumerStatefulWidget {
  const LookingObserver({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<LookingObserver> createState() => _LookingObserverState();
}

class _LookingObserverState extends ConsumerState<LookingObserver>
    with WidgetsBindingObserver {
  /// Null before iOS first reports one, which is a launch to the front.
  AppLifecycleState? _lifecycle = WidgetsBinding.instance.lifecycleState;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Deferred: Riverpod forbids changing a provider while building.
    Future.microtask(_update);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycle = state;
    _update();
  }

  void _update() {
    if (!mounted) return;
    final inFront =
        _lifecycle == null || _lifecycle == AppLifecycleState.resumed;
    final unlocked = ref.read(appLockProvider) == AppLockStatus.unlocked;
    ref.read(lookingProvider.notifier).set(inFront && unlocked);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(appLockProvider, (_, _) => _update());
    return widget.child;
  }
}
