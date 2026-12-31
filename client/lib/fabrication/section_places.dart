import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../api/fabrication_api.dart';
import 'fabrication_state.dart';
import 'section_drawing.dart';

/// The corners of a section as it would be without its rounded ones, inside and out: where a line can be put besides the nine points.
List<vm.Vector2> sectionCorners(SectionOutline outline) {
  final corners = <vm.Vector2>[];
  void add(vm.Vector2 p) {
    if (!corners.any((c) => c.distanceTo(p) < 0.05)) corners.add(p);
  }

  for (final loop in outline.loops) {
    final n = loop.length;
    for (var i = 0; i < n; i++) {
      final piece = loop[i], before = loop[(i + n - 1) % n], after = loop[(i + 1) % n];
      if (piece.mid != null) {
        // A rounded corner between two straight sides: where these would meet.
        if (before.mid != null || after.mid != null || n < 3) continue;
        if (_crossing(before.start, before.end, after.start, after.end) case final p?) add(p);
      } else if (after.mid == null) {
        final a = piece.end - piece.start, b = after.end - after.start;
        if (a.cross(b).abs() > 1e-6 * a.length * b.length) add(piece.end);
      }
    }
  }
  return corners;
}

vm.Vector2? _crossing(vm.Vector2 a, vm.Vector2 b, vm.Vector2 c, vm.Vector2 d) {
  final p = b - a, q = d - c, cross = p.cross(q);
  if (cross.abs() < 1e-6 * p.length * q.length) return null;
  return a + p * ((c - a).cross(q) / cross);
}

/// Where a line can run in a section. [shift] is along the section's own axes from [anchor]; [at] is that place in the drawing.
typedef SectionPlace = ({Object anchor, vm.Vector2 shift, vm.Vector2 at});

vm.Vector2 anchorAt(SectionOutline outline, Object anchor) => outline.anchors['$anchor'] ?? vm.Vector2.zero();

/// Whether [p] is near enough to the section for the drawing to take it in and leave the section readable: the origin of a sketch can be
/// anywhere.
bool nearSection(SectionOutline outline, vm.Vector2 p) {
  var low = vm.Vector2.zero(), high = vm.Vector2.zero(); // 0,0 is the middle of its box
  for (final loop in outline.loops) {
    for (final side in loop) {
      vm.Vector2.min(low, side.start, low);
      vm.Vector2.max(high, side.start, high);
      if (side.mid case final mid?) {
        vm.Vector2.min(low, mid, low);
        vm.Vector2.max(high, mid, high);
      }
    }
  }
  final spare = math.max(high.x - low.x, high.y - low.y) / 2;
  return p.x >= low.x - spare && p.x <= high.x + spare && p.y >= low.y - spare && p.y <= high.y + spare;
}

/// Every place that can be tapped: the nine points, the centroid when it is not the middle, the origin of a drawn section, and the corners
/// that are none of these.
/// [corners]: false for several members of different sections, for which a corner of one means nothing.
List<SectionPlace> sectionPlaces(SectionOutline outline, {bool corners = true}) {
  final places = <SectionPlace>[
    for (var n = 1; n <= 9; n++)
      if (outline.anchors['$n'] case final at?) (anchor: n, shift: vm.Vector2.zero(), at: at),
    if (outline.centroid.length > 0.05) (anchor: 'centroid', shift: vm.Vector2.zero(), at: outline.centroid),
  ];
  if (!corners) return places;
  // Of a section the user drew: where the origin of their sketch is.
  if (outline.anchors['origin'] case final at? when !places.any((p) => p.at.distanceTo(at) < 0.05)) {
    places.add((anchor: 'origin', shift: vm.Vector2.zero(), at: at));
  }
  return [
    ...places,
    for (final c in sectionCorners(outline))
      if (!places.any((p) => p.at.distanceTo(c) < 0.05)) (anchor: 5, shift: -c, at: c),
  ];
}

/// The section of a member as it stands: turned and mirrored as chosen, seen from the end its line runs to, with a mark where the line is and
/// dots where it can be put.
class SectionPlaceDrawing extends StatelessWidget {
  const SectionPlaceDrawing({
    super.key,
    required this.outline,
    required this.choice,
    required this.places,
    required this.onPlace,
    this.height = 150,
  });

  final SectionOutline outline;
  final MemberChoice choice;
  final List<SectionPlace> places;

  /// Null while nothing can be changed.
  final void Function(SectionPlace place)? onPlace;
  final double height;

