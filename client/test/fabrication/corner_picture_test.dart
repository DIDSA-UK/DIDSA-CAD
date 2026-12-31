import 'dart:ui';

import 'package:didsa_cad_client/fabrication/corner_picture.dart';
import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/viewport3d/orbit_camera.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';

void main() {
  JointOption option(List<List<double>> vertices) => JointOption({
        'kind': 'mitre',
        'bodies': [
          {'member_id': 'm1', 'mesh': {'vertices': vertices, 'normals': vertices, 'triangle_indices': [[0, 1, 2]], 'edges': <Object>[]}},
        ],
      });

  test('every way is in sight at one size, in the middle, whichever way the view is turned', () {
    // Lopsided, as a corner is: long to one side.
    final extent = CornerExtent.of([
      option([[0, 0, 0], [100, 0, 0], [0, 20, 0]]),
      option([[0, 0, 0], [0, -60, 0], [0, 0, 300]]),
    ])!;
    for (final (back, up) in [(Vector3(1, 1, 1), Vector3(0, 1, 0)), (Vector3(0, 0, 1), Vector3(0, 1, 0)), (Vector3(-1, 0.2, 0.4), Vector3(0, 1, 0))]) {
      for (final size in const [Size(104, 80), Size(60, 200)]) {
        final camera = OrbitCamera()..orientation = OrbitCamera.orientationLookingFrom(back.normalized(), Vector3.zero(), up);
        extent.frame(camera, size);
        final across = [for (final p in extent.points) (p - camera.target).dot(camera.right)], high = [for (final p in extent.points) (p - camera.target).dot(camera.up)];
        double most(List<double> l) => l.reduce((a, b) => a > b ? a : b);
        double least(List<double> l) => l.reduce((a, b) => a < b ? a : b);
        expect(most(across) + least(across), closeTo(0, 0.01));
        expect(most(high) + least(high), closeTo(0, 0.01));
        final fills = [most(high) / camera.halfHeight, most(across) / (camera.halfHeight * size.width / size.height)];
        expect(most(fills), closeTo(1 / 1.06, 0.001));
      }
    }
  });

  test('a colour for each member, the same in every picture', () {
    expect({for (final m in ['a', 'b', 'c']) cornerColour(['a', 'b', 'c'], m)}, hasLength(3));
  });
}
