import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart';

import 'aim.dart';

/// What the drawing rules need of the 3D view. The screen gives its own camera this shape; [FlatView] is one without perspective.
abstract class SketchView {
  double get width;
  double get height;

  /// The viewer's directions in the sketch.
  Vector3 get right;
  Vector3 get up;

  /// What is in the middle of the view, and how many mm a pixel is there.
  Vector3 get middle;
  double get mmPerPixel;

  /// Where [p] is on the screen, or null when it is behind the viewer.
  Vector2? toScreen(Vector3 p);

  /// The ray through a place on the screen. Its reach is [reachPixels] there.
  Aim aimAt(Vector2 at);
}

/// The size of a reach on a screen (`Aim.reach`). Logical pixels.
const double reachPixels = 16;

/// A view without perspective: [yaw] turns it to one side and [pitch] tips it, in radians.
class FlatView implements SketchView {
  FlatView({required this.width, required this.height, required this.middle, required this.mmPerPixel, this.yaw = startYaw, this.pitch = startPitch});

  /// A 3D sketch opens turned a little to one side of the true isometric view, where the near top corner and the far bottom corner of a
  /// cube, and whole directions, fall on top of each other.
  static const double startYaw = 0.52;
  static const double startPitch = 0.44;

  @override
  final double width;
  @override
  final double height;
  @override
  final Vector3 middle;
  @override
  final double mmPerPixel;
  final double yaw;
  final double pitch;

  @override
  late final Vector3 right = Vector3(math.cos(yaw), 0, -math.sin(yaw));
  @override
  late final Vector3 up = Vector3(-math.sin(yaw) * math.sin(pitch), math.cos(pitch), -math.cos(yaw) * math.sin(pitch));
  late final Vector3 back = right.cross(up);

  FlatView at({Vector3? middle, double? mmPerPixel, double? yaw, double? pitch}) => FlatView(
      width: width,
      height: height,
      middle: middle ?? this.middle,
      mmPerPixel: mmPerPixel ?? this.mmPerPixel,
      yaw: yaw ?? this.yaw,
      pitch: pitch ?? this.pitch);

  @override
  Vector2 toScreen(Vector3 p) {
    final q = p - middle;
    return Vector2(width / 2 + q.dot(right) / mmPerPixel, height / 2 - q.dot(up) / mmPerPixel);
  }

  @override
  Aim aimAt(Vector2 at) => Aim.even(
        // Far enough away for everything to be in front of it.
        origin: middle + right * ((at.x - width / 2) * mmPerPixel) + up * ((height / 2 - at.y) * mmPerPixel) + back * 1e6,
        direction: -back,
        right: right,
        up: up,
        at0: reachPixels * mmPerPixel,
      );
}

/// Where the view should go: what to put in the middle, and how many mm a pixel is there.
class ViewFit {
  const ViewFit(this.middle, this.mmPerPixel);

  final Vector3 middle;
  final double mmPerPixel;

  /// [share] (0 to 1) of the way from [view] to here, for an animation. The size changes by the same factor in each step.
  ViewFit from(SketchView view, double share) => ViewFit(
      view.middle + (middle - view.middle) * share, view.mmPerPixel * math.pow(mmPerPixel / view.mmPerPixel, share).toDouble());
}

/// The view of a sketch with nothing in it: 2.5 m across, with the origin where there is room to draw right and up from it.
ViewFit blankFit(double width, double height) => ViewFit(Vector3(500, 450, -200), 2500 / math.min(width, height * 1.25));

/// The view that shows [points], or null when the present one still does: nothing is near an edge, and the sketch is not small in it. The
/// first length sets the scale this way. [always]: the view was asked for. [closer]: also to make a small
/// sketch larger. [covered]: pixels at the bottom that something lies over.
ViewFit? fitView(SketchView view, Iterable<Vector3> points, {bool always = false, bool closer = true, double covered = 0}) {
  final all = points.toList();
  if (all.isEmpty || view.width <= 0 || view.height <= 0) return null;
  final x = [for (final p in all) p.dot(view.right)], y = [for (final p in all) p.dot(view.up)];
  double low(List<double> v) => v.reduce(math.min);
  double high(List<double> v) => v.reduce(math.max);
  var size = 0.0;
  for (final p in all) {
    size = math.max(size, p.distanceTo(all.first));
  }
  final small = view.width < 600, clear = view.height - covered;
  final outside = all.any((p) {
    final at = view.toScreen(p);
    return at == null || at.x < view.width * 0.08 || at.x > view.width * 0.92 || at.y < clear * 0.16 || at.y > clear * 0.9;
  });
  // One place has no size, but it can be brought into view.
  if (size <= 0) return closer || !outside ? null : ViewFit(all.first - view.up * (covered / 2 * view.mmPerPixel), view.mmPerPixel);
  // A line that points nearly at the viewer still gets room.
  final wide = math.max(high(x) - low(x), size / 4), tall = math.max(high(y) - low(y), size / 4);
  final fits = math.max(wide / (view.width * (small ? 0.62 : 0.5)), tall / (clear * (small ? 0.6 : 0.55)));
  final scale = closer ? fits : math.max(fits, view.mmPerPixel);
  if (!scale.isFinite) return null;
  if (!always && !outside && view.mmPerPixel < scale / 0.55) return null;
  // The middle of what is seen, at the depth of the middle of the sketch.
  final centre = all.fold(Vector3.zero(), (Vector3 sum, p) => sum + p) / all.length.toDouble();
  final middle = centre +
      view.right * ((low(x) + high(x)) / 2 - centre.dot(view.right)) +
      view.up * ((low(y) + high(y)) / 2 - centre.dot(view.up) - covered / 2 * scale);
  return ViewFit(middle, scale);
}
