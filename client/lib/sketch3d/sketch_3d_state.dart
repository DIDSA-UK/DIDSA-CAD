/// The 3D sketch as the server and the native file hold it (`docs/3d-sketch-worker-briefs.md`, "Agreed between sessions").
library;

import 'package:vector_math/vector_math_64.dart';

import '../api/document_api_client.dart' show PlaneRefDto, SubShapeRefDto;
import 'fixed_coordinates.dart';

/// The id of the point that always exists, at 0, 0, 0, and is never listed.
const String originId = 'origin';

double _number(Object? v) => (v as num).toDouble();

List<String> _ids(Object? v) => [for (final id in (v as List?) ?? const []) id as String];

class Sketch3DPoint {
  const Sketch3DPoint(this.id, this.at);

  factory Sketch3DPoint.fromJson(Map<String, dynamic> json) =>
      Sketch3DPoint(json['id'] as String, Vector3(_number(json['x']), _number(json['y']), _number(json['z'])));

  final String id;

  /// Never changed in place: a moved point is a new [Sketch3DPoint].
  final Vector3 at;

  Map<String, dynamic> toJson() => {'id': id, 'x': at.x, 'y': at.y, 'z': at.z};
}

class Sketch3DLine {
  const Sketch3DLine(this.id, this.a, this.b, {this.construction = false});

  factory Sketch3DLine.fromJson(Map<String, dynamic> json) =>
      Sketch3DLine(json['id'] as String, json['a'] as String, json['b'] as String, construction: json['construction'] as bool? ?? false);

  final String id;
  final String a;
  final String b;
  final bool construction;

  Map<String, dynamic> toJson() => {'id': id, 'a': a, 'b': b, 'construction': construction};
}

class Sketch3DBend {
  const Sketch3DBend(this.pointId, this.radius);

  factory Sketch3DBend.fromJson(Map<String, dynamic> json) => Sketch3DBend(json['point_id'] as String, _number(json['radius']));

  final String pointId;
  final double radius;

  Map<String, dynamic> toJson() => {'point_id': pointId, 'radius': radius};
}

/// What of the part a relation or size is measured to. Exactly one is set.
class Sketch3DPart {
  const Sketch3DPart({this.plane, this.edge, this.vertex, this.circleCentre, this.edgeMiddle});

  factory Sketch3DPart.fromJson(Map<String, dynamic> json) {
    SubShapeRefDto? shape(String key) => json[key] == null ? null : SubShapeRefDto.fromJson(json[key] as Map<String, dynamic>);
    return Sketch3DPart(
      plane: json['plane'] == null ? null : PlaneRefDto.fromJson(json['plane'] as Map<String, dynamic>),
      edge: shape('edge'),
      vertex: shape('vertex'),
      circleCentre: shape('circle_centre'),
      edgeMiddle: shape('edge_middle'),
    );
  }

  final PlaneRefDto? plane;
  final SubShapeRefDto? edge;
  final SubShapeRefDto? vertex;
  final SubShapeRefDto? circleCentre;
  final SubShapeRefDto? edgeMiddle;

  Map<String, dynamic> toJson() => {
        if (plane != null) 'plane': plane!.toJson(),
        if (edge != null) 'edge': edge!.toJson(),
        if (vertex != null) 'vertex': vertex!.toJson(),
        if (circleCentre != null) 'circle_centre': circleCentre!.toJson(),
        if (edgeMiddle != null) 'edge_middle': edgeMiddle!.toJson(),
      };
}

class Sketch3DRelation {
  const Sketch3DRelation({
    this.id = '',
    required this.kind,
    this.points = const [],
    this.lines = const [],
    this.axes = '',
    this.part,
    this.inferred = false,
  });

  factory Sketch3DRelation.fromJson(Map<String, dynamic> json) => Sketch3DRelation(
        id: json['id'] as String,
        kind: json['kind'] as String,
        points: _ids(json['points']),
        lines: _ids(json['lines']),
        axes: json['axes'] as String? ?? '',
        part: json['part'] == null ? null : Sketch3DPart.fromJson(json['part'] as Map<String, dynamic>),
        inferred: json['inferred'] as bool? ?? false,
      );

  final String id;
  final String kind;
  final List<String> points;
  final List<String> lines;
  final String axes;
  final Sketch3DPart? part;
  final bool inferred;

  /// The same relation with [id], and every point and line id passed through [name].
  Sketch3DRelation named(String id, String Function(String) name) => Sketch3DRelation(
      id: id, kind: kind, points: [...points.map(name)], lines: [...lines.map(name)], axes: axes, part: part, inferred: inferred);

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind,
        'points': points,
        'lines': lines,
        'axes': axes,
        'part': part?.toJson(),
        'inferred': inferred,
      };
}

class Sketch3DSize {
  const Sketch3DSize({
    this.id = '',
    required this.kind,
    this.points = const [],
    this.lines = const [],
    this.axis = '',
    this.plane = '',
    this.part,
    required this.value,
    this.label,
  });

