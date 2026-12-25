/// What the next tap does, for a sketch, an aim and a mode: the rules of `docs/fabrications-investigation.md`, 4.1. Plain functions with
/// nothing remembered between calls (`drawing.dart` remembers); `docs/3d-sketch-cases.json` holds worked cases for this and for VR.
library;

import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart';

import 'aim.dart';
import 'geometry.dart';
import 'kept.dart';
import 'sketch_3d_state.dart';
import 'sketch_3d_steps.dart';
import 'targets.dart';

export 'kept.dart' show AxisHold, Holds, newLine, newPoint, noHolds;

/// Where the next line is drawn from: the point it starts at, and [base], which is somewhere else after a walk.
class DrawFrom {
  const DrawFrom(this.startId, this.base, this.holds, {this.walked = false, this.caught, this.onPlane});

  /// Straight from a point.
  DrawFrom.point(String id, Vector3 at) : this(id, at, [AxisHold(id), AxisHold(id), AxisHold(id)]);

  final String startId;
  final Vector3 base;
  final Holds holds;
  final bool walked;

  /// What the walk came to, and the picked plane it was made on: a point put here is kept on them.
  final Caught? caught;
  final SketchPlane? onPlane;
}

/// What the user has typed. [length] and [angle] go together, or [across] and [up].
class Typed {
  const Typed({this.length, this.angle, this.across, this.up});

  static const Typed nothing = Typed();

  final double? length;

  /// Degrees from "across" towards "up". Up to 90 the quarter follows the cursor; over 90 it is the whole direction.
  final double? angle;
  final double? across;
  final double? up;

  bool get isEmpty => length == null && angle == null && across == null && up == null;
}

class DrawMode {
  const DrawMode({this.plane, this.lock, this.snap = true, this.infer = true, this.other = false});

  /// Null: along the axes.
  final SketchPlane? plane;

  /// The axis locked by hand, for this one line.
  final int? lock;

  /// What catches the cursor.
  final bool snap;

  /// What is kept.
  final bool infer;

  /// G: for a point off the plane, stay on the plane; for one off the locked axis, go to it.
  final bool other;
}

/// What an aim comes to: a [Proposal], or a [CannotAim] that says what is in the way.
sealed class Aimed {
  const Aimed(this.words);

  final String words;
}

class CannotAim extends Aimed {
  const CannotAim(super.words);
}

class Proposal extends Aimed {
  const Proposal(
    super.words, {
    required this.end,
    this.endId,
    this.relations = const [],
    this.sizes = const [],
    this.keeps = const [],
    this.offPoint,
    this.overLine,
    this.axis,
    this.lineLike,
    this.across,
    this.up,
    required this.length,
    this.angle,
    this.holds = noHolds,
    this.free = false,
    this.fromEnd,
    this.caught,
    this.onPlane,
  });

  final Vector3 end;

  /// The point that is already there, or null for a new one ([newPoint]).
  final String? endId;

  /// Without ids; about [newPoint] and [newLine].
  final List<Sketch3DRelation> relations;
  final List<Sketch3DSize> sizes;

  /// What will be kept, in words.
  final List<String> keeps;

  /// The point off the plane or the locked axis that was aimed at. When set, G chooses between it and staying.
  final Vector3? offPoint;

  /// A line that already covers the way there: no second one is laid over it.
  final String? overLine;

  /// The axis the piece from the base runs along.
  final int? axis;

  /// The sloping line this one is parallel or square to.
  final String? lineLike;

  /// From the base: along the plane's two directions, straight, and in degrees from "across" (0 to 90).
  final double? across;
  final double? up;
  final double length;
  final double? angle;

  /// How each coordinate of [end] is fixed, for a walk to carry on from.
  final Holds holds;

  /// For a place on a line or an edge: how far from its nearer end. A typed length is this distance.
  final double? fromEnd;

  /// What it came to, and the picked plane it is on, for a walk to remember.
  final Caught? caught;
  final SketchPlane? onPlane;

  /// Just a place on the plane, for a first point: nothing caught it.
  final bool free;

  String get keepsWords => keeps.isEmpty ? '' : 'Will keep: ${keeps.join(', ')}';

  /// The steps for `/edit`: the point if it is new, the line unless [startId] is null or one is there already, then what is kept.
  List<Sketch3DStep> steps({String? startId, required String Function() newId}) {
    final pointId = endId ?? newId(), lineId = startId == null || overLine != null ? null : newId();
    String name(String id) => id == newPoint ? pointId : id == newLine ? lineId! : id;
    return [
      if (endId == null) addPoint(pointId, end),
      if (lineId != null) addLine(lineId, startId!, pointId),
      for (final r in relations) addRelation(r.named(newId(), name)),
      for (final s in sizes) addSize(s.named(newId(), name)),
    ];
  }
}

