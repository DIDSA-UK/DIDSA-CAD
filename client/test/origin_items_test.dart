// Origin O3a (docs/origin-scope.md section 7): the Origin point and axes drawn and picked in screen space at world zero. The pure half
// (projection, hit test, depth along the ray) runs here; painting needs a GPU-backed viewport and is not exercised headless.
import 'package:material_ui/material_ui.dart' show Offset, Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_scene/scene.dart' show PerspectiveCamera;
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/viewport3d/origin_items.dart';
import 'package:didsa_cad_client/viewport3d/screen_projection.dart';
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

    test('code review: in perspective an axis is drawn along the real axis, off the screen centre too', () {
      // The origin low-left of the view, the camera looking past it: the drawn X axis must point where a model edge along +X runs.
      final aside = PerspectiveCamera(position: vm.Vector3(30, 20, 40), target: vm.Vector3(30, 20, 0), up: vm.Vector3(0, 1, 0));
      final turned = PerspectiveCamera(position: vm.Vector3(25, 30, 35), target: vm.Vector3(20, 5, 0), up: vm.Vector3(0, 1, 0));
      for (final c in [aside, turned]) {
        final g = originScreenGeometry(c, view)!;
        for (final axis in kOriginAxisIds) {
          final tip = g.axisTips[axis];
          if (tip == null) continue;
          final edge = worldToScreen(c, view, originAxisDirection(axis) * 2)! - g.centre; // a model edge 2 units along the axis
          final drawn = tip - g.centre;
          final cosine = (edge.dx * drawn.dx + edge.dy * drawn.dy) / (edge.distance * drawn.distance);
          expect(cosine, closeTo(1, 1e-6), reason: '$axis lines up with the edge');
          expect(drawn.distance, lessThanOrEqualTo(kOriginAxisLengthPx + 1e-9));
        }
      }
    });

    test('code review: under Make Focus it sits at the focused part\'s origin, its axes turned with it', () {
      // The focused part placed at (2, 1, 0), turned 90 degrees about +Z: its X axis runs along world +Y.
      final focus = vm.Matrix4.translation(vm.Vector3(2, 1, 0))..rotateZ(1.5707963267948966);
      final g = originScreenGeometry(camera, view, transform: focus)!;
      expect(g.centre, worldToScreen(camera, view, vm.Vector3(2, 1, 0)));
      final x = g.axisTips['x']! - g.centre;
      expect(x.dx.abs(), lessThan(1e-6));
      expect(x.dy, lessThan(0), reason: 'the part\'s +X is world +Y: up on screen');
      final ray = vm.Ray.originDirection(vm.Vector3(2, 1, 10), vm.Vector3(0, 0, -1));
      expect(originItemRayDistance(ray, const SelectionEntityRef(kind: SelectionEntityKind.originPoint), transform: focus), closeTo(10, 1e-9));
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

  test('code review: a body vertex or edge lying on an Origin item wins the tie; otherwise the nearer wins', () {
    const x = SelectionEntityRef(kind: SelectionEntityKind.originAxis, originAxis: 'x');
    // The camera looks down -Z from (0, 0, 10): one pixel is a few hundredths of a unit at the origin.
    final perPixel = worldLengthPerPixelAt(camera, view, vm.Vector3(3, 0, 0))!;
    expect(perPixel, closeTo(2 * 10 * 0.41421356 / 300, 1e-3), reason: '45 degrees across 300 px at depth 10');
    final tolerance = perPixel * kOriginAxisPickDistancePx;
    bool loses(vm.Vector3 scenePoint, double originRayT, double sceneRayT) => originPickLosesTie(
          originRayT: originRayT,
          sceneRayT: sceneRayT,
          sceneDistanceToItem: originItemDistanceTo(scenePoint, x),
          pickToleranceWorld: tolerance,
        );
    expect(loses(vm.Vector3(3, 0, 0), 9.99, 10.0), isTrue, reason: 'an edge on the X axis: the edge, whatever the noise');
    expect(loses(vm.Vector3(3, 0, -5), 10.0, 15.0), isFalse, reason: 'an edge 5 behind the axis: the axis, drawn in front');
    expect(loses(vm.Vector3(3, 0, 2), 10.0, 8.0), isTrue, reason: 'an edge in front of the axis');
    // Under Make Focus the item is the focused part's: its X axis runs along world Y through (2, 1, 0).
    final focus = vm.Matrix4.translation(vm.Vector3(2, 1, 0))..rotateZ(1.5707963267948966);
    expect(originItemDistanceTo(vm.Vector3(2, 7, 0), x, transform: focus), closeTo(0, 1e-9));
    expect(originItemDistanceTo(vm.Vector3(5, 1, 0), x, transform: focus), closeTo(3, 1e-9));
  });

  test('code review: originItemIdsOf leaves out another part\'s items (picked from its tree rows)', () {
    expect(
      originItemIdsOf(const [
        SelectionEntityRef(kind: SelectionEntityKind.originAxis, originAxis: 'z', occurrenceId: 'm1'),
        SelectionEntityRef(kind: SelectionEntityKind.originPoint, occurrenceId: 'm1/m2'),
        SelectionEntityRef(kind: SelectionEntityKind.originAxis, originAxis: 'x'),
      ]),
      {'x'},
    );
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