  factory Sketch3DSize.fromJson(Map<String, dynamic> json) => Sketch3DSize(
        id: json['id'] as String,
        kind: json['kind'] as String,
        points: _ids(json['points']),
        lines: _ids(json['lines']),
        axis: json['axis'] as String? ?? '',
        plane: json['plane'] as String? ?? '',
        part: json['part'] == null ? null : Sketch3DPart.fromJson(json['part'] as Map<String, dynamic>),
        value: _number(json['value']),
        label: json['label'],
      );

  final String id;
  final String kind;
  final List<String> points;
  final List<String> lines;
  final String axis;
  final String plane;
  final Sketch3DPart? part;
  final double value;

  /// Where the label is drawn. The server only keeps it.
  final Object? label;

  Sketch3DSize withValue(double to) =>
      Sketch3DSize(id: id, kind: kind, points: points, lines: lines, axis: axis, plane: plane, part: part, value: to, label: label);

  Sketch3DSize named(String id, String Function(String) name) => Sketch3DSize(
      id: id,
      kind: kind,
      points: [...points.map(name)],
      lines: [...lines.map(name)],
      axis: axis,
      plane: plane,
      part: part,
      value: value,
      label: label);

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind,
        'points': points,
        'lines': lines,
        'axis': axis,
        'plane': plane,
        'part': part?.toJson(),
        'value': value,
        'label': label,
      };
}

/// A whole 3D sketch. Never changed in place.
class Sketch3DState {
  Sketch3DState({
    this.points = const [],
    this.lines = const [],
    this.bends = const [],
    this.relations = const [],
    this.sizes = const [],
  });

  factory Sketch3DState.fromJson(Map<String, dynamic> json) {
    List<T> all<T>(String key, T Function(Map<String, dynamic>) one) =>
        [for (final e in (json[key] as List?) ?? const []) one(e as Map<String, dynamic>)];
    return Sketch3DState(
      points: all('points', Sketch3DPoint.fromJson),
      lines: all('lines', Sketch3DLine.fromJson),
      bends: all('bends', Sketch3DBend.fromJson),
      relations: all('relations', Sketch3DRelation.fromJson),
      sizes: all('sizes', Sketch3DSize.fromJson),
    );
  }

  final List<Sketch3DPoint> points;
  final List<Sketch3DLine> lines;
  final List<Sketch3DBend> bends;
  final List<Sketch3DRelation> relations;
  final List<Sketch3DSize> sizes;

  late final Map<String, Vector3> _places = {originId: Vector3.zero(), for (final p in points) p.id: p.at};
  late final Map<String, Sketch3DLine> _lines = {for (final l in lines) l.id: l};

  /// Which coordinates the relations and sizes already hold to each other.
  late final FixedCoordinates fixed = FixedCoordinates(this);

  /// Every point with the origin first: the order in which equally near ones are caught.
  Iterable<MapEntry<String, Vector3>> get places => _places.entries;

  Vector3? placeOf(String pointId) => _places[pointId];

  Sketch3DLine? lineById(String id) => _lines[id];

  /// The point at [at], or null.
  String? pointAt(Vector3 at, double tolerance) {
    for (final e in places) {
      if (e.value.distanceTo(at) <= tolerance) return e.key;
    }
    return null;
  }

  late final Map<String, Sketch3DRelation> _relations = {for (final r in relations) r.id: r};
  late final Map<String, Sketch3DSize> _sizes = {for (final s in sizes) s.id: s};

  Sketch3DRelation? relationById(String id) => _relations[id];

  Sketch3DSize? sizeById(String id) => _sizes[id];

  /// Whether there is a point, line, relation or size [id].
  bool has(String id) => _places.containsKey(id) || _lines.containsKey(id) || _relations.containsKey(id) || _sizes.containsKey(id);

  /// The line from [a] to [b] or back.
  Sketch3DLine? lineBetween(String a, String b) {
    for (final l in lines) {
      if (l.a == a && l.b == b || l.a == b && l.b == a) return l;
    }
    return null;
  }

  /// The same sketch with the points of [places] there.
  Sketch3DState moved(Map<String, Vector3> places) => places.isEmpty
      ? this
      : Sketch3DState(
          points: [for (final p in points) if (places[p.id] case final at?) Sketch3DPoint(p.id, at) else p],
          lines: lines,
          bends: bends,
          relations: relations,
          sizes: sizes);

  bool usesPoint(String id) => lines.any((l) => l.a == id || l.b == id);

  Map<String, dynamic> toJson() => {
        'points': [for (final p in points) p.toJson()],
        'lines': [for (final l in lines) l.toJson()],
        'bends': [for (final b in bends) b.toJson()],
        'relations': [for (final r in relations) r.toJson()],
        'sizes': [for (final s in sizes) s.toJson()],
      };
}