/// What a tap at [aim] does. [from] null: it starts a run, on the plane through [through] if there is one. Null: nothing, because the user has
/// not pointed anywhere yet; a tap then finishes. [walking]: a walk is asked about, so what is typed is measured between points, not on a line.
Aimed? propose(
  Sketch3DState state,
  Aim aim, {
  DrawFrom? from,
  DrawMode mode = const DrawMode(),
  Typed typed = Typed.nothing,
  PartTargets part = PartTargets.none,
  String? through,
  bool walking = false,
}) =>
    _Rules(state, aim, mode, typed, part, from, through, walking).aimed();

/// A point at the place a walk has come to ("Start here").
Proposal placeHere(Sketch3DState state, DrawFrom from, {bool infer = true}) {
  return _Rules(state, null, DrawMode(infer: infer), Typed.nothing, PartTargets.none, null, null, false)
      ._finish(_Pick(from.base, 'start here', holds: from.holds, caught: _stillThere(state, from) ? from.caught : null, plane: from.onPlane)) as Proposal;
}

/// Whether what a walk came to is still where the walk ended: the sketch may have changed since.
bool _stillThere(Sketch3DState state, DrawFrom from) {
  final c = from.caught, line = c?.middleOf ?? c?.piece?.line;
  if (c == null || c.at.distanceTo(from.base) > samePlace) return false;
  if (line == null) return true;
  final a = state.placeOf(line.a), b = state.placeOf(line.b);
  if (state.lineById(line.id) == null || a == null || b == null) return false;
  return c.middleOf != null ? ((a + b) * 0.5).distanceTo(from.base) <= samePlace : placeOnPiece(from.base, a, b) != null;
}

/// How far along which axis a pull goes, from [base]. Null: not pointed anywhere yet.
Aimed? proposePull(Sketch3DState state, Aim aim, Vector3 base,
    {int? lock, double? typed, bool snap = true, int lines = 1, PartTargets part = PartTargets.none}) {
  final rules = _Rules(state, aim, DrawMode(lock: lock, snap: snap), Typed(length: typed), part, DrawFrom(originId, base, noHolds), null, false);
  if (aim.gap(base) < Reach.still) return null;
  if (typed != null && typed <= samePlace) return const CannotAim(typeMore);
  if (lock != null && typed == null && snap) {
    if (rules._offAxis(base, lock, stay: true, pulling: true) case final pick?) return rules._pulled(pick, lines);
  }
  return switch (rules._rail(base)) { _Pick p => rules._pulled(p, lines), final CannotAim c => c, _ => null };
}

/// Where a mirror goes: about a point or the middle of a line, along one axis.
class MirrorProposal extends Aimed {
  const MirrorProposal(super.words, this.at, this.axis, {this.pointId, this.lineId});

  final Vector3 at;
  final int axis;
  final String? pointId;
  final String? lineId;
}

/// Mirrors [lineIds]. Along the locked axis, else along the line whose middle was caught, else level, the way the lines are further from it.
MirrorProposal? proposeMirror(Sketch3DState state, Aim aim, Iterable<String> lineIds, {int? lock}) {
  final caught = Targets(state, PartTargets.none, aim).point();
  if (caught == null) return null;
  var axis = lock;
  final l = caught.middleOf;
  if (axis == null && l != null) axis = axisOf(state.placeOf(l.b)! - state.placeOf(l.a)!);
  if (axis == null) {
    final ends = [
      for (final id in lineIds)
        if (state.lineById(id) case final l?) ...[state.placeOf(l.a)!, state.placeOf(l.b)!]
    ];
    final middle = ends.fold(Vector3.zero(), (Vector3 sum, p) => sum + p) / math.max(ends.length, 1).toDouble() - caught.at;
    axis = middle.x.abs() >= middle.z.abs() - 1e-9 ? 0 : 2;
  }
  return MirrorProposal('mirror along ${axisNames[axis]} about ${_nameOf(caught)}', caught.at, axis, pointId: caught.pointId, lineId: l?.id);
}

const String typeMore = 'Type a length more than 0';
const String typeLessAngle = 'Type an angle less than 360';
const String moveFirst = 'Move in a direction first';
const String partlyThere = 'A line is already there part of the way. Go to its end first';

String edgeOn(SketchPlane plane) => 'The ${plane.name} plane is edge on. Turn the view, or pick another plane.';

/// Whether [plane] is too nearly edge on to draw on.
bool isEdgeOn(SketchPlane plane, Aim aim) => plane.normal.dot(aim.direction).abs() < 0.15;

