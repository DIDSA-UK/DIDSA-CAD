import 'dart:ui';

import 'package:didsa_cad_client/viewport3d/viewport_dots.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

void main() {
  const size = Size(400, 400);
  Offset? flat(vm.Vector3 at) => at.z > 0 ? null : Offset(at.x, at.y);
  ViewportDot dot(String id, double x, double y, {bool warning = false, bool chosen = false, double z = 0}) =>
      ViewportDot(id: id, at: vm.Vector3(x, y, z), warning: warning, chosen: chosen);
  List<String> placed(List<ViewportDot> dots) => [for (final p in placeDots(dots, flat, size)) p.dot.id];

  test('all of them where there is room; none behind the camera or off the view', () {
    expect(placed([dot('a', 10, 10), dot('b', 60, 10), dot('c', 200, 200, z: 1), dot('d', 900, 10)]), ['a', 'b']);
  });

  test('close together, some wait; a warning and the chosen one never for another', () {
    final row = [for (var i = 0; i < 20; i++) dot('$i', 100.0 + i * 8, 100)];
    final left = placeDots(row, flat, size);
    expect(left.length, inInclusiveRange(4, 7));
    for (final p in left) {
      expect(left.where((q) => (q.at - p.at).distance < 30), hasLength(1));
    }
    row[7] = dot('7', 156, 100, warning: true);
    row[8] = dot('8', 164, 100, chosen: true);
    expect(placed(row).first, '8');
    row[8] = dot('8', 164, 100);
    expect(placed(row).first, '7');
  });

  test('five hundred joints far away are placed at once', () {
    final many = [for (var i = 0; i < 500; i++) dot('$i', 200 + i % 25 * 2, 200 + i ~/ 25 * 2)];
    final watch = Stopwatch()..start();
    expect(placed(many).length, lessThan(9));
    expect(watch.elapsedMilliseconds, lessThan(200));
  });

  test('a tap means the nearest within reach', () {
    final on = placeDots([dot('a', 100, 100), dot('b', 140, 100)], flat, size);
    expect(dotAt(on, const Offset(118, 100), kDotFingerReach)!.id, 'a');
    expect(dotAt(on, const Offset(123, 100), kDotFingerReach)!.id, 'b');
    expect(dotAt(on, const Offset(118, 100), kDotPointerReach), isNull);
  });
}
