import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:vector_math/vector_math.dart' as vm;
import 'package:vector_math/vector_math_64.dart';

import '../sketch3d/aim.dart';
import '../sketch3d/view_fit.dart';
import 'orbit_camera.dart';

/// The 3D view's camera as the drawing rules see it. A snapshot: a camera that moved needs a new one.
class CameraSketchView implements SketchView {
  CameraSketchView(OrbitCamera camera, Size size)
      : width = size.width,
        height = size.height,
        right = _wide(camera.right)..normalize(),
        middle = _wide(camera.target),
        distance = camera.distance,
        isPerspective = camera.isPerspective,
        mmPerPixel = 2 * (camera.isPerspective ? camera.distance * math.tan(camera.fovRadiansY / 2) : camera.halfHeight) / size.height {
    final u = _wide(camera.up);
    up = (u - right * right.dot(u))..normalize();
    back = right.cross(up);
  }

  static Vector3 _wide(vm.Vector3 v) => Vector3(v.x, v.y, v.z);

  /// Leaves room for what is right in front of a camera with perspective.
  static const double _nearest = 1e-3;

  @override
  final double width;
  @override
  final double height;
  @override
  final Vector3 right;
  @override
  late final Vector3 up;

  /// Towards the viewer.
  late final Vector3 back;
  @override
  final Vector3 middle;
  @override
  final double mmPerPixel;

  /// From the camera to [middle].
  final double distance;
  final bool isPerspective;

  /// Whether both show everything at the same place on the screen.
  bool sameAs(SketchView other) =>
      other is CameraSketchView &&
      other.width == width &&
      other.height == height &&
      other.isPerspective == isPerspective &&
      other.mmPerPixel == mmPerPixel &&
      (!isPerspective || other.distance == distance) &&
      other.middle == middle &&
      other.right == right &&
      other.up == up;

  @override
  Vector2? toScreen(Vector3 p) {
    final q = p - middle;
    var mm = mmPerPixel;
    if (isPerspective) {
      final depth = distance - q.dot(back);
      if (depth < distance * _nearest) return null;
      mm *= depth / distance;
    }
    return Vector2(width / 2 + q.dot(right) / mm, height / 2 - q.dot(up) / mm);
  }

  @override
  Aim aimAt(Vector2 at) {
    final on = middle + right * ((at.x - width / 2) * mmPerPixel) + up * ((height / 2 - at.y) * mmPerPixel);
    if (!isPerspective) {
      // Far enough away for everything to be in front of it.
      return Aim.even(origin: on + back * 1e6, direction: -back, right: right, up: up, at0: reachPixels * mmPerPixel);
    }
    final eye = middle + back * distance;
    return Aim.even(origin: eye, direction: on - eye, right: right, up: up, at0: 0, perMm: reachPixels * mmPerPixel / distance);
  }
}