String _nameOf(Caught c) {
  if (c.pointId != null) return c.pointId == originId ? 'the origin' : 'an existing point';
  if (c.middleOf != null) return 'the middle of a line';
  if (c.partPoint case final p?) {
    return switch (p.kind) {
      PartPointKind.corner => 'a corner of the part',
      PartPointKind.centre => 'the centre of a hole',
      PartPointKind.middle => 'the middle of an edge',
    };
  }
  if (c.face != null) return 'a flat face';
  return c.piece!.line != null ? 'a line' : 'an edge';
}

/// A place the aim came to, before it is known what of it is kept.
class _Pick {
  _Pick(this.at, this.why,
      {this.caught, this.holds = noHolds, this.levels = noHolds, this.plane, this.axis, this.length, this.angle, this.like, this.square = false, this.off, this.met = false, this.free = false, this.measured = false});

  final Vector3 at;
  final String why;
  final Caught? caught;

  /// Coordinates held by where the line comes from, or typed; and by points it is level with.
  final Holds holds;
  final Holds levels;

  /// The picked plane or face of the part it was drawn on.
  final SketchPlane? plane;

  /// The axis it runs along from the base, when that is what caught it.
  final int? axis;

  /// Typed.
  final double? length;
  final double? angle;

  final Piece? like;
  final bool square;
  final Vector3? off;

  /// It stopped at something the axis or slope meets.
  final bool met;
  final bool free;

  /// It is so far from the end of the line or edge that caught it.
  final bool measured;
}

class _Rules {
  _Rules(this.state, this._aim, this.mode, this.typed, this.part, this.from, this.through, this.walking);

  final Sketch3DState state;
  final Aim? _aim;
  final DrawMode mode;
  final Typed typed;
  final PartTargets part;
  final DrawFrom? from;
  final String? through;
  final bool walking;

  Aim get aim => _aim!;
  late final Targets targets = Targets(state, part, aim);

  Aimed? aimed() {
    if (typed.length case final v? when v <= samePlace) return const CannotAim(typeMore);
    if (typed.angle case final v? when v >= 360) return const CannotAim(typeLessAngle);
    if ((typed.across ?? 1) <= samePlace && (typed.up ?? 1) <= samePlace) return const CannotAim(typeMore);
    final Object? found;
    if (from case final f?) {
      if (aim.gap(f.base) < Reach.still) return null;
      found = mode.plane != null ? _onPlane(mode.plane!, f.base) : _onAxes(f.base);
    } else {
      found = _start();
    }
    return switch (found) { final _Pick p => _finish(p), final CannotAim c => c, _ => null };
  }

  // Where a run starts.

  Object? _start() {
    if (typed.across == null && typed.up == null && mode.snap) {
      // A typed distance is along a line, also from its very end or near its middle.
      final on = typed.length != null ? _onPiece((_) => true) : null;
      if (on != null) return on;
      if (targets.point() case final c?) return _Pick(c.at, 'start at ${_nameOf(c)}', caught: c);
      if (_onPiece((_) => true) case final on?) return on;
      if (mode.plane == null) {
        if (targets.face() case final c?) return _Pick(c.at, 'start on a flat face', caught: c);
      }
    }
    final plane = mode.plane;
    return plane == null ? null : _placeOnPlane(plane);
  }

  /// A first point anywhere on the plane.
  Object? _placeOnPlane(SketchPlane plane) {
    final id = through ?? (plane.at == null ? originId : null);
    final b = id == null ? plane.at! : state.placeOf(id) ?? Vector3.zero();
    if (isEdgeOn(plane, aim)) return CannotAim(edgeOn(plane));
    final hit = _hit(plane, b);
    if (hit == null) return const CannotAim('Point at the plane');
    final holds = [...noHolds], levels = [...noHolds];
    if (plane.at == null && id != null) holds[plane.axis!] = AxisHold(id);
    double one(Vector3 unit, double by, double? typed) {
      final k = axisOf(unit, 1e-6);
      if (typed != null) {
        final v = by < 0 ? -typed : typed;
        if (k != null && id != null) holds[k] = AxisHold(id, v, true);
        return v;
      }
      final (v, level) = _level(b, unit, by, hit);
      if (k != null) levels[k] = level;
      return v;
    }

    final d = hit - b, a = one(plane.across, d.dot(plane.across), typed.across), u = one(plane.up, d.dot(plane.up), typed.up);
    return _Pick(b + plane.across * a + plane.up * u, 'start at this place on the plane',
        holds: holds, levels: levels, plane: plane.at == null ? null : plane, free: true);
  }

  // Along the axes.

