// Origin O3a (docs/origin-scope.md section 7): the Origin point and axes drawn and picked in screen space at world zero. The pure half
// (projection, hit test, depth along the ray) runs here; painting needs a GPU-backed viewport and is not exercised headless.
import 'package:material_ui/material_ui.dart' show Offset, Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_scene/scene.dart' show PerspectiveCamera;
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/viewport3d/origin_items.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';

void main() {
  const view = Size(400, 300);
  // Looking straight down -Z at the origin: Z points at the camera, X and Y lie in the screen plane.
  final camera = PerspectiveCamera(position: vm.Vector3(0, 0, 10), target: vm.Vector3.zero(), up: vm.Vector3(0, 1, 0));

  group('originScreenGeometry', () {
    test('sits at world zero; an axis in the screen plane is drawn at the full length, one pointing at the camera not at all', () {
      final g = originScreenGeometry(camera, view)!;
      expect(g.centre.dx, closeTo(200, 1));
      expect(g.centre.dy, closeTo(150, 1));
      expect(g.axisTips.keys, unorderedEquals(['x', 'y']));
      expect((g.axisTips['x']! - g.centre).distance, closeTo(kOriginAxisLengthPx, 0.01));
      expect((g.axisTips['y']! - g.centre).distance, closeTo(kOriginAxisLengthPx, 0.01));
      expect(g.axisTips['y']!.dy, lessThan(g.centre.dy), reason: '+Y is up on screen');
    });

    test('keeps its size however far the camera is', () {
      final far = PerspectiveCamera(position: vm.Vector3(0, 0, 1000), target: vm.Vector3.zero(), up: vm.Vector3(0, 1, 0));
      final g = originScreenGeometry(far, view)!;
      expect((g.axisTips['x']! - g.centre).distance, closeTo(kOriginAxisLengthPx, 0.01));
    });

    test('is null when world zero is behind the camera', () {
      final away = PerspectiveCamera(position: vm.Vector3(0, 0, -10), target: vm.Vector3(0, 0, -20), up: vm.Vector3(0, 1, 0));
      expect(originScreenGeometry(away, view), isNull);
    });
  });

  group('hitTestOriginItems', () {
    late OriginScreenGeometry g;
    setUp(() => g = originScreenGeometry(camera, view)!);

    Offset along(String axis, double pixels, {double off = 0}) {
      final d = g.axisTips[axis]! - g.centre;
      final unit = d / d.distance;
      return g.centre + unit * pixels + Offset(-unit.dy, unit.dx) * off;
    }

    test('the point wins inside its radius, an axis near its segment, nothing elsewhere', () {
      expect(hitTestOriginItems(g, g.centre + const Offset(3, 2))!.entity.kind, SelectionEntityKind.originPoint);
      final x = hitTestOriginItems(g, along('x', 30, off: 4))!;
      expect((x.entity.kind, x.entity.originAxis), (SelectionEntityKind.originAxis, 'x'));
      expect(x.pixelDistance, closeTo(4, 0.01));
      expect(hitTestOriginItems(g, along('y', 40, off: -5))!.entity.originAxis, 'y');
      expect(hitTestOriginItems(g, along('x', 30, off: 20)), isNull);
      expect(hitTestOriginItems(g, along('x', kOriginAxisLengthPx + 20)), isNull, reason: 'past the drawn tip');
    });

    test('hidden items and the filter switches are honoured', () {
      expect(hitTestOriginItems(g, along('x', 30), hidden: {'x'}), isNull);
      expect(hitTestOriginItems(g, g.centre, pickPoint: false)!.entity.kind, SelectionEntityKind.originAxis,
          reason: 'with the point off, the axes meet under the cursor');
      expect(hitTestOriginItems(g, g.centre, hidden: {'origin', 'x', 'y'}), isNull);
      expect(hitTestOriginItems(g, along('x', 30), pickAxes: false), isNull);
    });
  });

  group('originItemRayDistance', () {
    test('the point is at its depth along the ray; an axis at the ray\'s closest approach to it', () {
      final down = vm.Ray.originDirection(vm.Vector3(0, 0, 10), vm.Vector3(0, 0, -2));
      expect(originItemRayDistance(down, const SelectionEntityRef(kind: SelectionEntityKind.originPoint)), closeTo(10, 1e-9));
      final offset = vm.Ray.originDirection(vm.Vector3(0, 5, 10), vm.Vector3(0, 0, -1));
      expect(originItemRayDistance(offset, const SelectionEntityRef(kind: SelectionEntityKind.originAxis, originAxis: 'x')),
          closeTo(10, 1e-9));
      // Parallel to the axis: the origin's depth.
      expect(originItemRayDistance(offset, const SelectionEntityRef(kind: SelectionEntityKind.originAxis, originAxis: 'z')),
          closeTo(10, 1e-9));
    });
  });

  test('originItemIdsOf names the point and axes among a selection', () {
    expect(
      originItemIdsOf(const [
        SelectionEntityRef(kind: SelectionEntityKind.originPoint),
        SelectionEntityRef(kind: SelectionEntityKind.originAxis, originAxis: 'z'),
        SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b'),
      ]),
      {'origin', 'z'},
    );
  });
}
