/// A clock nobody can set. It counts from some fixed moment before the app
/// started and goes on counting while the phone sleeps, so it can say how long
/// the app was away even if the date and time were changed meanwhile.
///
/// Dart's own [Stopwatch] won't do: on iOS it stands still while the phone
/// sleeps.
library;

import 'dart:ffi';

/// `CLOCK_MONOTONIC_RAW` in Apple's `<time.h>`: unlike `CLOCK_UPTIME_RAW` it
/// includes time asleep, and unlike `CLOCK_REALTIME` it can't be set.
const _clockMonotonicRaw = 4;

final _nanoseconds = DynamicLibrary.process()
    .lookupFunction<Uint64 Function(Uint32), int Function(int)>(
      'clock_gettime_nsec_np',
    );

/// Only the difference between two readings means anything.
Duration steadyNow() =>
    Duration(microseconds: _nanoseconds(_clockMonotonicRaw) ~/ 1000);