  Object? _onAxes(Vector3 b) {
    final lock = mode.lock;
    if (lock != null) {
      if (typed.isEmpty && mode.snap) {
        if (_offAxis(b, lock, stay: !mode.other) case final pick?) return pick;
      }
      return _rail(b);
    }
    if (mode.snap) {
      if (typed.isEmpty) {
        if (targets.point(allowed: (p) => !_same(p, b)) case final c?) return _to(c);
      }
      // Asked without the typed length too, so that typing does not change what was caught.
      final on = _isOnPoint(b) ? null : _onPiece((p) => placeOnPiece(b, p.a, p.b) == null);
      if (on is _Pick || on is CannotAim) {
        final rail = _rail(b, typing: false);
        if (rail is! _Pick || !rail.met || aim.gap(rail.at) >= Reach.meets) return on;
      }
    }
    return _rail(b);
  }

  /// Digits typed while the aim is on a point go towards it. They are not a distance along a line that happens to end there.
  bool _isOnPoint(Vector3 b) => typed.length != null && targets.point(allowed: (p) => !_same(p, b)) != null;

  _Pick _to(Caught c, {Vector3? off, String? what}) => _Pick(c.at, 'to ${what ?? _nameOf(c)}', caught: c, off: off);

  /// A place on a line or an edge; a typed length is the distance from its nearer end.
  Object? _onPiece(bool Function(Piece) allowed) {
    if (typed.angle != null) return null;
    final eye = targets.onPiece(allowed: allowed);
    if (eye == null) return null;
    final p = eye.piece!, l = p.direction.length, q = typed.length;
    if (q != null && q > l + samePlace) {
      return CannotAim('That ${p.line != null ? 'line' : 'edge'} is only ${plainNumber(l)} mm long');
    }
    final c = q == null ? eye : targets.onPiece(allowed: allowed, typed: q)!;
    final holds = [...noHolds];
    if (q != null && p.line != null) {
      final k = axisOf(p.direction);
      final near = c.fromA ? p.line!.a : p.line!.b;
      if (k != null) holds[k] = AxisHold(near, c.at[k] - state.placeOf(near)![k], true);
    }
    final where = '${plainNumber(c.distance)} mm from the end of ${_nameOf(c)}';
    return _Pick(c.at, from == null ? 'start $where' : 'to $where', caught: c, holds: holds, measured: true);
  }

  /// A point off the locked axis: in line with it on the axis, or the point itself.
  _Pick? _offAxis(Vector3 b, int axis, {required bool stay, bool pulling = false}) {
    final c = targets.point(allowed: (p) => !_same(p, b), pointReach: Reach.meets);
    if (c == null) return null;
    final f = b.clone()..[axis] = c.at[axis];
    if (_same(f, c.at)) return _to(c);
    if (_same(f, b)) return pulling ? null : _to(c);
    if (!stay) return _to(c, off: c.at, what: 'a point off the axis');
    final levels = [...noHolds];
    if (c.pointId != null) levels[axis] = AxisHold(c.pointId!);
    return _Pick(f, 'along ${axisNames[axis]}, in line with a point off the axis',
        holds: _railHolds(axis), levels: levels, axis: axis, off: c.at);
  }

  /// Along the axis that looks nearest to the way the aim lies from [b], or the locked one.
  Object? _rail(Vector3 b, {bool typing = true}) {
    final way = aim.fromPoint(b);
    int? axis;
    var best = -1.0, sign = 1.0;
    for (var k = 0; k < 3; k++) {
      if (mode.lock != null && mode.lock != k) continue;
      final seen = aim.seen(axisVector(k)), l = seen.length;
      if (l < 0.18) continue;
      final c = way.dot(seen) / (way.length * l);
      if (c.abs() <= best + 1e-9) continue;
      best = c.abs();
      axis = k;
      sign = c < 0 ? -1 : 1;
    }
    if (axis == null) return CannotAim('${axisNames[mode.lock!]} points at you. Turn the view to draw along it.');
    if (best <= 0.05) return CannotAim('Point along ${axisNames[axis]}, or take the lock off');
    final unit = axisVector(axis, sign), along = 'along ${axisNames[axis]}';
    if (typing && typed.length != null) {
      return _Pick(b + unit * typed.length!, along, holds: _railHolds(axis), axis: axis, length: typed.length);
    }
    final stop = _stop(b, unit, aim.along(b, unit));
    return _Pick(stop.at, [along, ...stop.why].join(', '),
        caught: stop.caught, holds: _railHolds(axis), levels: stop.levels, axis: axis, met: stop.caught != null);
  }

  /// Along [axis] the other two coordinates stay what they are at the base.
  Holds _railHolds(int axis) => [for (var k = 0; k < 3; k++) k == axis ? null : from!.holds[k]];

