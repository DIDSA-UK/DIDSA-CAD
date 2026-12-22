import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_scene/scene.dart' show Camera;
import 'package:vector_math/vector_math.dart' as vm;

import 'hidden_selection.dart' show kHiddenSelectionLineOpacity;
import 'screen_projection.dart';
import 'selection_hit_test.dart';
import 'triad.dart';

/// Origin O3a (`docs/origin-scope.md` section 7): the part Origin's point and three axes in the 3D viewport. They are not scene
/// geometry: they sit at world zero (under Make Focus, the focused part's origin) and are drawn and picked in screen space at a constant size (an axis [kOriginAxisLengthPx]
/// logical pixels long at most, the point [kOriginPointRadiusPx] in radius), in the triad's colours, over the scene. The three
/// planes stay in `reference_planes.dart`. Like the planes, only the live part's Origin is drawn; another part's is reached through
/// its tree rows, except (O4, section 8) the Origin of the component in hand while a mate picker is open ([inHandOriginPath]), drawn and
/// picked at its placement.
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

/// Where the Origin sits in world space: world zero and the world axes, or, under Make Focus, the focused part's own Origin placed by
/// [transform] (`PartViewport.focusWorldTransformMatrix`).
vm.Vector3 originWorldPoint(vm.Matrix4? transform) => transform == null ? vm.Vector3.zero() : transform.transformed3(vm.Vector3.zero());

vm.Vector3 originWorldAxisDirection(String axis, vm.Matrix4? transform) {
  final local = originAxisDirection(axis);
  return transform == null ? local : transform.rotated3(local).normalized();
}

/// The Origin's screen geometry for [camera] and [viewSize]; null when the Origin is behind the camera (nothing is drawn then).
/// Each axis is drawn along the screen direction of the real axis through the Origin (a short step along it, projected, so it lines
/// up with model edges along the axis in perspective too), scaled to [kOriginAxisLengthPx] for an axis across the view: an axis
/// pointing at the camera shortens, as the triad's do, and the size stays constant however far the camera is. [transform] places
/// the focused part's Origin ([originWorldPoint]).
OriginScreenGeometry? originScreenGeometry(Camera camera, Size viewSize, {vm.Matrix4? transform}) {
  final origin = originWorldPoint(transform);
  final centre = worldToScreen(camera, viewSize, origin);
  if (centre == null) return null;
  final forward = camera.forward;
  final right = forward.cross(camera.up).normalized();
  final up = right.cross(forward).normalized();
  // A world step small against the camera's distance, so a step towards the camera stays in front of it.
  final step = math.max(1e-6, (camera.position - origin).length * 1e-3);
  final across = worldToScreen(camera, viewSize, origin + right * step);
  final pixelsPerStep = across == null ? 0.0 : (across - centre).distance;
  final tips = <String, Offset>{};
  for (final axis in kOriginAxisIds) {
    final direction = originWorldAxisDirection(axis, transform);
    final along = pixelsPerStep > 1e-9 ? worldToScreen(camera, viewSize, origin + direction * step) : null;
    final unit = along != null
        ? (along - centre) / pixelsPerStep
        : Offset(direction.dot(right), -direction.dot(up)); // the triad's orthographic reading, as a fallback
    final screenStep = unit * kOriginAxisLengthPx;
    if (screenStep.distance >= _minAxisScreenLengthPx) {
      // A step the perspective lengthens (an axis leaning towards the camera, near it) is kept to the drawn length.
      tips[axis] = centre + (screenStep.distance > kOriginAxisLengthPx ? screenStep / screenStep.distance * kOriginAxisLengthPx : screenStep);
    }
  }
  return OriginScreenGeometry(centre: centre, axisTips: tips);
}

/// How far world point [point] is from the Origin item [entity] (the point, or the infinite axis line), placed by [transform].
double originItemDistanceTo(vm.Vector3 point, SelectionEntityRef entity, {vm.Matrix4? transform}) {
  final offset = point - originWorldPoint(transform);
  if (entity.kind != SelectionEntityKind.originAxis) return offset.length;
  final direction = originWorldAxisDirection(entity.originAxis, transform);
  return (offset - direction * offset.dot(direction)).length;
}

/// The world length of one logical pixel at world point [point] for [camera] (perspective or orthographic); null when [point] is
/// behind the camera.
double? worldLengthPerPixelAt(Camera camera, Size viewSize, vm.Vector3 point) {
  final at = worldToScreen(camera, viewSize, point);
  final right = camera.forward.cross(camera.up).normalized();
  final step = math.max(1e-6, (camera.position - point).length * 1e-3);
  final across = worldToScreen(camera, viewSize, point + right * step);
  if (at == null || across == null) return null;
  final pixels = (across - at).distance;
  return pixels <= 1e-12 ? null : step / pixels;
}

/// Code review: an Origin point or axis against a scene hit of the same tier (a body vertex or edge). Their depths are measured
/// differently (an axis's is the ray's closest approach to the infinite line, an edge's its own hit point), so an edge lying along an
/// Origin axis would otherwise win or lose by float noise and the pick angle. The scene hit wins when its point lies on the Origin item
/// ([sceneDistanceToItem], [originItemDistanceTo], no farther than [pickToleranceWorld]: the axis pick distance in world units at that
/// depth); otherwise the nearer along the ray wins, as any two candidates do.
bool originPickLosesTie({
  required double originRayT,
  required double sceneRayT,
  required double sceneDistanceToItem,
  required double pickToleranceWorld,
}) =>
    sceneDistanceToItem <= pickToleranceWorld || originRayT >= sceneRayT;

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

