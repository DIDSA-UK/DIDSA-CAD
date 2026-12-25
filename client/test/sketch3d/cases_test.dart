import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/sketch3d/aim.dart';
import 'package:didsa_cad_client/sketch3d/geometry.dart';
import 'package:didsa_cad_client/sketch3d/proposal.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/targets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'fake_sketch_server.dart';

typedef Json = Map<String, dynamic>;

Vector3 vector(Object? v) {
  final [x, y, z] = (v as List).cast<num>();
  return Vector3(x.toDouble(), y.toDouble(), z.toDouble());
}

SubShapeRefDto shape(Object? v) => SubShapeRefDto.fromJson(v as Json);

Aim aimOf(Json a, {double right = 0, double up = 0}) {
  final at0 = (a['reach_at_0'] as num).toDouble(), perMm = (a['reach_per_mm'] as num).toDouble();
  // Moved by a share of the reach where the sketch is, about 5000 mm away.
  final by = at0 + perMm * 5000;
  return Aim.even(
      origin: vector(a['origin']) + vector(a['right']) * (right * by) + vector(a['up']) * (up * by),
      direction: vector(a['direction']),
      right: vector(a['right']),
      up: vector(a['up']),
      at0: at0,
      perMm: perMm);
}

PartTargets partOf(Json? p) {
  if (p == null) return PartTargets.none;
  List<PartPoint> points(String key, PartPointKind kind) => [for (final c in p[key] as List) PartPoint(vector(c['at']), shape(c['ref']), kind)];
  return PartTargets(
    points: [...points('corners', PartPointKind.corner), ...points('middles', PartPointKind.middle), ...points('centres', PartPointKind.centre)],
    edges: [for (final e in p['edges'] as List) PartEdge(vector(e['a']), vector(e['b']), shape(e['ref']))],
    faces: [
      for (final f in p['faces'] as List)
        PartFace(at: vector(f['at']), normal: vector(f['normal']), ref: shape(f['ref']), outline: [for (final v in f['outline'] as List) vector(v)])
    ],
  );
}

DrawMode modeOf(Json m) => DrawMode(
      plane: switch (m['plane']) {
        null => null,
        'front' => SketchPlane.front,
        'right' => SketchPlane.right,
        'top' => SketchPlane.top,
        final Json p => SketchPlane.picked(at: vector(p['at']), normal: vector(p['normal']), ref: PlaneRefDto.fromJson(p['ref'] as Json)),
        final other => throw StateError('plane $other'),
      },
      lock: m['lock'] == null ? null : axisKeys.indexOf(m['lock'] as String),
      snap: m['snap'] as bool,
      infer: m['infer'] as bool,
      other: m['other'] as bool,
    );

DrawFrom? fromOf(Json? f, Sketch3DState state) {
  if (f == null) return null;
  final start = f['start'] as String;
  if (f['base'] == null) return DrawFrom.point(start, state.placeOf(start)!);
  final holds = f['holds'] as Json;
  return DrawFrom(
      start,
      vector(f['base']),
      [
        for (final k in axisKeys)
          if (holds[k] case final Json h) AxisHold(h['point'] as String, (h['offset'] as num).toDouble(), h['offset'] != 0) else null
      ],
      walked: true);
}

Typed typedOf(Json? t) {
  double? one(String k) => (t?[k] as num?)?.toDouble();
  return Typed(length: one('length'), angle: one('angle'), across: one('across'), up: one('up'));
}

void main() {
  final file = jsonDecode(File('../docs/3d-sketch-cases.json').readAsStringSync()) as Json;
  final sketches = file['sketches'] as Json, cases = (file['cases'] as List).cast<Json>();

  test('there are at least 40, each with its own name', () {
    expect(cases.length, greaterThanOrEqualTo(40));
    expect({for (final c in cases) c['name']}, hasLength(cases.length));
  });

  for (final c in cases) {
    final state = Sketch3DState.fromJson(sketches[c['sketch']] as Json);
    final from = fromOf(c['from'] as Json?, state), part = c['part'] as Json?;
    Aimed? run({double right = 0, double up = 0}) => propose(state, aimOf(c['aim'] as Json, right: right, up: up),
        from: from, mode: modeOf(c['mode'] as Json), typed: typedOf(c['typed'] as Json?), part: partOf(part), through: c['through'] as String?);

    test('${c['name']}', () {
      final want = c['expect'] as Json, got = run();
      if (want['nothing'] == true) return expect(got, isNull);
      if (want['cannot'] != null) {
        expect(got, isA<CannotAim>());
        return expect(got!.words, want['cannot']);
      }
      expect(got, isA<Proposal>(), reason: got?.words);
      final p = got! as Proposal;
      expect(p.words, want['words']);
      expect(p.end.distanceTo(vector(want['end'])), lessThan(0.01), reason: '${p.end}');
      expect(p.endId, want['end_id']);
      expect([
        for (final r in p.relations) (r.toJson()..remove('id')..remove('inferred')),
      ], want['relations']);
      expect(p.relations.every((r) => r.inferred), isTrue);
      expect([
        for (final s in p.sizes) (s.toJson()..remove('id')..remove('label')..remove('part')),
      ], want['sizes']);
      expect(p.keepsWords, want['keeps']);
      expect(p.overLine, want['over_line']);
      if (want['off_point'] == null) {
        expect(p.offPoint, isNull);
      } else {
        expect(p.offPoint!.distanceTo(vector(want['off_point'])), lessThan(0.01));
      }
    });

    test('${c['name']} (a server takes it, and nothing in it was already so)', () {
      final p = run();
      if (p is! Proposal) return;
      final face = c['mode']['plane'];
      final server = FakeSketchServer(state, {
        if (face is Json) jsonEncode(face['ref']): [vector(face['at']), vector(face['normal'])],
        if (part != null) ...{
          for (final key in ['corners', 'centres']) for (final t in part[key] as List) jsonEncode(t['ref']): [vector(t['at'])],
          for (final e in part['edges'] as List) jsonEncode(e['ref']): [vector(e['a']), vector(e['b'])],
          for (final f in part['faces'] as List) jsonEncode({'face_ref': f['ref']}): [vector(f['at']), vector(f['normal'])],
        }
      });
      var n = 0;
      server.edit(p.steps(startId: from?.startId, newId: () => 'new${n++}'));
      expect(server.dropped, isEmpty);
    });

    test('${c['name']} (not near the edge of a reach)', () {
      final a = run();
      // A flat face is hit exactly where the aim goes.
      final loose = '${c['expect']['words']}' == 'start on a flat face';
      for (final (r, u) in const [(0.05, 0.0), (-0.05, 0.0), (0.0, 0.05), (0.0, -0.05)]) {
        final b = run(right: r, up: u);
        expect(b?.words, a?.words);
        if (a is! Proposal) continue;
        b as Proposal;
        if (!loose) expect(b.end.distanceTo(a.end), lessThan(0.01), reason: 'moved $r, $u: ${b.end}');
        expect(jsonEncode([b.relations, b.sizes]), jsonEncode([a.relations, a.sizes]));
      }
    });
  }
}