  /// How far to go along [unit], which is [by] by eye: to what it meets, level with a point, or a round length.
  ({Vector3 at, Caught? caught, Holds levels, List<String> why}) _stop(Vector3 b, Vector3 unit, double by) {
    final seen = aim.seen(unit).length;
    double off(double q) => (q - by).abs() * seen / aim.reachAt(b + unit * q);
    if (mode.snap) {
      Caught? met;
      var near = Reach.meets;
      for (final (q, c) in targets.meets(b, unit)) {
        if (off(q) >= near - 1e-9) continue;
        near = off(q);
        met = c;
      }
      if (met != null) return (at: met.at, caught: met, levels: noHolds, why: ['meets ${_nameOf(met)}']);
      near = Reach.levelOnAxis;
      double? to;
      final levels = [...noHolds];
      for (final p in state.places) {
        for (var k = 0; k < 3; k++) {
          if (unit[k].abs() < 0.05) continue;
          final q = (p.value[k] - b[k]) / unit[k];
          if (q <= samePlace || off(q) >= near - 1e-9) continue;
          near = off(q);
          to = q;
          levels.setAll(0, noHolds);
          levels[k] = AxisHold(p.key);
        }
      }
      if (to != null) return (at: b + unit * to, caught: null, levels: levels, why: ['level with a point']);
    }
    final step = niceStep(Reach.step * aim.reachAt(b + unit * by) / math.max(seen, 0.05));
    return (at: b + unit * math.max(step, roundTo(by, step)), caught: null, levels: noHolds, why: const []);
  }

  // On a plane.

  /// Where the aim hits [plane] moved to go through [at].
  Vector3? _hit(SketchPlane plane, Vector3 at) {
    final d = (at - aim.origin).dot(plane.normal) / aim.direction.dot(plane.normal);
    return d < 0 ? null : aim.origin + aim.direction * d;
  }

  /// [by] along [unit] from [b], stopped level with a point, else rounded.
  (double, AxisHold?) _level(Vector3 b, Vector3 unit, double by, Vector3 hit) {
    final seen = aim.seen(unit).length, reach = aim.reachAt(hit), k = axisOf(unit, 1e-6);
    if (mode.snap && k != null) {
      double? to;
      String? id;
      var near = Reach.levelOnPlane;
      for (final p in state.places) {
        final q = (p.value[k] - b[k]) * unit[k], off = (q - by).abs() * seen / reach;
        if (off >= near - 1e-9) continue;
        near = off;
        to = q;
        id = p.key;
      }
      if (to != null) return (to, AxisHold(id!));
    }
    return (roundTo(by, niceStep(Reach.step * reach / math.max(seen, 0.05))), null);
  }

  Object? _onPlane(SketchPlane plane, Vector3 b) {
    if (isEdgeOn(plane, aim)) return CannotAim(edgeOn(plane));
    if (mode.snap && typed.isEmpty) {
      if (targets.point(allowed: (p) => !_same(p, b) && plane.holds(p, b)) case final c?) return _to(c);
      if (_offPlane(plane, b) case final pick?) return pick;
      if (targets.through(plane, b) case final c? when !_same(c.at, b)) {
        final what = c.piece!.line != null ? 'a line' : 'an edge';
        return _planePick(plane, b, c.at, 'to where $what passes through the plane', caught: c);
      }
    }
    final hit = _hit(plane, b);
    if (hit == null) return const CannotAim('Point at the plane');
    var a = (hit - b).dot(plane.across), u = (hit - b).dot(plane.up);
    if (typed.across != null || typed.up != null) return _acrossUp(plane, b, a, u, hit);

    _Pick? on;
    if (mode.snap && typed.angle == null && !_isOnPoint(b)) {
      bool inPlane(Piece p) => plane.holds(p.a, b) && plane.holds(p.b, b) && placeOnPiece(b, p.a, p.b) == null;
      final found = _onPiece(inPlane);
      if (found is CannotAim) return found;
      on = found as _Pick?;
    }
    if (typed.angle != null) return _atAngle(plane, b, a, u);

    // Untyped angle: along one of the plane's directions, like a sloping line, or every 15 degrees.
    double? degrees;
    Piece? like;
    var square = false;
    if (mode.snap) {
      final reach = aim.reachAt(hit), offAcross = a.abs() * aim.seen(plane.across).length / reach, offUp = u.abs() * aim.seen(plane.up).length / reach;
      if (offUp < Reach.levelOnPlane && offUp <= offAcross) {
        u = 0;
      } else if (offAcross < Reach.levelOnPlane) {
        a = 0;
      }
      final now = math.atan2(u, a) * 180 / math.pi;
      if (a == 0 || u == 0) degrees = now;
      if (typed.length == null) {
        if (axisOf(plane.across * a + plane.up * u, 1e-9 * hit.distanceTo(b)) == null) {
          var near = 2.6;
          for (final p in targets.pieces) {
            if (p.line == null || axisOf(p.direction) != null || !plane.holds(p.a, b) || !plane.holds(p.b, b)) continue;
            final its = math.atan2(p.direction.dot(plane.up), p.direction.dot(plane.across)) * 180 / math.pi;
            final off = (now - its) - ((now - its) / 90).round() * 90;
            if (off.abs() >= near - 1e-9) continue;
            near = off.abs();
            like = p;
            square = ((now - its) / 90).round().isOdd;
            degrees = now - off;
          }
        }
        final z = (now / 15).round() * 15.0;
        if (degrees == null && (now - z).abs() < 2.2) degrees = z;
      } else if (degrees == null) {
        final z = (now / 15).round() * 15.0;
        degrees = (now - z).abs() < 4 ? z : now.roundToDouble();
      }
    } else if (typed.length != null) {
      degrees = (math.atan2(u, a) * 180 / math.pi).roundToDouble();
    }

    if (typed.length != null) {
      if (on != null) return on;
      final unit = _unit(plane, degrees!);
      return _planePick(plane, b, b + unit * typed.length!, _slopeWords(plane, unit, degrees),
          straight: mode.snap && _isRight(degrees), length: typed.length);
    }
    if (degrees != null) {
      final unit = _unit(plane, degrees), stop = _stop(b, unit, math.max(0, a * unit.dot(plane.across) + u * unit.dot(plane.up)));
      if (stop.caught == null && on != null) return on;
      return _planePick(
          plane, b, stop.at, [if (like != null) square ? 'square to a line' : 'parallel to a line' else _slopeWords(plane, unit, degrees), ...stop.why].join(', '),
          caught: stop.caught, levels: stop.levels, straight: _isRight(degrees) && like == null, like: like, square: square);
    }
    if (on != null) return on;
    return _byEye(plane, b, a, u, hit);
  }

