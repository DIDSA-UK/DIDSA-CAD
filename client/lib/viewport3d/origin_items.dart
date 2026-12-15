import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_scene/scene.dart' show Camera;
import 'package:vector_math/vector_math.dart' as vm;

import 'screen_projection.dart';
import 'selection_hit_test.dart';
import 'triad.dart';

/// Origin O3a (`docs/origin-scope.md` section 7): the part Origin's point and three axes in the 3D viewport. They are not scene
/// geometry: they sit at world zero and are drawn and picked in screen space at a constant size (an axis [kOriginAxisLengthPx]
/// logical pixels long at most, the point [kOriginPointRadiusPx] in radius), in the triad's colours, over the scene. The three
/// planes stay in `reference_planes.dart`. Like the planes, only the live part's Origin is drawn; another part's is reached through
/// its tree rows.
///
/// Pure (no GPU): [originScreenGeometry] and [hitTestOriginItems] are unit-testable with a plain camera; [OriginItemsPainter] only
/// paints what they compute.

/// The longest an Origin axis is drawn: an axis lying in the screen plane. One pointing at the camera shortens, like the triad's.
const double kOriginAxisLengthPx = 56;

/// The drawn radius of the Origin point.
const double kOriginPointRadiusPx = 4;

/// How near the cursor must be to the Origin point to pick it, in logical pixels. The point wins over an axis inside it.
const double kOriginPointPickRadiusPx = 10;

/// How near the cursor must be to an Origin axis's drawn segment to pick it, in logical pixels.
const double kOriginAxisPickDistancePx = 8;

/// The Origin point's and axes' API ids (`kOriginItemIds` without the planes).
const List<String> kOriginAxisIds = ['x', 'y', 'z'];

/// An axis shorter than this on screen (one pointing nearly at the camera) is neither drawn nor picked: it would be a dot on top
/// of the point.
const double _minAxisScreenLengthPx = 6;

vm.Vector3 originAxisDirection(String axis) => switch (axis) {
      'x' => vm.Vector3(1, 0, 0),
      'y' => vm.Vector3(0, 1, 0),
      _ => vm.Vector3(0, 0, 1),
    };

Color originAxisColor(String axis) => switch (axis) {
      'x' => triadColorX,
      'y' => triadColorY,
      _ => triadColorZ,
    };

/// Where the Origin point and the tip of each axis fall on screen.
class OriginScreenGeometry {
  final Offset centre;

  /// Each axis's drawn tip (`"x"`, `"y"`, `"z"`), only for an axis long enough on screen to draw.
  final Map<String, Offset> axisTips;

  const OriginScreenGeometry({required this.centre, required this.axisTips});
}

/// The Origin's screen geometry for [camera] and [viewSize]; null when world zero is behind the camera (nothing is drawn then).
/// The axes point the way the triad's do ([triadAxes]: the camera's orientation only), so they keep a constant size however far
/// the camera is.
OriginScreenGeometry? originScreenGeometry(Camera camera, Size viewSize) {
  final centre = worldToScreen(camera, viewSize, vm.Vector3.zero());
  if (centre == null) return null;
  final directions = triadAxes(camera);
  final tips = <String, Offset>{};
  for (var i = 0; i < kOriginAxisIds.length; i++) {
    final step = directions[i].direction * kOriginAxisLengthPx;
    if (step.distance >= _minAxisScreenLengthPx) tips[kOriginAxisIds[i]] = centre + step;
  }
  return OriginScreenGeometry(centre: centre, axisTips: tips);
}

/// A pick of an Origin item, with how far the cursor was from what was drawn.
class OriginItemHit {
  final SelectionEntityRef entity;
  final double pixelDistance;

  const OriginItemHit(this.entity, this.pixelDistance);
}

double _distanceToSegment(Offset p, Offset a, Offset b) {
  final ab = b - a;
  final lengthSquared = ab.distanceSquared;
  if (lengthSquared == 0) return (p - a).distance;
  final t = (((p - a).dx * ab.dx + (p - a).dy * ab.dy) / lengthSquared).clamp(0.0, 1.0);
  return (p - (a + ab * t)).distance;
}

