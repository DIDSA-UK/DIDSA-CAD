import 'package:vector_math/vector_math_64.dart';

import 'sketch_3d_state.dart';

/// One step of `/edit`, as it is sent.
typedef Sketch3DStep = Map<String, dynamic>;

Sketch3DStep addPoint(String id, Vector3 at) => {'op': 'add_point', 'id': id, 'x': at.x, 'y': at.y, 'z': at.z};

Sketch3DStep addLine(String id, String a, String b, {bool construction = false}) =>
    {'op': 'add_line', 'id': id, 'a': a, 'b': b, 'construction': construction};

Sketch3DStep addRelation(Sketch3DRelation relation) => {'op': 'add_relation', ...relation.toJson()};

Sketch3DStep addSize(Sketch3DSize size) => {'op': 'add_size', ...size.toJson()};

Sketch3DStep delete(Iterable<String> ids) => {'op': 'delete', 'ids': [...ids]};

/// [distance] is negative the other way along [axis].
Sketch3DStep pull(Iterable<String> lineIds, String axis, double distance, {int copies = 1, bool join = true}) =>
    {'op': 'pull', 'line_ids': [...lineIds], 'axis': axis, 'distance': distance, 'copies': copies, 'join': join};

/// About a point, or about the middle of a line.
Sketch3DStep mirror(Iterable<String> lineIds, String axis, {String? pointId, String? lineId}) =>
    {'op': 'mirror', 'line_ids': [...lineIds], 'axis': axis, if (pointId != null) 'point_id': pointId, if (lineId != null) 'line_id': lineId};

/// [state] after [steps], as long as they only add things that already fit, as a line that was just drawn does, or delete things. Null when a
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
      case 'add_relation':
        final r = Sketch3DRelation.fromJson(s);
        if (!there(r.points, r.lines)) return null;
        relations.add(r);
      case 'add_size':
        final z = Sketch3DSize.fromJson(s);
        if (!there(z.points, z.lines)) return null;
        sizes.add(z);
      case 'delete':
        final gone = {...(s['ids'] as List).cast<String>()};
        points.removeWhere((p) => gone.contains(p.id));
        lines.removeWhere((l) => gone.contains(l.id) || gone.contains(l.a) || gone.contains(l.b));
        gone.addAll([for (final l in state.lines) if (!lines.contains(l)) l.id]);
        bends.removeWhere((b) => gone.contains(b.pointId));
        relations.removeWhere((r) => [r.id, ...r.points, ...r.lines].any(gone.contains));
        sizes.removeWhere((z) => [z.id, ...z.points, ...z.lines].any(gone.contains));
      default:
        return null;
    }
  }
  return Sketch3DState(points: points, lines: lines, bends: bends, relations: relations, sizes: sizes);
}