  static bool _isRight(double degrees) => (degrees / 90 - (degrees / 90).round()).abs() < 1e-9;

  static Vector3 _unit(SketchPlane plane, double degrees) {
    if (_isRight(degrees)) {
      return switch ((degrees / 90).round() % 4) { 0 => plane.across.clone(), 1 => plane.up.clone(), 2 => -plane.across, _ => -plane.up };
    }
    final r = degrees * math.pi / 180;
    return plane.across * math.cos(r) + plane.up * math.sin(r);
  }

  /// "along X", or the angle from "across", 0 to 90.
  String _slopeWords(SketchPlane plane, Vector3 unit, double degrees) {
    if (_isRight(degrees) && mode.snap) {
      if (axisOf(unit, 1e-9) case final k?) return 'along ${axisNames[k]}';
    }
    return 'at ${plainNumber(_acute(degrees))}°';
  }

  static double _acute(double degrees) {
    final d = degrees.abs() % 180;
    return d > 90 ? 180 - d : d;
  }

  /// Off the plane: to the point itself, or with G in line with it on the plane.
  _Pick? _offPlane(SketchPlane plane, Vector3 b) {
    final c = targets.point(allowed: (p) => !_same(p, b) && !plane.holds(p, b), pointReach: Reach.meets);
    if (c == null) return null;
    final f = c.at - plane.normal * plane.heightOf(c.at, b);
    if (_same(f, b)) return _to(c);
    if (!mode.other) return _to(c, off: c.at, what: c.middleOf != null ? 'the middle of a line off the plane' : 'a point off the plane');
    final levels = [...noHolds];
    if (c.pointId != null && plane.axis != null) {
      for (var k = 0; k < 3; k++) {
        if (k != plane.axis) levels[k] = AxisHold(c.pointId!);
      }
    }
    return _planePick(plane, b, f, 'in line with a point off the plane', levels: levels, off: c.at);
  }

  /// No angle caught it: across and up each stop level with points, or at round numbers.
  Object? _byEye(SketchPlane plane, Vector3 b, double a, double u, Vector3 hit) {
    final levels = [...noHolds];
    double one(Vector3 unit, double by) {
      final (v, level) = _level(b, unit, by, hit);
      if (level != null) levels[axisOf(unit, 1e-6)!] = level;
      return v;
    }

    final at = b + plane.across * one(plane.across, a) + plane.up * one(plane.up, u);
    if (_same(at, b)) return const CannotAim(moveFirst);
    return _planePick(plane, b, at, ['at ${_angleOf(plane, at - b)}°', if (levels.any((l) => l != null)) 'level with a point'].join(', '), levels: levels);
  }

  String _angleOf(SketchPlane plane, Vector3 d) => plainNumber(_acute(math.atan2(d.dot(plane.up), d.dot(plane.across)) * 180 / math.pi));