/// The Origin item under [cursor], or null: the point (within [kOriginPointPickRadiusPx]) before any axis, else the nearest axis
/// within [kOriginAxisPickDistancePx] of its drawn segment. [hidden] holds the hidden items' ids (`"origin"`, `"x"`, `"y"`, `"z"`);
/// [pickPoint] / [pickAxes] are the selection filter's switches.
OriginItemHit? hitTestOriginItems(
  OriginScreenGeometry geometry,
  Offset cursor, {
  Set<String> hidden = const {},
  bool pickPoint = true,
  bool pickAxes = true,
}) {
  if (pickPoint && !hidden.contains('origin')) {
    final distance = (cursor - geometry.centre).distance;
    if (distance <= kOriginPointPickRadiusPx) {
      return OriginItemHit(const SelectionEntityRef(kind: SelectionEntityKind.originPoint), distance);
    }
  }
  if (!pickAxes) return null;
  OriginItemHit? best;
  for (final entry in geometry.axisTips.entries) {
    if (hidden.contains(entry.key)) continue;
    final distance = _distanceToSegment(cursor, geometry.centre, entry.value);
    if (distance > kOriginAxisPickDistancePx) continue;
    if (best == null || distance < best.pixelDistance) {
      best = OriginItemHit(SelectionEntityRef(kind: SelectionEntityKind.originAxis, originAxis: entry.key), distance);
    }
  }
  return best;
}

/// How far along [ray] (a world distance, as [HoverHit.rayT]) the picked Origin item is: world zero for the point, the ray's
/// closest approach to the (infinite) axis line for an axis. Lets an Origin pick compete with the scene's hits by depth.
double originItemRayDistance(vm.Ray ray, SelectionEntityRef entity) {
  final direction = ray.direction.normalized();
  final toOrigin = -ray.origin;
  if (entity.kind != SelectionEntityKind.originAxis) return math.max(0, toOrigin.dot(direction));
  // Closest points of two lines: the ray (origin o, direction d) and the axis (through zero, direction a).
  final a = originAxisDirection(entity.originAxis);
  final b = direction.dot(a);
  final denominator = 1 - b * b;
  if (denominator.abs() < 1e-9) return math.max(0, toOrigin.dot(direction));
  final d = direction.dot(-toOrigin);
  final e = a.dot(-toOrigin);
  final t = (b * e - d) / denominator;
  return math.max(0, t);
}

/// Paints the Origin point and axes from [geometry]: hidden items skipped, [hovered] in the hover colour and [selected] in the
/// selection colour, both a little heavier.
class OriginItemsPainter extends CustomPainter {
  final OriginScreenGeometry? geometry;
  final Set<String> hidden;
  final Set<String> hovered;
  final Set<String> selected;

  static const Color hoverColour = Color(0xFFFFC107);
  static const Color selectedColour = Color(0xFF2196F3);

  const OriginItemsPainter({
    required this.geometry,
    this.hidden = const {},
    this.hovered = const {},
    this.selected = const {},
  });

  @override
  void paint(Canvas canvas, Size size) {
    final g = geometry;
    if (g == null) return;
    for (final entry in g.axisTips.entries) {
      final id = entry.key;
      if (hidden.contains(id)) continue;
      final emphasis = hovered.contains(id) || selected.contains(id);
      final colour = hovered.contains(id)
          ? hoverColour
          : selected.contains(id)
              ? selectedColour
              : originAxisColor(id);
      canvas.drawLine(
        g.centre,
        entry.value,
        Paint()
          ..color = colour
          ..strokeWidth = emphasis ? 4 : 2
          ..strokeCap = StrokeCap.round,
      );
      final label = TextPainter(
        text: TextSpan(
          text: id.toUpperCase(),
          style: TextStyle(color: colour, fontSize: 11, fontWeight: FontWeight.bold),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final away = entry.value - g.centre;
      final unit = away / math.max(away.distance, 1e-6);
      label.paint(canvas, entry.value + unit * 8 - Offset(label.width / 2, label.height / 2));
    }
    if (!hidden.contains('origin')) {
      final emphasis = hovered.contains('origin') || selected.contains('origin');
      final fill = hovered.contains('origin')
          ? hoverColour
          : selected.contains('origin')
              ? selectedColour
              : const Color(0xFFFFFFFF);
      final radius = emphasis ? kOriginPointRadiusPx + 1.5 : kOriginPointRadiusPx;
      canvas.drawCircle(g.centre, radius, Paint()..color = fill);
      canvas.drawCircle(
        g.centre,
        radius,
        Paint()
          ..color = const Color(0xCC000000)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
  }

  @override
  bool shouldRepaint(covariant OriginItemsPainter old) => true;
}

/// The Origin item ids ([kOriginAxisIds] and `"origin"`) among [entities], for [OriginItemsPainter]'s highlights.
Set<String> originItemIdsOf(Iterable<SelectionEntityRef> entities) => {
      for (final e in entities)
        if (e.kind == SelectionEntityKind.originPoint)
          'origin'
        else if (e.kind == SelectionEntityKind.originAxis)
          e.originAxis,
    };
