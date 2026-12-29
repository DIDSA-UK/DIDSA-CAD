import 'dart:ui' show Size;

import 'package:didsa_cad_client/viewport3d/orbit_camera.dart';
import 'package:didsa_cad_client/viewport3d/screen_projection.dart' show worldToScreen;
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

/// Bug report 2026-12-29: the place a 3D sketch turned about was far in front of it or behind it, and nothing brought it back.
void main() {
  const size = Size(400, 800);

  /// Looks along -z at a 600 x 400 sketch on z = 0, with the target [off] nearer to the viewer than the sketch.
  OrbitCamera looking({required bool perspective, required double off}) {
    final camera = OrbitCamera()
      ..isPerspective = perspective
      ..orientation = vm.Quaternion.identity();
    camera.setZoomBoundsForRadius(20000, center: vm.Vector3.zero());
    camera
      ..target = vm.Vector3(300, 200, off)
      ..distance = 9000
      ..halfHeight = 500;
    return camera;
  }

  final corner = vm.Vector3(600, 0, 0);
  final lines = [(vm.Vector3.zero(), corner), (corner, vm.Vector3(600, 400, 0))];

  for (final perspective in [false, true]) {
    final named = perspective ? 'with perspective' : 'without perspective';

    test('$named: the target goes to the depth of the sketch and the picture stays', () {
      for (final off in [5000.0, -5000.0]) {
        final camera = looking(perspective: perspective, off: off);
        final before = [for (final (a, b) in lines) ...[worldToScreen(camera.cameraFor(size), size, a)!, worldToScreen(camera.cameraFor(size), size, b)!]];

        expect(camera.slideTargetToWhatIsSeen(lines, size.aspectRatio), isTrue);

        expect(camera.target.z, closeTo(0, 1e-2));
        expect(camera.target.x, closeTo(300, 1e-2));
        final after = [for (final (a, b) in lines) ...[worldToScreen(camera.cameraFor(size), size, a)!, worldToScreen(camera.cameraFor(size), size, b)!]];
        for (var i = 0; i < before.length; i++) {
          expect((after[i] - before[i]).distance, lessThan(0.2), reason: 'off $off, end $i');
        }
      }
    });

    test('$named: a target within the depth of what is seen stays', () {
      final camera = looking(perspective: perspective, off: 40);
      expect(camera.slideTargetToWhatIsSeen([(vm.Vector3(300, 200, -100), vm.Vector3(310, 200, 100))], size.aspectRatio), isFalse);
      expect(camera.target.z, 40);
    });
  }

  test('only the part of a line that is in the view counts', () {
    final camera = looking(perspective: false, off: 300)..halfHeight = 10;
    // Through the middle of the view, from far behind to far in front: where it crosses the view it is at about z = 0.
    expect(camera.slideTargetToWhatIsSeen([(vm.Vector3(-9700, 200, -1000), vm.Vector3(10300, 200, 1000))], size.aspectRatio), isTrue);
    expect(camera.target.z, closeTo(0, 1));
  });

  test('nothing in the view: all of it counts; nothing at all: the target stays', () {
    final camera = looking(perspective: false, off: 300)..target = vm.Vector3(90000, 0, 300);
    expect(camera.slideTargetToWhatIsSeen(lines, size.aspectRatio), isTrue);
    expect(camera.target.z, closeTo(0, 1e-2));
    expect(camera.target.x, closeTo(90000, 1e-2));
    expect(camera.slideTargetToWhatIsSeen(const [], size.aspectRatio), isFalse);
  });

  test('a ball in the view counts with its whole depth', () {
    final camera = looking(perspective: false, off: 300);
    expect(camera.slideTargetToWhatIsSeen(lines, size.aspectRatio, balls: [(vm.Vector3(300, 200, 0), 400)]), isFalse);
    expect(camera.slideTargetToWhatIsSeen(lines, size.aspectRatio, balls: [(vm.Vector3(300, 200, 0), 100)]), isTrue);
    expect(camera.target.z, closeTo(0, 1e-2));
  });

  test('new zoom limits for a much smaller scene keep the size of what is at the target', () {
    for (final perspective in [false, true]) {
      final camera = looking(perspective: perspective, off: 0);
      final half = camera.visibleHalfHeight;
      camera.setZoomBoundsKeepingSize(500, center: vm.Vector3(300, 200, 0));
      expect(camera.visibleHalfHeight, closeTo(half, half * 1e-6));
      expect(camera.sceneRadius, 500);
      expect(camera.distance, lessThanOrEqualTo(camera.maxDistance));
    }
  });
}