  /// Across, up or both typed; the other one by eye.
  Object? _acrossUp(SketchPlane plane, Vector3 b, double a, double u, Vector3 hit) {
    final typedHolds = [...noHolds], levels = [...noHolds];
    double one(Vector3 unit, double by, double? typed) {
      final k = axisOf(unit, 1e-6);
      if (typed != null) {
        final v = typed <= samePlace ? 0.0 : by < 0 ? -typed : typed;
        if (k != null) typedHolds[k] = from!.holds[k]?.plus(v * unit[k]);
        return v;
      }
      if (mode.snap && by.abs() * aim.seen(unit).length / aim.reachAt(hit) < Reach.levelOnPlane) {
        if (k != null) levels[k] = from!.holds[k];
        return 0;
      }
      final (v, level) = _level(b, unit, by, hit);
      if (k != null) levels[k] = level;
      return v;
    }

    final x = one(plane.across, a, typed.across), y = one(plane.up, u, typed.up), at = b + plane.across * x + plane.up * y;
    if (_same(at, b)) return const CannotAim(moveFirst);
    final k = x == 0 || y == 0 ? axisOf(at - b) : null;
    return _planePick(plane, b, at, k != null ? 'along ${axisNames[k]}' : 'at ${_angleOf(plane, at - b)}°', levels: levels, typedHolds: typedHolds, axis: k);
  }

  /// The angle typed, and maybe the length.
  Object? _atAngle(SketchPlane plane, Vector3 b, double a, double u) {
    var degrees = typed.angle!;
    if (degrees <= 90) {
      // The quarter the cursor is in.
      if (a < 0) degrees = 180 - degrees;
      if (u < 0) degrees = -degrees;
    }
    final unit = _unit(plane, degrees), right = _isRight(degrees), axis = right ? axisOf(unit, 1e-9) : null;
    final typedHolds = [...noHolds];
    if (axis != null) {
      // 0 or 90 is no size: the coordinate it leaves alone is the same as where the line comes from.
      final other = axisOf(unit.dot(plane.across).abs() > 0.5 ? plane.up : plane.across, 1e-6);
      if (other != null) typedHolds[other] = from!.holds[other]?.plus(0);
    }
    final slope = right ? null : _acute(degrees), words = axis != null ? 'along ${axisNames[axis]}' : 'at ${plainNumber(_acute(degrees), 3)}°';
    if (typed.length case final length?) {
      return _planePick(plane, b, b + unit * length, words, typedHolds: typedHolds, axis: axis, length: length, angle: slope);
    }
    final stop = _stop(b, unit, math.max(0, a * unit.dot(plane.across) + u * unit.dot(plane.up)));
    return _planePick(plane, b, stop.at, [words, ...stop.why].join(', '),
        caught: stop.caught, levels: stop.levels, typedHolds: typedHolds, axis: axis, angle: slope);
  }

  /// A place on [plane]. [straight]: it was caught by one of the plane's own directions.
  _Pick _planePick(SketchPlane plane, Vector3 b, Vector3 at, String why,
      {Caught? caught, Holds levels = noHolds, Holds typedHolds = noHolds, bool straight = false, int? axis, double? length, double? angle, Piece? like, bool square = false, Vector3? off}) {
    final along = axis ?? (straight ? axisOf(at - b) : null), holds = [...noHolds];
    if (along != null) {
      holds.setAll(0, _railHolds(along));
    } else if (plane.at == null) {
      holds[plane.axis!] = from!.holds[plane.axis!];
    }
    for (var k = 0; k < 3; k++) {
      if (typedHolds[k] != null) holds[k] = typedHolds[k];
    }
    return _Pick(at, why,
        caught: caught, holds: holds, levels: levels, plane: plane.at == null ? null : plane, axis: along, length: length, angle: angle, like: like, square: square, off: off);
  }

  static bool _same(Vector3 a, Vector3 b) => a.distanceTo(b) <= samePlace;

  // What is kept.

