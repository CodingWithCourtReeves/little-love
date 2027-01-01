import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/app_lock/steady_clock.dart';

void main() {
  test('it moves with real time', () async {
    final watch = Stopwatch()..start();
    final start = steadyNow();
    while (watch.elapsed < const Duration(milliseconds: 50)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final counted = steadyNow() - start;
    expect(counted, greaterThanOrEqualTo(const Duration(milliseconds: 50)));
    expect(counted, lessThan(const Duration(seconds: 10)));
  });

  test('it is not the date and time, which anyone can set', () {
    final sinceEpoch = Duration(
      microseconds: DateTime.now().microsecondsSinceEpoch,
    );
    expect(steadyNow(), lessThan(sinceEpoch ~/ 2));
  });
}
