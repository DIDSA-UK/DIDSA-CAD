import 'package:vector_math/vector_math_64.dart';

import 'sketch_3d_state.dart';

/// One step of `/edit`, as it is sent.
typedef Sketch3DStep = Map<String, dynamic>;

Sketch3DStep addPoint(String id, Vector3 at) => {'op': 'add_point', 'id': id, 'x': at.x, 'y': at.y, 'z': at.z};

Sketch3DStep addLine(String id, String a, String b, {bool construction = false}) =>
    {'op': 'add_line', 'id': id, 'a': a, 'b': b, 'construction': construction};

Sketch3DStep addRelation(Sketch3DRelation relation) => {'op': 'add_relation', ...relation.toJson()};

Sketch3DStep addSize(Sketch3DSize size) => {'op': 'add_size', ...size.toJson()};

/// The value of a size that is there.
Sketch3DStep setSize(String id, double value) => {'op': 'set_size', 'id': id, 'value': value};

Sketch3DStep setLine(String id, {required bool construction}) => {'op': 'set_line', 'id': id, 'construction': construction};

/// The server solves with [places] as what is asked for: a point goes there as far as the sketch lets it.
Sketch3DStep move(Map<String, Vector3> places) => {
      'op': 'move',
      'points': {for (final e in places.entries) e.key: [e.value.x, e.value.y, e.value.z]},
    };

Sketch3DStep delete(Iterable<String> ids) => {'op': 'delete', 'ids': [...ids]};

/// [distance] is negative the other way along [axis].
Sketch3DStep pull(Iterable<String> lineIds, String axis, double distance, {int copies = 1, bool join = true}) =>
    {'op': 'pull', 'line_ids': [...lineIds], 'axis': axis, 'distance': distance, 'copies': copies, 'join': join};

/// About a point, or about the middle of a line.
Sketch3DStep mirror(Iterable<String> lineIds, String axis, {String? pointId, String? lineId}) =>
    {'op': 'mirror', 'line_ids': [...lineIds], 'axis': axis, if (pointId != null) 'point_id': pointId, if (lineId != null) 'line_id': lineId};

/// A box frame from one of its bottom corners, [at]: [width] along X, [depth] along Z and [height] along Y, negative the other way. [feet]: with
/// the four lines at the bottom.
Sketch3DStep box(String at, {required double width, required double depth, required double height, bool feet = true}) =>
    {'op': 'box', 'at': at, 'width': width, 'depth': depth, 'height': height, 'feet': feet};

/// Evenly spaced points on a line: [parts] bays, or as many as it takes for none to be wider than [spacing].
Sketch3DStep split(String lineId, {int? parts, double? spacing}) =>
    {'op': 'split', 'line_id': lineId, if (parts != null) 'parts': parts, if (spacing != null) 'spacing': spacing};

/// Rounds the corner at a point. Null takes the bend off.
Sketch3DStep setBend(String pointId, double? radius) => {'op': 'set_bend', 'point_id': pointId, 'radius': radius};

/// [state] after [steps], as long as they only add things that already fit, as a line that was just drawn does, or change or delete things. Null when a
/// step needs the server, or something that is not there.
Sketch3DState? withDrawn(Sketch3DState state, List<Sketch3DStep> steps) {
  final points = [...state.points], lines = [...state.lines], bends = [...state.bends];
  final relations = [...state.relations], sizes = [...state.sizes];
  bool there(List<String> pointIds, [List<String> lineIds = const []]) =>
      pointIds.every((id) => id == originId || points.any((p) => p.id == id)) && lineIds.every((id) => lines.any((l) => l.id == id));
  for (final s in steps) {
    switch (s['op']) {
      case 'add_point':
        points.add(Sketch3DPoint.fromJson(s));
      case 'add_line':
        final l = Sketch3DLine.fromJson(s);
        if (!there([l.a, l.b])) return null;
        lines.add(l);
        // Three lines meet there now.
        bends.removeWhere((b) => b.pointId == l.a || b.pointId == l.b);
      case 'add_relation':
        final r = Sketch3DRelation.fromJson(s);
        if (!there(r.points, r.lines)) return null;
        relations.add(r);
      case 'add_size':
        final z = Sketch3DSize.fromJson(s);
        if (!there(z.points, z.lines)) return null;
        sizes.add(z);
      case 'set_line':
        final at = lines.indexWhere((l) => l.id == s['id']);
        if (at < 0) return null;
        lines[at] = Sketch3DLine(lines[at].id, lines[at].a, lines[at].b, construction: s['construction'] as bool);
      case 'set_bend':
        final id = s['point_id'] as String, radius = s['radius'] as num?;
        if (!there([id])) return null;
        // In its place, as the server keeps it.
        final at = bends.indexWhere((b) => b.pointId == id);
        if (at >= 0) bends.removeAt(at);
        if (radius != null) bends.insert(at < 0 ? bends.length : at, Sketch3DBend(id, radius.toDouble()));
      case 'delete':
        final gone = {...(s['ids'] as List).cast<String>()};
        points.removeWhere((p) => gone.contains(p.id));
        lines.removeWhere((l) {
          final goes = gone.contains(l.id) || gone.contains(l.a) || gone.contains(l.b);
          if (goes) {
            gone.add(l.id);
            bends.removeWhere((b) => b.pointId == l.a || b.pointId == l.b);
          }
          return goes;
        });
        relations.removeWhere((r) => [r.id, ...r.points, ...r.lines].any(gone.contains));
        sizes.removeWhere((z) => [z.id, ...z.points, ...z.lines].any(gone.contains));
      default:
        return null;
    }
  }
  return Sketch3DState(points: points, lines: lines, bends: bends, relations: relations, sizes: sizes);
}