  Aimed _finish(_Pick pick) {
    final startId = from?.startId, start = startId == null ? null : state.placeOf(startId), at = pick.at;
    final endId = pick.caught?.pointId ?? state.pointAt(at, samePlace);
    if (start != null && !walking && (endId == startId || _same(at, start))) return const CannotAim(moveFirst);
    final base = from?.base ?? start ?? at, along = axisOf(at - base);
    // Measured from where the user is now, that is not from the start of a line.
    final indirect = from == null || from!.walked || walking;

    String? over;
    if (start != null && !walking) {
      final (covered, line) = _covered(start, at);
      if (covered && line == null) return const CannotAim(partlyThere);
      over = line;
    }

    // A length is a size of the new line. After a walk, or with no new line, it is a distance along the axis from a point.
    final holds = [...pick.holds];
    final onLine = pick.length != null && !indirect && over == null;
    if (pick.length != null && !onLine && pick.axis != null) {
      final k = pick.axis!;
      holds[k] = from!.holds[k]?.plus(at[k] - base[k]);
    }
    // Going to something that happens to be straight along an axis keeps that too, as closing a loop does in the 2D sketcher.
    if (pick.caught != null && !indirect && along != null && pick.holds.every((h) => h == null)) holds.setAll(0, _railHolds(along));

    // Between two points that are both there already, only a line straight along an axis, or a typed number, says anything new.
    if (endId != null && (start == null || axisOf(at - start) == null)) {
      for (var k = 0; k < 3; k++) {
        if (holds[k]?.typed == false) holds[k] = null;
      }
    }

    final carried = <AxisHold?>[
      for (var k = 0; k < 3; k++) endId != null ? AxisHold(endId) : holds[k] ?? pick.levels[k],
    ];

    final kept = Kept(state, at, startId: startId, endId: endId, over: over, infer: mode.infer, drawnOn: mode.plane);
    if (endId == null || over == null) {
      kept.caught(pick.caught);
      kept.holds(holds);
      kept.plane(pick.plane, start);
      if (onLine) kept.length(start!, pick.length!);
      if (pick.angle != null && !indirect && over == null && mode.plane!.axis != null) {
        kept.slope(start!, mode.plane!.axis!, pick.angle!);
      }
      if (endId == null) kept.holds(pick.levels);
      if (pick.like != null && !indirect && over == null) kept.like(pick.like!, pick.square, at - base);
    }

    final d = at - base, plane = mode.plane;
    final a = plane == null || from == null ? null : d.dot(plane.across), u = plane == null || from == null ? null : d.dot(plane.up);
    return Proposal(
      _words(pick, start, endId, over),
      end: at,
      endId: endId,
      relations: kept.relations,
      sizes: kept.sizes,
      keeps: kept.words(start),
      offPoint: pick.off,
      overLine: over,
      axis: along,
      lineLike: pick.like?.line?.id,
      across: a,
      up: u,
      length: d.length,
      angle: a == null ? null : _acute(math.atan2(u!, a) * 180 / math.pi),
      holds: carried,
      free: pick.free,
      fromEnd: pick.measured ? pick.caught!.distance : null,
      caught: pick.caught,
      onPlane: pick.plane,
    );
  }

  /// Whether lines that are there already cover any of the way from [start] to [end], and if they cover all of it the one that [end] is on.
  (bool, String?) _covered(Vector3 start, Vector3 end) {
    final way = end - start, l = way.length, unit = way / l;
    final pieces = <(double, double, String)>[];
    for (final line in state.lines) {
      final a = state.placeOf(line.a), b = state.placeOf(line.b);
      if (a == null || b == null) continue;
      final its = b - a, length = its.length;
      if (length <= samePlace) continue;
      // In one line: the ends of the shorter one are on the longer one.
      double off(Vector3 p, Vector3 on, Vector3 u) => ((p - on) - u * (p - on).dot(u)).length;
      final apart = length < l ? math.max(off(a, start, unit), off(b, start, unit)) : math.max(off(start, a, its / length), off(end, a, its / length));
      if (apart > samePlace) continue;
      final p = (a - start).dot(unit), q = (b - start).dot(unit);
      final from = math.max(0.0, math.min(p, q)), to = math.min(l, math.max(p, q));
      if (to - from > samePlace) pieces.add((from, to, line.id));
    }
    if (pieces.isEmpty) return (false, null);
    pieces.sort((a, b) => a.$1.compareTo(b.$1));
    var reached = 0.0;
    String? last;
    for (final (from, to, id) in pieces) {
      if (from > reached + samePlace) return (true, null);
      if (to > reached) {
        reached = to;
        last = id;
      }
    }
    return (true, reached >= l - samePlace ? last : null);
  }

  String _words(_Pick pick, Vector3? start, String? endId, String? over) {
    if (from == null) return pick.why;
    if (over != null) return 'carry on ${pick.why}: a line is already there';
    if (from!.walked && !pick.why.startsWith('to ')) {
      final k = axisOf(pick.at - start!);
      return k == null ? 'line sloping to here' : 'line along ${axisNames[k]}';
    }
    return 'line ${pick.why}';
  }

  Proposal _pulled(_Pick pick, int lines) {
    final d = pick.at - from!.base, k = axisOf(d);
    return Proposal('pull ${lines == 1 ? '1 line' : '$lines lines'} ${pick.why}',
        end: pick.at, axis: k ?? pick.axis, length: d.length, offPoint: null);
  }
}