/// How far along [ray] (a world distance, as [HoverHit.rayT]) the picked Origin item is: the Origin for the point, the ray's closest
/// approach to the (infinite) axis line for an axis. Lets an Origin pick compete with the scene's hits by depth. [transform] places the
/// focused part's Origin ([originWorldPoint]).
double originItemRayDistance(vm.Ray ray, SelectionEntityRef entity, {vm.Matrix4? transform}) {
  final direction = ray.direction.normalized();
  final toOrigin = originWorldPoint(transform) - ray.origin;
  if (entity.kind != SelectionEntityKind.originAxis) return math.max(0, toOrigin.dot(direction));
  // Closest points of two lines: the ray (origin o, direction d) and the axis (through the Origin, direction a).
  final a = originWorldAxisDirection(entity.originAxis, transform);
  final b = direction.dot(a);
  final denominator = 1 - b * b;
  if (denominator.abs() < 1e-9) return math.max(0, toOrigin.dot(direction));
  final d = direction.dot(-toOrigin);
  final e = a.dot(-toOrigin);
  final t = (b * e - d) / denominator;
  return math.max(0, t);
}

/// Whether an Origin item is drawn: a hidden one only while it is [selected] (picked from its tree row), see-through.
bool originItemDrawn(String id, {required Set<String> hidden, required Set<String> selected}) => !hidden.contains(id) || selected.contains(id);

/// Paints the Origin point and axes from [geometry]: hidden items skipped unless selected ([originItemDrawn]), [hovered] in the hover
/// colour and [selected] in the selection colour, both a little heavier.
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
      if (!originItemDrawn(id, hidden: hidden, selected: selected)) continue;
      final emphasis = hovered.contains(id) || selected.contains(id);
      final solid = hovered.contains(id)
          ? hoverColour
          : selected.contains(id)
              ? selectedColour
              : originAxisColor(id);
      final colour = hidden.contains(id) ? solid.withValues(alpha: kHiddenSelectionLineOpacity) : solid;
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
    if (originItemDrawn('origin', hidden: hidden, selected: selected)) {
      final opacity = hidden.contains('origin') ? kHiddenSelectionLineOpacity : 1.0;
      final emphasis = hovered.contains('origin') || selected.contains('origin');
      final fill = hovered.contains('origin')
          ? hoverColour
          : selected.contains('origin')
              ? selectedColour
              : const Color(0xFFFFFFFF);
      final radius = emphasis ? kOriginPointRadiusPx + 1.5 : kOriginPointRadiusPx;
      canvas.drawCircle(g.centre, radius, Paint()..color = fill.withValues(alpha: opacity));
      canvas.drawCircle(
        g.centre,
        radius,
        Paint()
          ..color = Color.fromRGBO(0, 0, 0, 0.8 * opacity)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
  }

  @override
  bool shouldRepaint(covariant OriginItemsPainter old) => true;
}

/// The Origin item ids ([kOriginAxisIds] and `"origin"`) among [entities], for [OriginItemsPainter]'s highlights. Only the drawn
/// Origin's own: [occurrenceId] empty (the default) is the live or focused part's, whose items carry an empty id; another part's item,
/// picked from its tree row, is not this one. Origin O4: the component in hand's Origin passes its occurrence path.
Set<String> originItemIdsOf(Iterable<SelectionEntityRef> entities, {String occurrenceId = ''}) => {
      for (final e in entities)
        if (e.occurrenceId != occurrenceId)
          ...const <String>{}
        else if (e.kind == SelectionEntityKind.originPoint)
          'origin'
        else if (e.kind == SelectionEntityKind.originAxis)
          e.originAxis,
    };

/// Origin O4 (`docs/origin-scope.md` section 8, owner decision D5): which placed component's Origin is "in hand" while a mate picker is
/// open - [held] (the last component the pointer was over, [nextInHandOriginPath]), else the component of the latest pick among
/// [selected] (a set keeps the order the picks were made in). Null when that component is not in [placeable] (hidden, outside the
/// focus, or the focused one, whose Origin is the live one already drawn) or there is none.
String? inHandOriginPath({String? held, required Iterable<SelectionEntityRef> selected, required Set<String> placeable}) {
  var path = held;
  if (path == null) {
    for (final e in selected) {
      if (e.occurrenceId.isNotEmpty) path = e.occurrenceId;
    }
  }
  return path != null && placeable.contains(path) ? path : null;
}

/// Origin O4: the component in hand after the pointer moved. The pointer on the in-hand Origin ([onHeldOrigin]) keeps it (its axes
/// reach past the part, over other parts); otherwise a placed component under the pointer ([over], its occurrence path, empty for none)
/// takes its place; over nothing the last one stays in hand.
String? nextInHandOriginPath({String? held, required bool onHeldOrigin, String over = ''}) =>
    onHeldOrigin || over.isEmpty ? held : over;

/// Origin O4: [hitTestOriginItems] on the Origin of the component in hand ([geometry] placed by its world transform), the item's entity
/// carrying [occurrenceId] (the component's root-based path, as its faces' picks do) so a mate sends that occurrence's Origin.
OriginItemHit? hitTestInHandOrigin(
  OriginScreenGeometry geometry,
  Offset cursor,
  String occurrenceId, {
  bool pickPoint = true,
  bool pickAxes = true,
}) {
  final hit = hitTestOriginItems(geometry, cursor, pickPoint: pickPoint, pickAxes: pickAxes);
  if (hit == null) return null;
  return OriginItemHit(
    SelectionEntityRef(kind: hit.entity.kind, originAxis: hit.entity.originAxis, occurrenceId: occurrenceId),
    hit.pixelDistance,
  );
}
