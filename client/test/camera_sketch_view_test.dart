import 'dart:ui' show Offset, Size;

import 'package:didsa_cad_client/sketch3d/view_fit.dart';
import 'package:didsa_cad_client/viewport3d/camera_sketch_view.dart';
import 'package:didsa_cad_client/viewport3d/orbit_camera.dart';
import 'package:didsa_cad_client/viewport3d/screen_projection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vector_math/vector_math_64.dart';

/// [CameraSketchView] against the camera the scene is drawn with.
void main() {
  const size = Size(390, 520);
  final places = [Vector3.zero(), Vector3(300, 40, -90), Vector3(-120, 260, 75), Vector3(10, -80, 200)];

  for (final perspective in [false, true]) {
    for (final (yaw, pitch) in [(0.0, 0.0), (140.0, -60.0), (-300.0, 95.0)]) {
      test('${perspective ? 'perspective' : 'flat'}, turned $yaw, $pitch: a place is where the scene draws it', () {
        final camera = OrbitCamera()
          ..isPerspective = perspective
          ..orbitByScreenDelta(yaw, pitch)
          ..setZoomBoundsForRadius(1000, center: vm.Vector3.zero())
          ..lookAtMiddle(vm.Vector3(50, 60, -20), 2.5, size.height);
        final view = CameraSketchView(camera, size), scene = camera.cameraFor(size);
        expect(view.mmPerPixel, closeTo(2.5, 1e-3));
        for (final p in places) {
          final at = view.toScreen(p)!, drawn = worldToScreen(scene, size, vm.Vector3(p.x, p.y, p.z))!;
          expect((Offset(at.x, at.y) - drawn).distance, lessThan(0.05));
          // And the ray through that place goes through it.
          final aim = view.aimAt(at), way = aim.direction.normalized(), off = p - aim.origin;
          expect((off - way * off.dot(way)).length, lessThan(0.05));
          final reach = aim.reachAt(p);
          expect(view.toScreen(p + view.right * reach)!.distanceTo(at), closeTo(reachPixels, perspective ? 0.3 : 0.01));
        }
      });
    }
  }
}