  /// How far from a dot a tap still means it.
  static const double reach = 28;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: height,
        child: LayoutBuilder(builder: (context, room) {
          final view = _PlaceView.of(outline, choice, places, Size(room.maxWidth, height));
          final scheme = Theme.of(context).colorScheme;
          return Semantics(
            label: 'Where the line runs in the section. Tap a point to put it there',
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: onPlace == null
                  ? null
                  : (tap) {
                      SectionPlace? nearest;
                      var least = reach;
                      for (final p in places) {
                        final far = (view.at(p.at) - tap.localPosition).distance;
                        if (far < least) (nearest, least) = (p, far);
                      }
                      if (nearest != null) onPlace!(nearest);
                    },
              child: CustomPaint(
                size: Size(room.maxWidth, height),
                painter: _PlacePainter(
                  outline: outline,
                  view: view,
                  places: places,
                  line: scheme.onSurface,
                  fill: scheme.primary.withValues(alpha: 0.3),
                  mark: scheme.error,
                  dot: scheme.primary,
                  ground: scheme.surface,
                ),
              ),
            ),
          );
        }),
      );
}

/// From the section's own axes to the drawing.
@immutable
class _PlaceView {
  const _PlaceView(this.centre, this.scale, this.cos, this.sin, this.mirror, this.line);

  factory _PlaceView.of(SectionOutline outline, MemberChoice choice, List<SectionPlace> places, Size size) {
    final turn = choice.turn * math.pi / 180, c = math.cos(turn), s = math.sin(turn);
    // The line may be put outside the section: it is to be seen, too.
    final line = anchorAt(outline, choice.anchor) - choice.shift;
    final flat = _PlaceView(Offset.zero, 1, c, s, choice.mirror, line);
    final points = [
      for (final loop in outline.loops)
        for (final p in loop) ...[p.start, if (p.mid case final mid?) mid, p.end],
      // Not one on an origin too far to be drawn with the section: that would leave the section a speck. Its mark stays at the edge.
      if (choice.anchor != 'origin' || nearSection(outline, anchorAt(outline, 'origin'))) line,
      // A dot outside the section (the origin of a drawn one) is to be tapped, so it is to be seen.
      for (final p in places)
        if (nearSection(outline, p.at)) p.at,
    ].map(flat.at).toList();
    var box = Rect.fromPoints(points.first, points.first);
    for (final p in points) {
      box = box.expandToInclude(Rect.fromPoints(p, p));
    }
    const edge = 18.0;
    final scale = math.min(math.max(size.width - 2 * edge, 1) / math.max(box.width, 1e-6), math.max(size.height - 2 * edge, 1) / math.max(box.height, 1e-6));
    return _PlaceView(size.center(Offset.zero) - box.center * scale, scale, c, s, choice.mirror, line);
  }

  final Offset centre;
  final double scale, cos, sin;
  final bool mirror;

  /// Where the line is, in the section's own axes.
  final vm.Vector2 line;

  Offset at(vm.Vector2 p) {
    final x = mirror ? -p.x : p.x;
    return centre + Offset(x * cos - p.y * sin, -(x * sin + p.y * cos)) * scale;
  }

  @override
  bool operator ==(Object other) =>
      other is _PlaceView &&
      other.centre == centre &&
      other.scale == scale &&
      other.cos == cos &&
      other.sin == sin &&
      other.mirror == mirror &&
      other.line == line;

  @override
  int get hashCode => Object.hash(centre, scale, cos, sin, mirror, line);
}

class _PlacePainter extends CustomPainter {
  _PlacePainter({
    required this.outline,
    required this.view,
    required this.places,
    required this.line,
    required this.fill,
    required this.mark,
    required this.dot,
    required this.ground,
  });

  final SectionOutline outline;
  final _PlaceView view;
  final List<SectionPlace> places;
  final Color line, fill, mark, dot, ground;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    final path = Path()..fillType = PathFillType.evenOdd;
    for (final loop in outline.loops) {
      path.addPolygon([
        for (final p in loop)
          for (final q in p.mid == null ? [p.start, p.end] : arcPoints(p.start, p.mid!, p.end)) view.at(q),
      ], true);
    }
    canvas
      ..drawPath(path, Paint()..color = fill)
      ..drawPath(
          path,
          Paint()
            ..color = line
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2);
    for (final p in places) {
      final at = view.at(p.at), corner = p.shift.length2 > 0;
      canvas
        ..drawCircle(at, corner ? 3 : 4.5, Paint()..color = ground)
        ..drawCircle(at, corner ? 2.2 : 3.5, Paint()..color = dot);
    }
    // The line: a ring with a cross in it. At the edge, when it is beyond the drawing.
    final found = view.at(view.line);
    final at = Offset(found.dx.clamp(8, math.max(8, size.width - 8)), found.dy.clamp(8, math.max(8, size.height - 8)));
    final stroke = Paint()
      ..color = mark
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas
      ..drawCircle(at, 8, stroke)
      ..drawLine(at - const Offset(12, 0), at + const Offset(12, 0), stroke)
      ..drawLine(at - const Offset(0, 12), at + const Offset(0, 12), stroke);
  }

  @override
  bool shouldRepaint(_PlacePainter old) =>
      old.outline != outline || old.view != view || old.places != places || old.line != line || old.dot != dot || old.mark != mark;
}
