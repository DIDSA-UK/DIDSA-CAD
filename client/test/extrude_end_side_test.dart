import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/viewport3d/extrude_end_side.dart';
import 'package:didsa_cad_client/viewport3d/extrude_panel.dart' show ExtrudeSide;

/// The side a newly picked end is on (`docs/extrude-worker-briefs.md` C, "a new pick chooses the side the face is on").
void main() {
  final up = vm.Vector3(0, 0, 1);
  final origin = vm.Vector3.zero();

  ExtrudeSide flat(vm.Vector3 point, vm.Vector3 normal, {vm.Vector3? along}) =>
      sideOfFlatEnd(from: origin, along: along ?? up, point: point, normal: normal);

  test('a flat end: the side it is on, whichever way its normal points', () {
    for (final normal in [up, -up, up * 3.0]) {
      expect(flat(vm.Vector3(50, 0, 10), normal), ExtrudeSide.positive);
      expect(flat(vm.Vector3(50, 0, -10), normal), ExtrudeSide.negative);
      expect(flat(vm.Vector3(50, 0, 10), normal, along: -up), ExtrudeSide.negative);
    }
  });

  test('a sloping plane goes by where it crosses above or below the sketch, not by the picked point', () {
    // z = 10 + x: over the middle of the sketch it is 10 up, though the point is below it.
    expect(flat(vm.Vector3(-30, 0, -20), vm.Vector3(-1, 0, 1)), ExtrudeSide.positive);
  });

  test('a plane seen edge on: where the point is', () {
    expect(flat(vm.Vector3(5, 0, -3), vm.Vector3(1, 0, 0)), ExtrudeSide.negative);
  });

  List<(vm.Vector3, vm.Vector3, vm.Vector3)> triangleAt(double x, double z) =>
      [(vm.Vector3(x - 5, -5, z), vm.Vector3(x + 5, -5, z), vm.Vector3(x, 5, z))];

  ExtrudeSide curved(List<(vm.Vector3, vm.Vector3, vm.Vector3)> triangles) =>
      sideOfCurvedEnd(from: origin, along: up, triangles: triangles);

  test('a curved end: the side it is met on, else the side its middle is on', () {
    expect(curved(triangleAt(0, 8)), ExtrudeSide.positive);
    expect(curved(triangleAt(0, -8)), ExtrudeSide.negative);
    // Met above; most of it lies below, out to the side.
    expect(curved([...triangleAt(0, 2), ...triangleAt(40, -90)]), ExtrudeSide.positive);
    // Not met at all.
    expect(curved(triangleAt(40, -9)), ExtrudeSide.negative);
    // Met both ways (the sketch is inside it).
    expect(curved([...triangleAt(0, 9), ...triangleAt(0, -4)]), ExtrudeSide.positive);
    expect(curved(const []), ExtrudeSide.positive);
  });

  test('a straight edge, in one piece or more; not an arc, not a circle', () {
    List<(vm.Vector3, vm.Vector3)> through(List<vm.Vector3> points) =>
        [for (var i = 1; i < points.length; i++) (points[i - 1], points[i])];
    final far = vm.Vector3(1000, 1000, 1000);
    expect(isStraightEdge(through([far, far + vm.Vector3(1, 2, 3)])), isTrue);
    expect(isStraightEdge(through([far, far + vm.Vector3(1, 2, 3), far + vm.Vector3(2, 4, 6)])), isTrue);
    expect(isStraightEdge(through([vm.Vector3(10, 0, 0), vm.Vector3(7.07, 7.07, 0), vm.Vector3(0, 10, 0)])), isFalse);
    expect(isStraightEdge(through([vm.Vector3(1, 0, 0), vm.Vector3(-1, 0, 0), vm.Vector3(1, 0, 0)])), isFalse);
    expect(isStraightEdge(const []), isTrue, reason: 'not drawn: the server says');
  });
}
