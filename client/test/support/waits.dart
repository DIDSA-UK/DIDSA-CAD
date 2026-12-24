import 'package:flutter_test/flutter_test.dart';

/// How long a test waits for something that must come. By the clock, not by a number of steps: on a busy computer the same steps are over
/// before the disk has answered. A test that passes never waits this long.
const kPatience = Duration(seconds: 20);

/// Real waiting, for a plain `test`.
Future<void> waitUntil(bool Function() done) async {
  final watch = Stopwatch()..start();
  while (!done() && watch.elapsed < kPatience) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  expect(done(), isTrue, reason: 'waited too long');
}

/// For a `testWidgets`: lets real file work and the made-up server's answers through, and the screen's own clock go on by [step] each time.
Future<void> pumpUntil(WidgetTester tester, bool Function() done, {Duration step = const Duration(milliseconds: 20)}) async {
  final watch = Stopwatch()..start();
  while (!done() && watch.elapsed < kPatience) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
    await tester.pump(step);
  }
  expect(done(), isTrue, reason: 'waited too long');
}
