import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

/// A mark over the 3D view that can be tapped.
@immutable
class ViewportDot {
  const ViewportDot({required this.id, required this.at, this.warning = false, this.chosen = false});

  final String id;

  /// In the open part's own space.
  final vm.Vector3 at;

  /// Something is to be looked at here: a triangle of another colour.
  final bool warning;

  /// The one that is being changed: larger, and never left out.
  final bool chosen;

  @override
  bool operator ==(Object other) =>
      other is ViewportDot && other.id == id && other.at == at && other.warning == warning && other.chosen == chosen;

  @override
  int get hashCode => Object.hash(id, at.x, at.y, at.z, warning, chosen);
}

/// A dot where it is on the screen.
typedef PlacedDot = ({ViewportDot dot, Offset at});

/// Those of [dots] that have room: no two nearer to each other than [apart]. The chosen one and warnings go first, then as they come, so that
/// turning the view does not make them take turns. [screenOf]: null for what is behind the camera.
List<PlacedDot> placeDots(List<ViewportDot> dots, Offset? Function(vm.Vector3 at) screenOf, Size size, {double apart = 30}) {
  int rank(ViewportDot d) => d.chosen ? 0 : (d.warning ? 1 : 2);
  final room = (Offset.zero & size).inflate(12);
  final placed = <PlacedDot>[];
  final squares = <(int, int), List<Offset>>{};
  for (var r = 0; r < 3; r++) {
    for (final d in dots) {
      if (rank(d) != r) continue;
      final at = screenOf(d.at);
      if (at == null || !room.contains(at)) continue;
      final (x, y) = ((at.dx / apart).floor(), (at.dy / apart).floor());
      var free = true;
      for (var i = x - 1; i <= x + 1 && free; i++) {
        for (var j = y - 1; j <= y + 1 && free; j++) {
          free = !(squares[(i, j)]?.any((p) => (p - at).distance < apart) ?? false);
        }
      }
      if (!free) continue;
      (squares[(x, y)] ??= []).add(at);
      placed.add((dot: d, at: at));
    }
  }
  return placed;
}

/// The dot nearest to [at] within [reach], or null.
ViewportDot? dotAt(List<PlacedDot> placed, Offset at, double reach) {
  ViewportDot? nearest;
  var least = reach;
  for (final p in placed) {
    final far = (p.at - at).distance;
    if (far <= least) (nearest, least) = (p.dot, far);
  }
  return nearest;
}

/// How near a tap must be: a finger's, and a mouse's or the crosshair's.
const double kDotFingerReach = 22;
const double kDotPointerReach = 12;

class ViewportDotsPainter extends CustomPainter {
  ViewportDotsPainter({required this.placed, required this.under, required this.colour, required this.warning});

  final List<PlacedDot> placed;

  /// The [ViewportDot.id] under the pointer.
  final String? under;
  final Color colour;
  final Color warning;

  @override
  void paint(Canvas canvas, Size size) {
    for (final (:dot, :at) in placed) {
      final r = dot.chosen ? 10.0 : (dot.id == under ? 9.0 : 7.0);
      final fill = Paint()..color = dot.warning ? warning : colour;
      final rim = Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2;
      final shadow = Paint()
        ..color = const Color(0x66000000)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4;
      if (dot.warning) {
        final shape = Path()
          ..moveTo(at.dx, at.dy - r * 1.35)
          ..lineTo(at.dx + r * 1.25, at.dy + r * 0.85)
          ..lineTo(at.dx - r * 1.25, at.dy + r * 0.85)
          ..close();
        canvas
          ..drawPath(shape, shadow)
          ..drawPath(shape, fill)
          ..drawPath(shape, rim);
        final mark = Paint()
          ..color = Colors.white
          ..strokeWidth = 2;
        canvas
          ..drawLine(at - Offset(0, r * 0.65), at + Offset(0, r * 0.15), mark)
          ..drawCircle(at + Offset(0, r * 0.5), 1.1, Paint()..color = Colors.white);
      } else {
        canvas
          ..drawCircle(at, r, shadow)
          ..drawCircle(at, r, fill)
          ..drawCircle(at, r, rim);
      }
      if (dot.chosen) {
        canvas.drawCircle(
            at,
            r + 5,
            Paint()
              ..color = dot.warning ? warning : colour
              ..style = PaintingStyle.stroke
              ..strokeWidth = 2);
      }
    }
  }

  @override
  bool shouldRepaint(ViewportDotsPainter old) =>
      !listEquals(old.placed, placed) || old.under != under || old.colour != colour || old.warning != warning;
}
