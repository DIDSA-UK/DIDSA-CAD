import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/viewport3d/create_plane_geometry_3d.dart';

/// C2/C3: pure-math coverage for [createPlaneTransform] - the orientation
/// logic behind [buildCreatePlaneNode]'s arbitrary (not axis-aligned) quad
/// placement. Like `reference_planes_test.dart`'s own coverage of
/// `doubleSidedQuadBuffers`/`ReferencePlaneKindX.localTransform`, this file
/// transitively imports `flutter_scene` (via `create_plane_geometry_3d.dart`'s
/// own `buildCreatePlaneNode`), so it's blocked from executing by the same
/// pre-existing `flutter_scene`/`flutter_gpu` stable-channel mismatch as
/// every GPU-touching test file in this project - `flutter analyze`-clean
/// and correct by inspection, confirmed via real CI once available.
void main() {
  group('createPlaneTransform', () {
    test('translates the local origin to the given world origin', () {
      final origin = vm.Vector3(3, 4, 5);
      final transform = createPlaneTransform(
        origin,
        vm.Vector3(1, 0, 0),
        vm.Vector3(0, 0, 1),
        vm.Vector3(0, 1, 0),
      );
      final transformedOrigin = transform.transformed3(vm.Vector3.zero());
      expect(transformedOrigin.x, closeTo(origin.x, 1e-6));
      expect(transformedOrigin.y, closeTo(origin.y, 1e-6));
      expect(transformedOrigin.z, closeTo(origin.z, 1e-6));
    });

    test('maps local +X onto the given xAxis', () {
      final transform = createPlaneTransform(
        vm.Vector3.zero(),
        vm.Vector3(0, 1, 0),
        vm.Vector3(0, 0, 1),
        vm.Vector3(1, 0, 0),
      );
      final transformed = transform.transformed3(vm.Vector3(1, 0, 0));
      expect(transformed.x, closeTo(0, 1e-6));
      expect(transformed.y, closeTo(1, 1e-6));
      expect(transformed.z, closeTo(0, 1e-6));
    });

    test('maps local +Z onto the given yAxis', () {
      final transform = createPlaneTransform(
        vm.Vector3.zero(),
        vm.Vector3(1, 0, 0),
        vm.Vector3(0, 0, -1),
        vm.Vector3(0, 1, 0),
      );
      final transformed = transform.transformed3(vm.Vector3(0, 0, 1));
      expect(transformed.x, closeTo(0, 1e-6));
      expect(transformed.y, closeTo(0, 1e-6));
      expect(transformed.z, closeTo(-1, 1e-6));
    });

    test("maps local +Y (the quad's own normal) onto the given world normal", () {
      for (final normal in [
        vm.Vector3(1, 0, 0),
        vm.Vector3(0, 0, 1),
        vm.Vector3(-1, 0, 0),
        vm.Vector3(0, -1, 0), // anti-parallel to local +Y - no special-cased degenerate branch needed.
        vm.Vector3(1, 1, 1).normalized(),
      ]) {
        // xAxis/yAxis don't need to be geometrically consistent with `normal`
        // for this particular assertion - only the local +Y -> normal column
        // is under test here.
        final transform = createPlaneTransform(
          vm.Vector3.zero(),
          vm.Vector3(1, 0, 0),
          vm.Vector3(0, 0, 1),
          normal,
        );
        final transformedUp = transform.transformed3(vm.Vector3(0, 1, 0));
        expect(transformedUp.x, closeTo(normal.x, 1e-6), reason: 'normal=$normal');
        expect(transformedUp.y, closeTo(normal.y, 1e-6), reason: 'normal=$normal');
        expect(transformedUp.z, closeTo(normal.z, 1e-6), reason: 'normal=$normal');
      }
    });

    test('combines origin + in-plane axes for an arbitrary local point', () {
      final origin = vm.Vector3(10, 0, 0);
      final xAxis = vm.Vector3(0, 1, 0);
      final yAxis = vm.Vector3(0, 0, 1);
      final normal = vm.Vector3(1, 0, 0);
      final transform = createPlaneTransform(origin, xAxis, yAxis, normal);

      // Local (2, 0, 3) -> origin + 2*xAxis + 3*yAxis (local Y, the quad's
      // own normal direction, is 0 here so it doesn't contribute).
      final transformed = transform.transformed3(vm.Vector3(2, 0, 3));
      expect(transformed.x, closeTo(10, 1e-6));
      expect(transformed.y, closeTo(2, 1e-6));
      expect(transformed.z, closeTo(3, 1e-6));
    });
  });

  group('hitTestCreatePlanes', () {
    ResolvedPlaneGeometry flat(double z, PlaneExtent extent) => ResolvedPlaneGeometry(
          origin: vm.Vector3(1, 2, z),
          normal: vm.Vector3(0, 0, 1),
          xAxis: vm.Vector3(0, 1, 0),
          yAxis: vm.Vector3(-1, 0, 0),
          extent: extent,
        );
    vm.Ray down(double x, double y) => vm.Ray.originDirection(vm.Vector3(x, y, 100), vm.Vector3(0, 0, -1));

    test('a plane is hit where its size reaches along its own axes, not round its origin', () {
      // Along y from 2 + 5 to 2 + 40, along x from 1 - 30 to 1 + 3.
      final planes = {'p': flat(4, const PlaneExtent(5, -3, 40, 30))};
      expect(hitTestCreatePlanes(down(-28, 41), planes)?.featureId, 'p');
      expect(hitTestCreatePlanes(down(3.9, 7.1), planes)?.featureId, 'p');
      expect(hitTestCreatePlanes(down(1, 2), planes), isNull, reason: 'its origin is outside it');
      expect(hitTestCreatePlanes(down(4.1, 20), planes), isNull);
      expect(hitTestCreatePlanes(down(0, 42.1), planes), isNull);
    });

    test('the nearest, of those that are wanted', () {
      final planes = {'low': flat(0, const PlaneExtent.square(50)), 'high': flat(9, const PlaneExtent.square(20))};
      expect(hitTestCreatePlanes(down(0, 0), planes)?.featureId, 'high');
      expect(hitTestCreatePlanes(down(0, 0), planes, where: (plane, _) => plane.origin.z < 9)?.featureId, 'low');
      expect(hitTestCreatePlanes(down(20, 0), planes)?.featureId, 'low');
    });
  });

  group('PlaneExtent', () {
    test('is what the server sends, and nothing for a server without sizes or a wrong answer', () {
      expect(PlaneExtent.fromList(const [-1, -2, 3, 4]), const PlaneExtent(-1, -2, 3, 4));
      expect(const PlaneExtent(-1, -2, 3, 4).toList(), [-1, -2, 3, 4]);
      for (final wrong in [null, const <double>[], const <double>[1, 2, 3], const <double>[1, 0, 1, 4], const <double>[0, 0, double.infinity, 4]]) {
        expect(PlaneExtent.fromList(wrong), isNull, reason: '$wrong');
      }
    });

    test('the corners of a plane go round it, along its axes from its origin', () {
      final plane = ResolvedPlaneGeometry(
        origin: vm.Vector3(1, 2, 3),
        normal: vm.Vector3(1, 0, 0),
        xAxis: vm.Vector3(0, 1, 0),
        yAxis: vm.Vector3(0, 0, 1),
        extent: const PlaneExtent(-1, -2, 3, 4),
      );
      expect(plane.corners.map((c) => (c.x, c.y, c.z)).toSet(), {(1, 1, 1), (1, 5, 1), (1, 5, 7), (1, 1, 7)});
    });
  });
}
