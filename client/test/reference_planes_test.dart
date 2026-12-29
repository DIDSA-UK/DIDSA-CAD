import 'dart:ui' show Offset, Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/viewport3d/orbit_camera.dart';
import 'package:didsa_cad_client/viewport3d/reference_planes.dart';
import 'package:didsa_cad_client/viewport3d/screen_projection.dart' show worldToScreen;

void main() {
  group('referencePlaneKindFromApiValue', () {
    test('parses every plane apiValue back to its ReferencePlaneKind', () {
      for (final plane in ReferencePlaneKind.values) {
        expect(referencePlaneKindFromApiValue(plane.apiValue), plane);
      }
    });

    test('returns null for an unrecognized value rather than throwing', () {
      expect(referencePlaneKindFromApiValue('bogus'), isNull);
    });
  });

  group('ReferencePlaneKindX.localTransform', () {
    // PlaneGeometry is always built flat in the XZ plane (surface facing
    // +Y) - confirms each plane's rotation actually lands a representative
    // local point onto its target plane, per the derivation in
    // reference_planes.dart's doc comment.
    test('xy rotation maps a local XZ point onto the z=0 plane', () {
      final transformed = ReferencePlaneKind.xy.localTransform.transformed3(vm.Vector3(3, 0, 4));
      expect(transformed.z, closeTo(0, 1e-6));
    });

    test('xz rotation is the identity (PlaneGeometry is already XZ)', () {
      final point = vm.Vector3(3, 0, 4);
      final transformed = ReferencePlaneKind.xz.localTransform.transformed3(point);
      expect(transformed.x, closeTo(point.x, 1e-6));
      expect(transformed.y, closeTo(point.y, 1e-6));
      expect(transformed.z, closeTo(point.z, 1e-6));
    });

    test('yz rotation maps a local XZ point onto the x=0 plane', () {
      final transformed = ReferencePlaneKind.yz.localTransform.transformed3(vm.Vector3(3, 0, 4));
      expect(transformed.x, closeTo(0, 1e-6));
    });
  });

  group('hitTestReferencePlanes', () {
    test('a ray straight down the Y axis hits the XZ plane (y=0) at the origin', () {
      // Looking straight down (-Y direction) from above the origin crosses
      // y=0 - the XZ plane - immediately below the camera.
      final ray = vm.Ray.originDirection(vm.Vector3(0, 10, 0), vm.Vector3(0, -1, 0));
      final hit = hitTestReferencePlanes(ray);
      expect(hit?.plane, ReferencePlaneKind.xz);
      expect(hit!.point, vm.Vector3(0, 0, 0));
    });

    test('a ray pointed away from every plane it could hit returns null', () {
      // Travelling straight up from above the origin never crosses y=0
      // again - same for the other two planes, since x and z never change.
      final ray = vm.Ray.originDirection(vm.Vector3(0, 10, 0), vm.Vector3(0, 1, 0));
      expect(hitTestReferencePlanes(ray), isNull);
    });

    test('a ray that crosses the infinite plane outside the rendered rectangle misses', () {
      // Crosses y=0 at x=100, z=100 - far outside the default halfSize=10
      // rendered rectangle.
      final ray = vm.Ray.originDirection(vm.Vector3(100, 10, 100), vm.Vector3(0, -1, 0));
      expect(hitTestReferencePlanes(ray), isNull);
    });

    test('a ray that crosses just inside the rendered rectangle hits', () {
      final ray = vm.Ray.originDirection(vm.Vector3(9, 10, 9), vm.Vector3(0, -1, 0));
      final hit = hitTestReferencePlanes(ray);
      expect(hit?.plane, ReferencePlaneKind.xz);
      expect(hit!.point, vm.Vector3(9, 0, 9));
    });

    test('a ray behind the plane (negative t) does not hit it', () {
      // Already past y=0, moving further away (+Y) - the plane is behind
      // the ray's origin along its direction, not ahead of it.
      final ray = vm.Ray.originDirection(vm.Vector3(0, -10, 0), vm.Vector3(0, -1, 0));
      expect(hitTestReferencePlanes(ray), isNull);
    });

    test('when a ray could hit multiple planes, the closest one to the ray origin wins', () {
      // From (2, 10, 0) heading down and across, this ray crosses x=0 (the
      // YZ plane) after travelling 2*sqrt(2) units, and crosses y=0 (the
      // XZ plane) only later, after 10*sqrt(2) - YZ is unambiguously
      // closer, so it must win even though both rectangles are crossed
      // within bounds. (It runs exactly within the z=0/XY plane the whole
      // way, so that one is correctly skipped as parallel-to-direction
      // rather than reported as a third, even-closer "hit".)
      final ray = vm.Ray.originDirection(vm.Vector3(2, 10, 0), vm.Vector3(-1, -1, 0).normalized());
      final hit = hitTestReferencePlanes(ray);
      expect(hit?.plane, ReferencePlaneKind.yz);
      expect(hit!.point, vm.Vector3(0, 8, 0));
    });

    test('a custom halfSize narrows which rectangle a ray must land within', () {
      final ray = vm.Ray.originDirection(vm.Vector3(4, 10, 4), vm.Vector3(0, -1, 0));
      expect(hitTestReferencePlanes(ray, halfSize: 10)?.plane, ReferencePlaneKind.xz);
      expect(hitTestReferencePlanes(ray, halfSize: 3), isNull);
    });
  });

  group('constant size on the screen (bug report 2026-12-29)', () {
    const size = Size(390, 700);

    /// How far apart two opposite corners of [plane] are drawn, seen face on.
    double drawnWidth(OrbitCamera camera, ReferencePlaneKind plane, vm.Vector3 at) {
      final half = camera.referencePlaneHalfSizeAt(at, size)!;
      final transform = referencePlaneTransform(plane, half, focus: vm.Matrix4.translation(at));
      Offset corner(double x, double z) => worldToScreen(camera.cameraFor(size), size, transform.transformed3(vm.Vector3(x, 0, z)))!;
      return (corner(-referencePlaneSize / 2, 0) - corner(referencePlaneSize / 2, 0)).distance;
    }

    test('whatever the zoom, with and without perspective, at the origin and for a placed Part', () {
      for (final perspective in [false, true]) {
        for (final at in [vm.Vector3.zero(), vm.Vector3(40, -25, 30)]) {
          for (final zoom in [0.01, 1.0, 30.0]) {
            final camera = OrbitCamera()
              ..isPerspective = perspective
              ..orientation = vm.Quaternion.identity();
            camera.setZoomBoundsForRadius(500, center: vm.Vector3.zero());
            camera
              ..distance = 900
              ..target = at + vm.Vector3(1, 2, 5)
              ..halfHeight = 33 * zoom
              ..fovRadiansY = 0.05 * zoom;
            expect(drawnWidth(camera, ReferencePlaneKind.xy, at), closeTo(2 * kReferencePlaneHalfSizePx, 0.5), reason: '$perspective $at $zoom');
          }
        }
      }
    });

    test('about the old size in the default view, and smaller in a small viewport', () {
      final camera = OrbitCamera();
      expect(camera.referencePlaneHalfSizeAt(vm.Vector3.zero(), size), closeTo(referencePlaneSize / 2, 1));
      expect(referencePlaneHalfSizePx(const Size(100, 60)), closeTo(18, 1e-9));
    });

    test('only the border of a plane is picked where a strip is asked for (over the model)', () {
      ReferencePlaneHit? at(double x, double y, {double? border}) =>
          hitTestReferencePlanes(vm.Ray.originDirection(vm.Vector3(x, y, 50), vm.Vector3(0, 0, -1)), halfSize: 100, border: border);
      expect(at(20, 30)?.plane, ReferencePlaneKind.xy);
      expect(at(20, 30, border: 12), isNull);
      expect(at(20, -95, border: 12)?.plane, ReferencePlaneKind.xy);
      expect(at(101, 0, border: 12), isNull);
    });

    test('no size for an origin behind the camera', () {
      final camera = OrbitCamera()..isPerspective = true;
      expect(camera.referencePlaneHalfSizeAt(camera.position + camera.position.normalized() * 5, size), isNull);
    });

    test('zoomed far out the depth range takes in the planes, not only the model', () {
      final camera = OrbitCamera();
      camera.setZoomBoundsForRadius(5, center: vm.Vector3.zero());
      camera
        ..referencePlanesAt = vm.Vector3.zero()
        ..halfHeight = 5000;
      final half = camera.referencePlaneHalfSizeAt(vm.Vector3.zero(), size)!;
      expect(half, greaterThan(100));
      final view = camera.cameraFor(size).getViewTransform(size);
      for (final plane in ReferencePlaneKind.values) {
        for (final x in [-1, 1]) {
          for (final z in [-1, 1]) {
            final corner = referencePlaneTransform(plane, half).transformed3(vm.Vector3(x * referencePlaneSize / 2, 0, z * referencePlaneSize / 2));
            final clip = view * vm.Vector4(corner.x, corner.y, corner.z, 1) as vm.Vector4;
            expect(clip.z / clip.w, inInclusiveRange(0, 1), reason: '$plane $corner');
          }
        }
      }
    });

    test('a camera seen from a node shows the node\'s own places where they are drawn', () {
      for (final perspective in [false, true]) {
        final camera = (OrbitCamera()..isPerspective = perspective).cameraFor(size);
        final transform = vm.Matrix4.translationValues(3, 4, 5) * referencePlaneTransform(ReferencePlaneKind.yz, 70) as vm.Matrix4;
        final inNode = CameraInNode(camera, transform), local = vm.Vector3(4, 0, -6);
        final a = worldToScreen(inNode, size, local)!, b = worldToScreen(camera, size, transform.transformed3(local))!;
        expect((a - b).distance, lessThan(0.05));
        expect((transform.transformed3(inNode.position) - camera.position).length, lessThan(1e-3));
      }
    });
  });
}
