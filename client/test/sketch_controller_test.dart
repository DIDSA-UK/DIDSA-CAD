import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart' show Offset, Rect, Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/api/dimension_label_placement.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'support/sketch_shape_vectors.dart';
import 'support/sketch_vectors.dart' show constraintToWire, r10;
import 'support/slvs_reference/slvs_bindings.dart';
import 'support/slvs_reference/solvespace_clamp.dart';
import 'package:didsa_cad_client/sketch/label_drag_resolver.dart';
import 'package:didsa_cad_client/sketch/sketch_canvas.dart' show dimensionLabelAt, dimensionLabelCenterScreen;
import 'package:didsa_cad_client/sketch/sketch_controller.dart';
import 'package:didsa_cad_client/sketch/sketch_screen.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, SizedBox;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:didsa_cad_client/sketch/view_transform.dart';
import 'package:didsa_cad_client/viewport3d/mouse_navigation.dart' show SelectClick;

/// Milestone B/E's host-built didsa_slvs_ffi library, if it's been built
/// (see tools/solvespace-reference/CMakeLists.txt's own header comment for the
/// two-step recipe) - lets the tests below exercise the actual in-process
/// solve path engaging during a drag, not just its server-round-trip
/// fallback (which every other drag test in this file already covers).
String? _findHostSlvsLibrary() {
  for (final relative in [
    '../tools/solvespace-reference/build-host/libdidsa_slvs_ffi.dll',
    '../tools/solvespace-reference/build-host/libdidsa_slvs_ffi.so',
    '../tools/solvespace-reference/build-host/libdidsa_slvs_ffi.dylib',
  ]) {
    final file = File(relative);
    if (file.existsSync()) return file.absolute.path;
  }
  return null;
}

/// A constraint the local projector has no model for (a spline tangency): any drag whose group touches it is not clamped
/// locally and takes the network fallback - the path a platform without a local clamp used to take for every drag.
void _blockLocalClamp(SketchController controller, String pointId) {
  controller.constraints['block-local-clamp'] = SplineTangentConstraintDto(
    id: 'block-local-clamp',
    splineId: 'none',
    segmentAP0: pointId,
    segmentAP1: pointId,
    segmentAP2: pointId,
    segmentAP3: pointId,
    segmentBP0: pointId,
    segmentBP1: pointId,
    segmentBP2: pointId,
    segmentBP3: pointId,
  );
}

/// A tiny in-memory fake of the backend's `/sketch` API (point/line/circle
/// creation, constraints, get, solve) good enough to exercise the
/// controller's chaining and dimension-ghost-confirmation logic without any
/// real network call.
/// Bug report 2026-11-18 part D: the value field of each new dimension type, for the fake's value PATCH.
const _valueFieldOfType = {
  'arc_length': 'length',
  'horizontal_angle': 'angle_degrees',
  'point_angle': 'angle_degrees',
  'point_circle_distance': 'distance',
  'circle_distance': 'distance',
  'line_circle_distance': 'distance',
};

class _FakeBackend {
  int _nextId = 1;

  /// The label placements PUT so far (id plus the body), and whether that route should refuse (an older server).
  final List<Map<String, dynamic>> labelWrites = [];
  bool labelWritesFail = false;
  final Map<String, Map<String, dynamic>> points = {};
  final Map<String, Map<String, dynamic>> lines = {};
  final Map<String, Map<String, dynamic>> circles = {};
  final Map<String, Map<String, dynamic>> arcs = {};
  final Map<String, Map<String, dynamic>> ellipses = {};
  final Map<String, Map<String, dynamic>> ellipseArcs = {};
  final Map<String, Map<String, dynamic>> polygons = {};
  final Map<String, Map<String, dynamic>> slots = {};
  final Map<String, Map<String, dynamic>> rectangles = {};
  final Map<String, Map<String, dynamic>> splines = {};
  final Map<String, Map<String, dynamic>> texts = {};
  final Map<String, Map<String, dynamic>> sketches = {};
  final Map<String, Map<String, dynamic>> constraints = {};

  /// Part 4a of docs/bug-report-2026-12-03-sketch-dof-plan.md: given a constraint create body, the `kind` ("dimension" / "relation") to refuse it
  /// with as the real backend refuses a redundant one (`422 redundant_constraint`), or null to make it. Null (the default) refuses nothing.
  String? Function(Map<String, dynamic> body)? redundantKind;

  /// Given a constraint create body, true to fail it with a plain 400 (not a redundancy refusal). Null (the default) fails nothing.
  bool Function(Map<String, dynamic> body)? failCreate;
  // Sketcher-roadmap Phase 7 (2D Pattern/Mirror).
  final Map<String, Map<String, dynamic>> patternInstances = {};
  final Map<String, Map<String, dynamic>> mirrorInstances = {};

  /// Every request `handle` has seen so far, as `"METHOD path"` - lets a test
  /// assert a controller call issued *no* HTTP request at all (e.g.
  /// [SketchController.beginPointDrag], which must only record local drag
  /// state - see Stage 16 item 5) without needing a full mock-verify library.
  final List<String> requestLog = [];

  /// Point ids that should be rejected with a 400 if a delete is attempted -
  /// used to simulate a backend-only rejection reason (e.g. a Constraint)
  /// that the client doesn't track/check locally.
  final Set<String> blockedPointIds = {};

  /// The `dof` every solve response reports - new work package item 8's
  /// drag tests flip this to simulate an under-constrained sketch, since
  /// [SketchController.isUnderConstrained] (and so [dragTargetPointIdAt])
  /// gates entirely on the last-seen solve result.
  int dof = 0;

  /// Sketcher-roadmap Phase 4.3 v1: how many times the materialize-a-
  /// Body-vertex endpoint has actually been hit - lets a test assert a
  /// re-pick of the same ghost vertex reused the cached Point rather than
  /// making a second network round trip.
  int externalReferenceRequestCount = 0;

  /// Sketcher-roadmap Phase 4.3 v2: the materialize-a-Body-edge endpoint's
  /// own request counter, mirroring [externalReferenceRequestCount].
  int externalEdgeReferenceRequestCount = 0;

  /// P48 (Sketcher-roadmap Phase 9 v1, Convert Entities): the convert-a-
  /// Body-vertex endpoint's own request counter, mirroring
  /// [externalReferenceRequestCount].
  int convertVertexRequestCount = 0;

  /// P48's edge-shaped sibling to [convertVertexRequestCount].
  int convertEdgeRequestCount = 0;

  /// Bug report 2026-11-18 part C3: the bodies of the `convert-entities/sketch` calls the fake has seen, and the status to answer with instead of
  /// converting (a test sets it to simulate the real route's 422 `source_after_sketch`).
  final List<Map<String, dynamic>> convertSketchRequests = [];
  int? convertSketchFailStatus;

  /// DIDSA-VR plan, phase 2.2: how many `convert-entities/face` calls the fake has seen.
  int convertFaceRequestCount = 0;

  /// DIDSA-VR plan, phase 3: the reference dimensions the fake holds (id -> {id, kind, refs}).
  final Map<String, Map<String, dynamic>> referenceDimensions = {};

  List<Map<String, dynamic>> _referenceDimensionBodies() => [
        for (final d in referenceDimensions.values)
          {
            ...d,
            'value': () {
              final refs = d['refs'] as List<dynamic>;
              if (refs.length == 2 && refs.every((r) => r['type'] == 'point')) {
                final a = points[refs[0]['id']];
                final b = points[refs[1]['id']];
                if (a == null || b == null) return null;
                final dx = (b['x'] as num) - (a['x'] as num);
                final dy = (b['y'] as num) - (a['y'] as num);
                return math.sqrt(dx * dx + dy * dy);
              }
              return 0.0;
            }(),
          },
      ];
  final Map<String, Map<String, dynamic>> _convertedFaces = {};

  /// Reference-identity overhaul: what `GET .../external-references` reports (the unhealthy references of the adopted sketch), the re-attach /
  /// confirm calls the fake has seen as `"<point id>:<body id>:<vertex|edge>:<index>"` / `"<point id>"`, and whether `convert-entities/edge` should behave
  /// like the real backend and reuse its endpoint Points (it always makes a new Line, which is what the client's duplicate check is for).
  List<Map<String, dynamic>> referenceStatuses = [];
  final List<String> reattachRequests = [];
  final List<String> confirmRequests = [];
  bool reuseConvertedEdgeEndpoints = false;
  final Map<String, (String, String)> _convertedEdgeEndpointIds = {};

  /// On-device feedback ("when deleting lines, curves, trimming I end up
  /// with floating, redundant points"): every fake `DELETE .../lines|
  /// circles|arcs|ellipses|polygons|splines|texts/{id}` route reports this
  /// as its own `pruned_point_ids` - empty by default (matching every
  /// existing test's own assumption that nothing gets auto-pruned), set by
  /// a test that specifically wants to exercise the controller's own
  /// pruned-id handling for a single delete call. Shared across every
  /// entity kind (not per-kind) since no existing test deletes more than
  /// one entity kind in the same assertion window.
  List<String> prunedPointIdsOnNextDelete = const [];

  /// Actually removes [prunedPointIdsOnNextDelete] from this fake's own
  /// `points` storage (not just reporting them in a delete response) -
  /// mirrors the real backend's `Sketch._prune_orphaned_points` truly
  /// deleting them, so a later `solveAndRefresh` (which re-fetches every
  /// Point wholesale, see `SketchController._solveAndTrackDof`) doesn't
  /// resurrect one this fake only pretended to prune. Every delete route
  /// below should return this (not read the field directly), so the
  /// side effect and the reported ids can never drift apart.
  List<String> _reportAndApplyPrunedPoints() {
    final pruned = prunedPointIdsOnNextDelete;
    for (final id in pruned) {
      points.remove(id);
    }
    return pruned;
  }

  /// P48: mirrors the real backend's `Sketch.add_or_reuse_point` - keyed by
  /// `'bodyId:vertexIndex'` (this fake's deterministic x/y derivation from
  /// those two values makes that an equivalent key to the real thing's
  /// position-epsilon match), so a test can exercise the client's own
  /// "backend returned an id I already have - don't double it up" handling.
  final Map<String, String> _convertedVertexPointIds = {};

  /// Sketcher-roadmap Phase 11: the coordinate `/lines/{id}/trim` should
  /// report as the chosen intersection - set by the test before calling
  /// [SketchController.handleCanvasTap] in trim mode, mirroring the real
  /// `Sketch.trim_or_extend_line`'s own "nearest intersection" result
  /// without reimplementing its geometry here. Null means "nothing to
  /// trim/extend to" (a 422, same as the real endpoint's
  /// `NoIntersectionFoundError`).
  (double, double)? trimTargetPoint;

  /// On-device feedback follow-up (P37): the two crossing coordinates
  /// `/lines/{id}/split-trim` should report - set by a test that wants to
  /// exercise the split path; null (the default) means "not bracketed by
  /// two interior crossings" (a 422), matching every existing trim test's
  /// own single-endpoint-only setup via [trimTargetPoint] - the client's
  /// own fallback to `/trim` is exercised by every one of those, not just
  /// a dedicated split test.
  ((double, double), (double, double))? splitTrimTargets;

  /// On-device feedback follow-up (P36): the resolved touch point
  /// `/circles/{id}/trim`/`/arcs/{id}/trim` should report - mirrors
  /// [trimTargetPoint]'s own "set by the test, null means 422" contract.
  (double, double)? curveTrimTargetPoint;

  String _newId(String prefix) => '$prefix-${_nextId++}';

  /// Bug report 2026-11-18 part C3: one converted shape as the real routes answer it (`ConvertEdgeResponse`), with its server-side state added to this
  /// fake: [kind] is `line`, `arc`, `circle`, `ellipse`, `ellipse_arc`, `spline` or `point`. Only the start / end / centre Points are in the answer; the
  /// rest (an ellipse's axes, a spline's points, a circle's cardinals) are only in the fake's lists, as on the real server.
  Map<String, dynamic> convertShapeItem(String kind, {bool construction = false, bool reference = false}) {
    final n = _nextId;
    Map<String, dynamic> pointAt(double x, double y) {
      final id = _newId('point');
      final point = {'id': id, 'x': x, 'y': y, 'is_locked': true, if (reference) 'is_reference': true};
      points[id] = point;
      return point;
    }

    Map<String, dynamic> lineBetween(Map<String, dynamic> a, Map<String, dynamic> b) {
      final id = _newId('line');
      final line = {
        'id': id,
        'start_point_id': a['id'],
        'end_point_id': b['id'],
        'length': 1.0,
        'construction': true,
        if (reference) 'is_reference': true,
      };
      lines[id] = line;
      return line;
    }

    Map<String, dynamic> flags(Map<String, dynamic> shape) => {...shape, 'construction': construction, if (reference) 'is_reference': true};
    final x = n.toDouble();
    switch (kind) {
      case 'point':
        final p = pointAt(x, 0);
        return {'point': p, 'start_point': p, 'end_point': p};
      case 'line':
        final a = pointAt(x, 0);
        final b = pointAt(x + 10, 0);
        final id = _newId('line');
        final line = flags({'id': id, 'start_point_id': a['id'], 'end_point_id': b['id'], 'length': 10.0});
        lines[id] = line;
        return {'line': line, 'start_point': a, 'end_point': b};
      case 'arc':
        final c = pointAt(x, 0);
        final a = pointAt(x + 5, 0);
        final b = pointAt(x, 5);
        final id = _newId('arc');
        final arc = flags({'id': id, 'center_point_id': c['id'], 'start_point_id': a['id'], 'end_point_id': b['id'], 'radius': 5.0});
        arcs[id] = arc;
        return {'arc': arc, 'start_point': a, 'end_point': b, 'center_point': c};
      case 'circle':
        final c = pointAt(x, 0);
        final cardinals = [pointAt(x, 5), pointAt(x + 5, 0), pointAt(x, -5), pointAt(x - 5, 0)];
        final id = _newId('circle');
        final circle = flags({
          'id': id,
          'center_point_id': c['id'],
          'radius_point_id': cardinals.first['id'],
          'radius': 5.0,
          'cardinal_point_ids': [for (final p in cardinals) p['id']],
        });
        circles[id] = circle;
        return {'circle': circle, 'start_point': c, 'end_point': c, 'center_point': c};
      case 'ellipse':
        final c = pointAt(x, 0);
        final major = pointAt(x + 6, 0);
        final majorNeg = pointAt(x - 6, 0);
        final minor = pointAt(x, 3);
        final minorNeg = pointAt(x, -3);
        final majorLine = lineBetween(majorNeg, major);
        final minorLine = lineBetween(minorNeg, minor);
        final id = _newId('ellipse');
        final ellipse = flags({
          'id': id,
          'center_point_id': c['id'],
          'major_point_id': major['id'],
          'major_point_neg_id': majorNeg['id'],
          'minor_point_id': minor['id'],
          'minor_point_neg_id': minorNeg['id'],
          'major_axis_line_id': majorLine['id'],
          'minor_axis_line_id': minorLine['id'],
          'major_radius': 6.0,
          'minor_radius': 3.0,
          'rotation': 0.0,
        });
        ellipses[id] = ellipse;
        return {'ellipse': ellipse, 'start_point': c, 'end_point': c, 'center_point': c};
      case 'ellipse_arc':
        final c = pointAt(x, 0);
        final major = pointAt(x + 6, 0);
        final minor = pointAt(x, 3);
        final start = pointAt(x + 6, 0.5);
        final end = pointAt(x, 3.5);
        final majorLine = lineBetween(c, major);
        final minorLine = lineBetween(c, minor);
        final id = _newId('ellipse-arc');
        final ellipseArc = flags({
          'id': id,
          'center_point_id': c['id'],
          'major_point_id': major['id'],
          'minor_point_id': minor['id'],
          'start_point_id': start['id'],
          'end_point_id': end['id'],
          'major_axis_line_id': majorLine['id'],
          'minor_axis_line_id': minorLine['id'],
          'major_radius': 6.0,
          'minor_radius': 3.0,
          'rotation': 0.0,
        });
        ellipseArcs[id] = ellipseArc;
        return {'ellipse_arc': ellipseArc, 'start_point': start, 'end_point': end, 'center_point': c};
      case 'spline':
        final through = [pointAt(x, 0), pointAt(x + 5, 2), pointAt(x + 10, 0)];
        final controls = [pointAt(x + 2, 1), pointAt(x + 3, 2), pointAt(x + 7, 2), pointAt(x + 8, 1)];
        final id = _newId('spline');
        final spline = flags({
          'id': id,
          'through_point_ids': [for (final p in through) p['id']],
          'control_point_ids': [for (final p in controls) p['id']],
        });
        splines[id] = spline;
        return {'spline': spline, 'start_point': through.first, 'end_point': through.last};
    }
    throw ArgumentError('unknown shape $kind');
  }

  /// How many times `PUT .../state` was hit, and the last merge refusal to answer with (a test sets it to simulate a server-side refusal).
  int restoreCount = 0;
  Map<String, dynamic>? mergeRefusal;

  /// Every map that makes up the sketch, by its key in a snapshot.
  Map<String, Map<String, Map<String, dynamic>>> get _model => {
        'points': points,
        'lines': lines,
        'circles': circles,
        'arcs': arcs,
        'ellipses': ellipses,
        'ellipseArcs': ellipseArcs,
        'polygons': polygons,
        'slots': slots,
        'rectangles': rectangles,
        'splines': splines,
        'texts': texts,
        'constraints': constraints,
      };

  /// The whole model as the JSON *text* a real `before` is - so the test also proves the client sends it back untouched.
  String _snapshot() => jsonEncode(_model);

  void _restoreSnapshot(Map<String, dynamic> snapshot) {
    restoreCount++;
    for (final entry in _model.entries) {
      entry.value
        ..clear()
        ..addAll({
          for (final item in (snapshot[entry.key] as Map<String, dynamic>? ?? const {}).entries)
            item.key: Map<String, dynamic>.from(item.value as Map),
        });
    }
  }

  Iterable<String> _idsIn(Map<String, dynamic> map) sync* {
    for (final entry in map.entries) {
      if (entry.key == 'id') continue;
      final value = entry.value;
      if (value is String) yield value;
      if (value is List) {
        for (final item in value) {
          if (item is String) yield item;
        }
      }
    }
  }

  http.Response _mergePoints(List<String> ids) {
    if (mergeRefusal != null) return _json({'detail': mergeRefusal}, 400);
    final wanted = ids.toSet();
    for (final entry in _model.entries) {
      if (entry.key == 'points' || entry.key == 'constraints') continue;
      for (final entity in entry.value.values) {
        if (_idsIn(entity).toSet().intersection(wanted).length >= 2) {
          return _json({
            'detail': {'type': 'merge_refused', 'reason': 'same_entity', 'message': 'These points both belong to the same entity.', 'ids': [entity['id']]},
          }, 400);
        }
      }
    }
    int constraintCount(String id) =>
        constraints.values.where((c) => c['provisional'] != true && _idsIn(c).contains(id)).length;
    final ordered = [...ids]..sort((a, b) {
        final lockedA = points[a]?['is_locked'] == true ? 0 : 1;
        final lockedB = points[b]?['is_locked'] == true ? 0 : 1;
        if (lockedA != lockedB) return lockedA - lockedB;
        final byCount = constraintCount(b) - constraintCount(a);
        return byCount != 0 ? byCount : ids.indexOf(a) - ids.indexOf(b);
      });
    final keep = ordered.first;
    final absorbed = ordered.skip(1).toSet();
    final before = _snapshot();
    final dropped = <String>[];
    String swap(String value) => absorbed.contains(value) ? keep : value;
    for (final entry in _model.entries) {
      if (entry.key == 'points') continue;
      for (final item in entry.value.values) {
        for (final key in item.keys.toList()) {
          final value = item[key];
          if (key == 'id') continue;
          if (value is String) item[key] = swap(value);
          if (value is List) item[key] = [for (final v in value) v is String ? swap(v) : v];
        }
      }
    }
    for (final constraint in constraints.values.toList()) {
      if (constraint['type'] == 'coincident' && constraint['point_a_id'] == constraint['point_b_id']) {
        constraints.remove(constraint['id']);
        dropped.add(constraint['id'] as String);
      }
    }
    for (final id in absorbed) {
      points.remove(id);
    }
    return _json({
      'kept_id': keep,
      'absorbed_ids': ordered.skip(1).toList(),
      'dropped_constraint_ids': dropped,
      'dropped_reference_dimension_ids': <String>[],
      'converged': true,
      'before': before,
    }, 200);
  }


  /// A deterministic fake answer for [text]'s preview endpoints - its box, one rectangle sized from its content length/size and
  /// placed relative to its anchor Point by its alignment and rotation, as the real backend does, also given as the one outline.
  ///
  /// On a curve: a square of its size at the place on it nearest to the anchor. Straight if the curve is gone.
  Map<String, dynamic> textPreview(Map<String, dynamic> text) {
    final anchor = points[text['anchor_point_id'] as String]!;
    final ax = (anchor['x'] as num).toDouble();
    final ay = (anchor['y'] as num).toDouble();
    final size = (text['size'] as num).toDouble();
    if (_placeOnPath((text['path_entity_ids'] as List?)?.cast<String>() ?? const [], ax, ay) case (final id, final x, final y)?) {
      return {
        'contours': [
          {
            'outer': [
              [x, y],
              [x + size, y],
              [x + size, y + size],
              [x, y + size],
            ],
            'holes': <List<List<double>>>[],
          },
        ],
        'box': null,
        'path_place': {'entity_id': id, 'x': x, 'y': y},
      };
    }
    final width = (text['content'] as String).length * size * 0.6;
    final rotation = (text['rotation_degrees'] as num).toDouble() * math.pi / 180;
    final cosR = math.cos(rotation);
    final sinR = math.sin(rotation);
    final x0 = text['align'] == 'right' ? -width : 0.0;
    final y0 = text['vertical_align'] == 'top' ? -size : 0.0;
    final placed = [
      for (final (x, y) in [(x0, y0), (x0 + width, y0), (x0 + width, y0 + size), (x0, y0 + size)])
        [ax + x * cosR - y * sinR, ay + x * sinR + y * cosR],
    ];
    return {
      'contours': [
        {'outer': placed, 'holes': <List<List<double>>>[]},
      ],
      'box': placed,
    };
  }

  (String, double, double)? _placeOnPath(List<String> path, double x, double y) {
    if (path.isEmpty || !path.every((id) => circles.containsKey(id) || arcs.containsKey(id) || lines.containsKey(id))) return null;
    Offset at(Object? pointId) => Offset((points[pointId]!['x'] as num).toDouble(), (points[pointId]!['y'] as num).toDouble());
    final from = Offset(x, y);
    Offset nearest(String id) {
      if (circles[id] case final circle?) {
        final center = at(circle['center_point_id']);
        return center + (from - center) / (from - center).distance * (at(circle['radius_point_id']) - center).distance;
      }
      if (arcs[id] case final arc?) return at(arc['start_point_id']);
      final (start, end) = (at(lines[id]!['start_point_id']), at(lines[id]!['end_point_id']));
      final along = end - start;
      final t = ((from - start).dx * along.dx + (from - start).dy * along.dy) / along.distanceSquared;
      return start + along * t.clamp(0.0, 1.0);
    }

    final id = path.reduce((a, b) => (nearest(b) - from).distance < (nearest(a) - from).distance ? b : a);
    return (id, nearest(id).dx, nearest(id).dy);
  }

  /// A Text's fields with the server's defaults, over which a create body is laid.
  static const Map<String, dynamic> textDefaults = {
    'font': 'Open Sans',
    'bold': false,
    'italic': false,
    'size': 10.0,
    'align': 'left',
    'vertical_align': 'baseline',
    'letter_spacing': 0.0,
    'line_spacing': 1.0,
    'mirrored': false,
    'rotation_degrees': 0.0,
    'path_entity_ids': <String>[],
    'path_reversed': false,
    'path_spread': false,
    'construction': false,
  };

  /// Seeds a Sketch (and its origin Point) as if it had already been
  /// created server-side - e.g. via a SketchFeature - so [adoptSketch] has
  /// something to GET without this fake backend having handled a prior
  /// `POST /sketch/sketches` itself.
  void seedSketch(String sketchId, String originPointId) {
    sketches[sketchId] = {'id': sketchId, 'plane': 'XY', 'origin_point_id': originPointId};
    points[originPointId] = {'id': originPointId, 'x': 0.0, 'y': 0.0};
  }

  /// O2 (docs/origin-scope.md section 5): gives a seeded Sketch the X and Y world axis lines the real backend
  /// makes on an XY sketch - a locked construction Line from the origin Point to a pinned tip 10 mm along the
  /// axis - and lists them under `world_axis_lines`, as `GET /sketch/sketches/{id}` does.
  void seedWorldAxes(String sketchId, String originPointId) {
    final axes = <String, String>{};
    for (final (axis, tx, ty) in [('x', 10.0, 0.0), ('y', 0.0, 10.0)]) {
      final tipId = '$axis-axis-tip';
      final lineId = '$axis-axis-line';
      points[tipId] = {'id': tipId, 'x': tx, 'y': ty};
      lines[lineId] = {
        'id': lineId,
        'start_point_id': originPointId,
        'end_point_id': tipId,
        'length': 10.0,
        'construction': true,
      };
      axes[axis] = lineId;
    }
    sketches[sketchId]!['world_axis_lines'] = axes;
  }

  /// Resolves a Circle or Arc id to its (centre, radius-defining rim) Point
  /// id pair - mirrors the real backend's Sketch._center_radius_point_ids
  /// (an Arc's own start Point, a Circle's own radius Point), just enough
  /// for this fake's 'tangent'/'equal_radius' constraint cases below.
  (String, String) _centerRadiusPointIds(String entityId) {
    final circle = circles[entityId];
    if (circle != null) {
      return (circle['center_point_id'] as String, circle['radius_point_id'] as String);
    }
    final arc = arcs[entityId]!;
    return (arc['center_point_id'] as String, arc['start_point_id'] as String);
  }

  /// The real backend's `SolveRequest.point_updates`: the drop's wish, written before the solve.
  void _applyPointUpdates(Map<String, dynamic> body) {
    for (final update in (body['point_updates'] as List<dynamic>? ?? const [])) {
      final u = update as Map<String, dynamic>;
      final point = points[u['id']];
      if (point != null) {
        point['x'] = (u['x'] as num).toDouble();
        point['y'] = (u['y'] as num).toDouble();
      }
    }
  }

  /// F4 / A1: when true, every response carries the `number` the real backend gives (`app/sketch/numbering.py`): per kind, in creation order, never
  /// reused after a delete; dimensions share one counter; shape glue and a shape tool's provisional sizes take none; a create body's `number` is
  /// honoured unless another thing of the kind has it (an undo that re-creates).
  bool numbering = false;
  final Map<String, int> _numbers = {};
  final Map<String, int> _numberCounters = {};

  String? _numberKindOf(String id) {
    if (sketches.values.any((s) => s['origin_point_id'] == id)) return null;
    if (points.containsKey(id)) return 'point';
    for (final (map, kind) in [
      (lines, 'line'),
      (circles, 'circle'),
      (arcs, 'arc'),
      (ellipses, 'ellipse'),
      (ellipseArcs, 'ellipse_arc'),
      (polygons, 'polygon'),
      (slots, 'slot'),
      (rectangles, 'rectangle'),
      (splines, 'spline'),
      (texts, 'text'),
    ]) {
      if (map.containsKey(id)) return kind;
    }
    final constraint = constraints[id];
    if (constraint != null) {
      if (constraint['provisional'] == true) return null;
      for (final map in [circles, arcs, ellipses, ellipseArcs, polygons, slots, rectangles]) {
        for (final shape in map.values) {
          final glue = (shape['structural_constraint_ids'] as List?) ?? const [];
          if (glue.contains(id) && constraint['provisional'] != false) return null;
        }
      }
      final type = constraint['type'] as String? ?? 'distance';
      const dimensions = {'distance', 'angle', 'line_distance', 'point_line_distance', 'arc_length', 'horizontal_angle', 'point_angle'};
      return dimensions.contains(type) ? 'dimension' : type;
    }
    if (referenceDimensions.containsKey(id)) return 'dimension';
    return null;
  }

  Object? _numbered(Object? node, int? requested) {
    if (node is List) return [for (final item in node) _numbered(item, requested)];
    if (node is! Map) return node;
    final out = <String, dynamic>{for (final e in node.entries) e.key as String: _numbered(e.value, null)};
    final id = out['id'];
    if (id is String) {
      final kind = _numberKindOf(id);
      if (kind != null) {
        if (!_numbers.containsKey(id)) {
          final taken = requested != null && _numbers.entries.any((e) => e.value == requested && _numberKindOf(e.key) == kind && e.key != id);
          if (taken || requested == null || requested < 1) {
            _numberCounters[kind] = (_numberCounters[kind] ?? 0) + 1;
            _numbers[id] = _numberCounters[kind]!;
          } else {
            _numbers[id] = requested;
            if (requested > (_numberCounters[kind] ?? 0)) _numberCounters[kind] = requested;
          }
        }
        out['number'] = _numbers[id];
      }
    }
    return out;
  }

  http.Response handle(http.Request request) {
    final response = _handle(request);
    if (!numbering || response.statusCode >= 300 || response.body.isEmpty) return response;
    Object? requested;
    if (request.method == 'POST' && request.body.isNotEmpty) {
      try {
        requested = (jsonDecode(request.body) as Map)['number'];
      } catch (_) {}
    }
    final decoded = jsonDecode(response.body);
    return http.Response(jsonEncode(_numbered(decoded, requested is int ? requested : null)), response.statusCode, headers: response.headers);
  }

  http.Response _handle(http.Request request) {
    final path = request.url.path;
    requestLog.add('${request.method} $path');
    final body = request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;

    // Point Merge (docs/point-merge-and-vr-sketcher-plan.md): the real routes, on this fake's own in-memory model.
    if (RegExp(r'^/sketch/sketches/[^/]+/points/merge$').hasMatch(path) && request.method == 'POST') {
      return _mergePoints((body['point_ids'] as List<dynamic>).cast<String>());
    }
    if (RegExp(r'^/sketch/sketches/[^/]+/state$').hasMatch(path) && request.method == 'PUT') {
      _restoreSnapshot(body);
      return _json(sketches.values.isEmpty ? {'id': 'sketch-1', 'plane': 'XY', 'origin_point_id': 'origin-1'} : sketches.values.first, 200);
    }

    final lineDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/lines/(.+)$').firstMatch(path);
    if (lineDeleteMatch != null && request.method == 'DELETE') {
      lines.remove(lineDeleteMatch.group(1));
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final linePatchMatch = RegExp(r'^/sketch/sketches/[^/]+/lines/(.+)$').firstMatch(path);
    if (linePatchMatch != null && request.method == 'PATCH') {
      final line = lines[linePatchMatch.group(1)];
      if (line == null) return http.Response('not found', 404);
      if (body.containsKey('construction')) {
        line['construction'] = body['construction'] as bool;
      }
      if (body.containsKey('length')) {
        line['length'] = (body['length'] as num).toDouble();
      }
      return _json(line, 200);
    }

    final circleDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/circles/(.+)$').firstMatch(path);
    if (circleDeleteMatch != null && request.method == 'DELETE') {
      // Mirrors the real router's `_get_circle_or_404`: a circle that is already gone is a 404.
      if (circles.remove(circleDeleteMatch.group(1)) == null) {
        return _json({'detail': 'Circle not found'}, 404);
      }
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final arcDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/arcs/(.+)$').firstMatch(path);
    if (arcDeleteMatch != null && request.method == 'DELETE') {
      arcs.remove(arcDeleteMatch.group(1));
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final ellipseDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/ellipses/(.+)$').firstMatch(path);
    if (ellipseDeleteMatch != null && request.method == 'DELETE') {
      final ellipse = ellipses.remove(ellipseDeleteMatch.group(1));
      if (ellipse != null) {
        // Mirrors the real backend's Sketch.delete_ellipse, which also removes the two axis Lines.
        lines.remove(ellipse['major_axis_line_id']);
        lines.remove(ellipse['minor_axis_line_id']);
      }
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final ellipsePatchMatch = RegExp(r'^/sketch/sketches/[^/]+/ellipses/(.+)$').firstMatch(path);
    if (ellipsePatchMatch != null && request.method == 'PATCH') {
      final ellipse = ellipses[ellipsePatchMatch.group(1)];
      if (ellipse == null) return http.Response('not found', 404);
      if (body.containsKey('construction')) {
        ellipse['construction'] = body['construction'] as bool;
      }
      return _json(ellipse, 200);
    }

    final ellipseArcDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/ellipse-arcs/(.+)$').firstMatch(path);
    if (ellipseArcDeleteMatch != null && request.method == 'DELETE') {
      final ellipseArc = ellipseArcs.remove(ellipseArcDeleteMatch.group(1));
      if (ellipseArc != null) {
        // Mirrors the real backend's Sketch.delete_ellipse_arc, which also
        // deletes both axis Lines as part of deleting the EllipseArc itself.
        lines.remove(ellipseArc['major_axis_line_id']);
        lines.remove(ellipseArc['minor_axis_line_id']);
      }
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final ellipseArcPatchMatch = RegExp(r'^/sketch/sketches/[^/]+/ellipse-arcs/(.+)$').firstMatch(path);
    if (ellipseArcPatchMatch != null && request.method == 'PATCH') {
      final ellipseArc = ellipseArcs[ellipseArcPatchMatch.group(1)];
      if (ellipseArc == null) return http.Response('not found', 404);
      if (body.containsKey('construction')) {
        ellipseArc['construction'] = body['construction'] as bool;
      }
      return _json(ellipseArc, 200);
    }

    final polygonDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/polygons/(.+)$').firstMatch(path);
    if (polygonDeleteMatch != null && request.method == 'DELETE') {
      final polygon = polygons.remove(polygonDeleteMatch.group(1));
      if (polygon != null) {
        for (final lineId in (polygon['line_ids'] as List).cast<String>()) {
          lines.remove(lineId);
        }
        for (final lineId in (polygon['radial_line_ids'] as List).cast<String>()) {
          lines.remove(lineId);
        }
        for (final constraintId in (polygon['_constraint_ids'] as List).cast<String>()) {
          constraints.remove(constraintId);
        }
        // Mirrors Sketch.delete_polygon, which also removes its reference circles.
        circles.remove(polygon['circumscribed_circle_id']);
        circles.remove(polygon['inscribed_circle_id']);
      }
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    // On-device feedback ("cascadeing deletion needs more finesse..."):
    // discards only the wrapper bookkeeping record - its own Lines/Arcs/
    // Points/Constraints are left untouched, mirroring the real backend's
    // `Sketch.collapse_polygon`/`collapse_slot`/`collapse_rectangle`.
    final polygonCollapseMatch = RegExp(r'^/sketch/sketches/[^/]+/polygons/([^/]+)/collapse$').firstMatch(path);
    if (polygonCollapseMatch != null && request.method == 'POST') {
      polygons.remove(polygonCollapseMatch.group(1));
      return http.Response('', 204);
    }

    final polygonPatchMatch = RegExp(r'^/sketch/sketches/[^/]+/polygons/(.+)$').firstMatch(path);
    if (polygonPatchMatch != null && request.method == 'PATCH') {
      final polygon = polygons[polygonPatchMatch.group(1)];
      if (polygon == null) return http.Response('not found', 404);
      if (body.containsKey('construction')) {
        polygon['construction'] = body['construction'] as bool;
      }
      return _json(polygon, 200);
    }

    final slotDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/slots/(.+)$').firstMatch(path);
    if (slotDeleteMatch != null && request.method == 'DELETE') {
      final slot = slots.remove(slotDeleteMatch.group(1));
      if (slot != null) {
        for (final entityId in [
          slot['centerline_id'],
          slot['arc1_id'],
          slot['arc2_id'],
          slot['line1_id'],
          slot['line2_id'],
          slot['chord1_id'],
          slot['chord2_id'],
        ]) {
          lines.remove(entityId);
          arcs.remove(entityId);
        }
        for (final constraintId in (slot['_constraint_ids'] as List).cast<String>()) {
          constraints.remove(constraintId);
        }
      }
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final slotCollapseMatch = RegExp(r'^/sketch/sketches/[^/]+/slots/([^/]+)/collapse$').firstMatch(path);
    if (slotCollapseMatch != null && request.method == 'POST') {
      slots.remove(slotCollapseMatch.group(1));
      return http.Response('', 204);
    }

    final slotPatchMatch = RegExp(r'^/sketch/sketches/[^/]+/slots/(.+)$').firstMatch(path);
    if (slotPatchMatch != null && request.method == 'PATCH') {
      final slot = slots[slotPatchMatch.group(1)];
      if (slot == null) return http.Response('not found', 404);
      if (body.containsKey('construction')) {
        slot['construction'] = body['construction'] as bool;
      }
      return _json(slot, 200);
    }

    final rectangleDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/rectangles/(.+)$').firstMatch(path);
    if (rectangleDeleteMatch != null && request.method == 'DELETE') {
      final rectangle = rectangles.remove(rectangleDeleteMatch.group(1));
      if (rectangle != null) {
        for (final lineId in (rectangle['line_ids'] as List).cast<String>()) {
          lines.remove(lineId);
        }
        final diagonalLineId = rectangle['diagonal_line_id'] as String?;
        if (diagonalLineId != null) lines.remove(diagonalLineId);
        final diagonal2LineId = rectangle['diagonal2_line_id'] as String?;
        if (diagonal2LineId != null) lines.remove(diagonal2LineId);
        for (final constraintId in (rectangle['_constraint_ids'] as List).cast<String>()) {
          constraints.remove(constraintId);
        }
      }
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final rectangleCollapseMatch =
        RegExp(r'^/sketch/sketches/[^/]+/rectangles/([^/]+)/collapse$').firstMatch(path);
    if (rectangleCollapseMatch != null && request.method == 'POST') {
      rectangles.remove(rectangleCollapseMatch.group(1));
      return http.Response('', 204);
    }

    final rectanglePatchMatch = RegExp(r'^/sketch/sketches/[^/]+/rectangles/(.+)$').firstMatch(path);
    if (rectanglePatchMatch != null && request.method == 'PATCH') {
      final rectangle = rectangles[rectanglePatchMatch.group(1)];
      if (rectangle == null) return http.Response('not found', 404);
      if (body.containsKey('construction')) {
        rectangle['construction'] = body['construction'] as bool;
      }
      return _json(rectangle, 200);
    }

    final splineDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/splines/(.+)$').firstMatch(path);
    if (splineDeleteMatch != null && request.method == 'DELETE') {
      splines.remove(splineDeleteMatch.group(1));
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final splinePatchMatch = RegExp(r'^/sketch/sketches/[^/]+/splines/(.+)$').firstMatch(path);
    if (splinePatchMatch != null && request.method == 'PATCH') {
      final spline = splines[splinePatchMatch.group(1)];
      if (spline == null) return http.Response('not found', 404);
      if (body.containsKey('construction')) {
        spline['construction'] = body['construction'] as bool;
      }
      return _json(spline, 200);
    }

    final textPreviewMatch =
        RegExp(r'^/sketch/sketches/[^/]+/texts/([^/]+)/preview$').firstMatch(path);
    if (textPreviewMatch != null && request.method == 'GET') {
      final text = texts[textPreviewMatch.group(1)];
      if (text == null) return http.Response('not found', 404);
      return _json(textPreview(text), 200);
    }
    if (RegExp(r'^/sketch/sketches/[^/]+/texts/preview$').hasMatch(path) && request.method == 'POST') {
      return _json(textPreview({...textDefaults, ...body}), 200);
    }
    if (path == '/sketch/text-fonts') {
      return _jsonList([
        {'name': 'Open Sans', 'group': 'simple', 'bold': true, 'italic': true},
        {'name': 'Aldrich', 'group': 'technical', 'bold': false, 'italic': false},
      ], 200);
    }

    final textDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/texts/(.+)$').firstMatch(path);
    if (textDeleteMatch != null && request.method == 'DELETE') {
      texts.remove(textDeleteMatch.group(1));
      return _json({'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final textPatchMatch = RegExp(r'^/sketch/sketches/[^/]+/texts/(.+)$').firstMatch(path);
    if (textPatchMatch != null && request.method == 'PATCH') {
      final text = texts[textPatchMatch.group(1)];
      if (text == null) return http.Response('not found', 404);
      text.addAll(body);
      return _json(text, 200);
    }

    final pointDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/points/(.+)$').firstMatch(path);
    if (pointDeleteMatch != null && request.method == 'DELETE') {
      final id = pointDeleteMatch.group(1)!;
      if (blockedPointIds.contains(id)) {
        return _json({'detail': 'Point is still referenced by constraint constraint-1'}, 400);
      }
      points.remove(id);
      return http.Response('', 204);
    }

    // Dimension-label placements (docs/dimension-labels-scope.md): PUT saves one, DELETE clears it, a constraint list carries it as `label`.
    final constraintLabelMatch = RegExp(r'^/sketch/sketches/[^/]+/constraints/([^/]+)/label$').firstMatch(path);
    if (constraintLabelMatch != null) {
      final constraint = constraints[constraintLabelMatch.group(1)!];
      if (constraint == null) return http.Response('not found', 404);
      if (labelWritesFail) return _json({'detail': 'no such route'}, 404);
      if (request.method == 'PUT') {
        labelWrites.add({'id': constraintLabelMatch.group(1)!, ...body});
        // Like the backend (F4, decision 10): placement numbers replace the placement, `show` is kept apart, and a PUT with only one of them leaves the other.
        final before = (constraint['label'] as Map<String, dynamic>?) ?? const {};
        final placement = {for (final e in body.entries) if (e.key != 'show') e.key: e.value};
        final show = body['show'] ?? before['show'];
        constraint['label'] = {
          ...(placement.isNotEmpty ? placement : {for (final e in before.entries) if (e.key != 'show') e.key: e.value}),
          if (show != null) 'show': show,
        };
        return http.Response('', 204);
      }
      if (request.method == 'DELETE') {
        final show = (constraint['label'] as Map<String, dynamic>?)?['show'];
        if (show != null) {
          constraint['label'] = {'show': show};
        } else {
          constraint.remove('label');
        }
        return http.Response('', 204);
      }
    }

    final constraintPatchMatch = RegExp(r'^/sketch/sketches/[^/]+/constraints/(.+)$').firstMatch(path);
    if (constraintPatchMatch != null && request.method == 'PATCH') {
      final id = constraintPatchMatch.group(1)!;
      final constraint = constraints[id];
      if (constraint == null) return http.Response('not found', 404);
      final value = (body['value'] as num).toDouble();
      if (constraint['type'] == 'angle') {
        constraint['angle_degrees'] = value;
        if (body['quadrant'] != null) constraint['quadrant'] = body['quadrant'];
      } else if (_valueFieldOfType.containsKey(constraint['type'])) {
        constraint[_valueFieldOfType[constraint['type']]!] = value;
        if (body['quadrant'] != null) constraint['quadrant'] = body['quadrant'];
      } else {
        constraint['distance'] = value;
        // Mirrors the real backend: any explicit value PATCH confirms the
        // constraint, clearing `provisional` (see update_constraint_value).
        constraint['provisional'] = false;
        // Task #94: a Polygon/Slot's own circumradius DistanceConstraint
        // (centre to vertex 0 / centre1 to corner a) is the *only* thing
        // pinning the shape's absolute size - equal-length/equal-radius/
        // angle/tangent alone only fix its shape, not its scale - so
        // resizing it uniformly scales every vertex/corner about the
        // centre, same as a real solve would settle to. Good enough to
        // exercise the client's own vertex-drag-as-dimension-edit logic
        // against real, moved geometry rather than just a stored
        // constraint value. Scaled from each vertex's own *current* actual
        // distance from centre, not the constraint's old stored value -
        // the sketcher rebuild's closed-form drag path already PATCHes
        // every point to its correct final position directly, *before*
        // this PATCH fires (see SketchController._settleClosedFormShapeDrag),
        // so scaling from the old stored value here would double-apply the
        // resize on top of already-correct geometry.
        double distance(Map<String, dynamic> a, Map<String, dynamic> b) => math.sqrt(
              math.pow((b['x'] as num).toDouble() - (a['x'] as num).toDouble(), 2) +
                  math.pow((b['y'] as num).toDouble() - (a['y'] as num).toDouble(), 2),
            );
        void scaleAbout(Map<String, dynamic> center, Iterable<String> vertexIds, double currentRadius) {
          if (currentRadius <= 1e-9) return;
          final cx = (center['x'] as num).toDouble();
          final cy = (center['y'] as num).toDouble();
          final scale = value / currentRadius;
          for (final vertexId in vertexIds) {
            final vertex = points[vertexId]!;
            vertex['x'] = cx + ((vertex['x'] as num).toDouble() - cx) * scale;
            vertex['y'] = cy + ((vertex['y'] as num).toDouble() - cy) * scale;
          }
        }

        for (final polygon in polygons.values) {
          final vertexPointIds = (polygon['vertex_point_ids'] as List).cast<String>();
          if (polygon['center_point_id'] == constraint['point_a_id'] &&
              vertexPointIds.first == constraint['point_b_id']) {
            final center = points[polygon['center_point_id']]!;
            scaleAbout(center, vertexPointIds, distance(center, points[vertexPointIds.first]!));
            break;
          }
        }
        for (final slot in slots.values) {
          if (slot['center1_point_id'] == constraint['point_a_id'] && slot['a_point_id'] == constraint['point_b_id']) {
            final center1 = points[slot['center1_point_id'] as String]!;
            final center2 = points[slot['center2_point_id'] as String]!;
            final aId = slot['a_point_id'] as String;
            final currentRadius = distance(center1, points[aId]!);
            scaleAbout(center1, [slot['a_point_id'], slot['b_point_id']].cast<String>(), currentRadius);
            scaleAbout(center2, [slot['c_point_id'], slot['d_point_id']].cast<String>(), currentRadius);
            break;
          }
        }
      }
      return _json(_solveResultBody(), 200);
    }

    final constraintDeleteMatch = RegExp(r'^/sketch/sketches/[^/]+/constraints/(.+)$').firstMatch(path);
    if (constraintDeleteMatch != null && request.method == 'DELETE') {
      final removed = constraints.remove(constraintDeleteMatch.group(1));
      // Mirrors the real backend: deleting a FixedConstraint (Unfix) frees
      // every Point it covered, unless something else (e.g. an external
      // reference) also locks it - this fake has no such overlap in any
      // test using 'fixed', so unconditional unlock is a faithful enough
      // model here.
      if (removed != null && removed['type'] == 'fixed') {
        for (final pointId in (removed['point_ids'] as List).cast<String>()) {
          points[pointId]?['is_locked'] = false;
        }
      }
      return http.Response('', 204);
    }

    if (path == '/sketch/sketches' && request.method == 'POST') {
      // Mirror the real backend: the origin Point is a genuine Point the
      // server already knows about, so it must be GET-able too (e.g. via
      // the refresh-after-solve path), not just locally cached by the
      // client.
      points['origin-1'] = {'id': 'origin-1', 'x': 0.0, 'y': 0.0};
      return _json({'id': 'sketch-1', 'plane': body['plane'], 'origin_point_id': 'origin-1'}, 201);
    }

    final pointsCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/points$').hasMatch(path);
    if (pointsCollectionMatch && request.method == 'POST') {
      final id = _newId('point');
      final point = {'id': id, 'x': body['x'], 'y': body['y']};
      points[id] = point;
      return _json(point, 201);
    }

    // Sketcher-roadmap Phase 4.3 v1: materializes a Body vertex as a real
    // Point - the fake backend doesn't have real Bodies to resolve
    // against, so it just deterministically derives an (x, y) from
    // body_id/vertex_index, good enough to exercise the client's own
    // materialize-once/reuse-on-repick logic.
    final externalReferenceMatch =
        RegExp(r'^/document/parts/[^/]+/features/sketch/[^/]+/external-references$').hasMatch(path);
    if (externalReferenceMatch && request.method == 'POST') {
      externalReferenceRequestCount++;
      final id = _newId('point');
      final point = {
        'id': id,
        'x': (body['body_id'] as String).length.toDouble(),
        'y': (body['vertex_index'] as num).toDouble(),
        'is_locked': true,
      };
      points[id] = point;
      return _json(point, 201);
    }

    // Reference-identity overhaul: the health of every external reference, and the re-attach / confirm actions.
    if (externalReferenceMatch && request.method == 'GET') {
      return _jsonList(referenceStatuses, 200);
    }
    final reattachMatch = RegExp(
      r'^/document/parts/[^/]+/features/sketch/[^/]+/external-references/([^/]+)/(reattach|confirm)$',
    ).firstMatch(path);
    if (reattachMatch != null && request.method == 'POST') {
      final pointId = reattachMatch.group(1)!;
      final point = points[pointId];
      if (point == null) return _json({'detail': 'point_id is not an external reference of this Sketch'}, 404);
      if (reattachMatch.group(2) == 'reattach') {
        final index = (body['vertex_index'] ?? body['edge_index']) as num;
        reattachRequests.add('$pointId:${body['body_id']}:${body.containsKey('edge_index') ? 'edge' : 'vertex'}:$index');
        point['x'] = (body['body_id'] as String).length.toDouble();
        point['y'] = index.toDouble();
      } else {
        confirmRequests.add(pointId);
      }
      referenceStatuses.removeWhere((status) => status['point_id'] == pointId);
      return _json({...point, 'is_locked': true}, 200);
    }

    // Sketcher-roadmap Phase 4.3 v2: materializes a Body edge as a real,
    // pinned Line (two fresh Points plus a Line between them) - same
    // "fake backend has no real Bodies, just deterministically derive
    // something from body_id/edge_index" reasoning as the vertex route
    // above.
    final externalEdgeReferenceMatch = RegExp(
      r'^/document/parts/[^/]+/features/sketch/[^/]+/external-references/edge$',
    ).hasMatch(path);
    if (externalEdgeReferenceMatch && request.method == 'POST') {
      externalEdgeReferenceRequestCount++;
      final bodyId = body['body_id'] as String;
      final edgeIndex = (body['edge_index'] as num).toDouble();
      final startId = _newId('point');
      final endId = _newId('point');
      final startPoint = {'id': startId, 'x': bodyId.length.toDouble(), 'y': edgeIndex, 'is_locked': true};
      final endPoint = {'id': endId, 'x': bodyId.length.toDouble() + 10, 'y': edgeIndex, 'is_locked': true};
      points[startId] = startPoint;
      points[endId] = endPoint;
      final lineId = _newId('line');
      final line = {
        'id': lineId,
        'start_point_id': startId,
        'end_point_id': endId,
        'length': 10.0,
        // On-device feedback (bug fix): a materialized Body edge is a
        // reference to dimension against, not new solid geometry - mirrors
        // create_external_edge_reference's own construction=True.
        'construction': true,
      };
      lines[lineId] = line;
      return _json({'line': line, 'start_point': startPoint, 'end_point': endPoint}, 201);
    }

    // P48 (Sketcher-roadmap Phase 9 v1, Convert Entities): materializes a
    // Body vertex as an ordinary, real (non-construction) Point - same
    // "derive something deterministic from body_id/vertex_index" fake as
    // the external-reference route above, but a real Point, not one this
    // fake needs to track any back-link for.
    final convertVertexMatch = RegExp(
      r'^/document/parts/[^/]+/features/sketch/[^/]+/convert-entities/vertex$',
    ).hasMatch(path);
    if (convertVertexMatch && request.method == 'POST') {
      convertVertexRequestCount++;
      final key = '${body['body_id']}:${body['vertex_index']}';
      final reusedId = _convertedVertexPointIds[key];
      if (reusedId != null && points.containsKey(reusedId)) {
        return _json(points[reusedId]!, 201);
      }
      final id = _newId('point');
      final point = {
        'id': id,
        'x': (body['body_id'] as String).length.toDouble(),
        'y': (body['vertex_index'] as num).toDouble(),
        // On-device feedback ("converted edges... should be... locked at
        // that projection point"): matches the real backend's
        // `PointResponse.is_locked` for a converted (associative,
        // external-reference) Point.
        'is_locked': true,
        // DIDSA-VR plan, phase 2: the real route flags a Point a `reference: true` convert makes.
        if (body['reference'] == true) 'is_reference': true,
      };
      points[id] = point;
      _convertedVertexPointIds[key] = id;
      return _json(point, 201);
    }

    // Bug report 2026-11-18 part C3: `convert-entities/sketch`. The entity ids ARE the shape kinds (`line`, `arc`, `circle`, `ellipse`, `ellipse_arc`,
    // `spline`, `point`, `closed` = a closed free-form curve: a spline with a second one in `more`, `text` = skipped as Text, `gone` = not in the source);
    // no ids = the whole sketch, one of each shape and a Text. A real answer lists items in the order asked.
    final convertSketchMatch = RegExp(
      r'^/document/parts/[^/]+/features/sketch/[^/]+/convert-entities/sketch$',
    ).hasMatch(path);
    if (convertSketchMatch && request.method == 'POST') {
      convertSketchRequests.add(body);
      final failStatus = convertSketchFailStatus;
      if (failStatus != null) {
        return _json({'detail': {'type': 'source_after_sketch', 'message': 'Only a sketch earlier in the feature tree can be converted into this one.'}}, failStatus);
      }
      final ids = (body['entity_ids'] as List?)?.cast<String>() ??
          const ['line', 'arc', 'circle', 'ellipse', 'ellipse_arc', 'spline', 'point', 'text'];
      final items = <Map<String, dynamic>>[];
      final skipped = <Map<String, dynamic>>[];
      for (final id in ids) {
        if (id == 'text') {
          skipped.add({'entity_id': id, 'reason': 'text', 'message': 'Text is not converted.'});
        } else if (id == 'gone') {
          skipped.add({'entity_id': id, 'reason': 'not_found', 'message': 'No such entity or point in the source sketch.'});
        } else if (id == 'closed') {
          final first = convertShapeItem('spline');
          items.add({...first, 'more': [convertShapeItem('spline')], 'source_entity_id': id});
        } else {
          items.add({...convertShapeItem(id, construction: body['construction'] == true, reference: body['reference'] == true), 'source_entity_id': id});
        }
      }
      return _json({'items': items, 'skipped': skipped}, 201);
    }

    // P48's edge-shaped sibling to the vertex route above.
    final convertEdgeMatch = RegExp(
      r'^/document/parts/[^/]+/features/sketch/[^/]+/convert-entities/edge$',
    ).hasMatch(path);
    if (convertEdgeMatch && request.method == 'POST') {
      convertEdgeRequestCount++;
      final bodyId = body['body_id'] as String;
      final edgeIndex = (body['edge_index'] as num).toDouble();
      final construction = (body['construction'] as bool?) ?? false;
      final edgeKey = '$bodyId:${body['edge_index']}';
      final reused = reuseConvertedEdgeEndpoints ? _convertedEdgeEndpointIds[edgeKey] : null;
      final startId = reused?.$1 ?? _newId('point');
      final endId = reused?.$2 ?? _newId('point');
      if (reuseConvertedEdgeEndpoints) _convertedEdgeEndpointIds[edgeKey] = (startId, endId);
      // 'is_locked': true throughout this route - matches the real
      // backend's own `PointResponse.is_locked` for a converted edge's
      // associative endpoints and (`Sketch.pinned_point_ids`) its centre/
      // cardinal Points alike - see on-device feedback "converted
      // edges... should be... locked at that projection point".
      final asReference = body['reference'] == true; // DIDSA-VR plan, phase 2: flags everything the route makes
      final startPoint = {
        'id': startId,
        'x': bodyId.length.toDouble(),
        'y': edgeIndex,
        'is_locked': true,
        if (asReference) 'is_reference': true,
      };
      final endPoint = {
        'id': endId,
        'x': bodyId.length.toDouble() + 10,
        'y': edgeIndex,
        'is_locked': true,
        if (asReference) 'is_reference': true,
      };
      points[startId] = startPoint;
      points[endId] = endPoint;
      // On-device feedback ("when I offset a curved edge it creates a
      // straight line"): edgeIndex 99 is this fake's own sentinel for "the
      // real backend detected a coplanar circular edge" - returns an arc
      // instead of a line, exercising the client's own dispatch on
      // whichever of the two the response actually carries.
      // Bug report 2026-11-18 part C1: edgeIndex 101 is this fake's sentinel for "a straight edge along the sketch plane's normal", which the real
      // backend now answers with one Point and no line (`point`, start and end the same Point).
      if (edgeIndex == 101) {
        points.remove(endId);
        return _json({'point': startPoint, 'start_point': startPoint, 'end_point': startPoint}, 201);
      }
      // Bug report 2026-11-18 part C3: 102 an ellipse, 103 an elliptical arc, 104 a spline, 105 a closed free-form edge (a spline with a second in
      // `more`), 106 an elliptical arc with a `more` spline: what the real route answers for an edge seen at an angle.
      if (edgeIndex >= 102 && edgeIndex <= 106) {
        points.remove(startId);
        points.remove(endId);
        final kind = const {102: 'ellipse', 103: 'ellipse_arc', 104: 'spline', 105: 'spline', 106: 'ellipse_arc'}[edgeIndex.toInt()]!;
        final item = convertShapeItem(kind, construction: construction, reference: asReference);
        if (edgeIndex == 105) item['more'] = [convertShapeItem('spline', construction: construction, reference: asReference)];
        if (edgeIndex == 106) item['more'] = [convertShapeItem('spline', construction: construction, reference: asReference)];
        return _json(item, 201);
      }
      if (edgeIndex == 99) {
        final centerId = _newId('point');
        final centerPoint = {'id': centerId, 'x': bodyId.length.toDouble() + 5, 'y': edgeIndex, 'is_locked': true};
        points[centerId] = centerPoint;
        final arcId = _newId('arc');
        final arc = {
          'id': arcId,
          'center_point_id': centerId,
          'start_point_id': startId,
          'end_point_id': endId,
          'radius': 5.0,
          'construction': construction,
        };
        arcs[arcId] = arc;
        return _json(
          {'arc': arc, 'start_point': startPoint, 'end_point': endPoint, 'center_point': centerPoint},
          201,
        );
      }
      // On-device feedback ("offsetting the circular edge of a cylinder
      // fails with a degenerate_edge error"): edgeIndex 100 is this fake's
      // own sentinel for "the real backend detected a coplanar *full*
      // circular edge" - returns a circle (with its own 4 cardinal Points,
      // same shape the real createCircle route already fakes below) rather
      // than a line/arc, with start_point/end_point/center_point all the
      // same Point, mirroring the real backend's own contract for this
      // case.
      if (edgeIndex == 100) {
        final centerId = _newId('point');
        final centerX = bodyId.length.toDouble() + 5;
        const centerY = 0.0;
        const radius = 5.0;
        final centerPoint = {'id': centerId, 'x': centerX, 'y': centerY, 'is_locked': true};
        points[centerId] = centerPoint;
        final cardinalPointIds = <String>[];
        final cardinalOffsets = <String, (double, double)>{
          'north': (centerX, centerY + radius),
          'east': (centerX + radius, centerY),
          'south': (centerX, centerY - radius),
          'west': (centerX - radius, centerY),
        };
        for (final key in ['north', 'east', 'south', 'west']) {
          final newId = _newId('point');
          final offset = cardinalOffsets[key]!;
          points[newId] = {'id': newId, 'x': offset.$1, 'y': offset.$2, 'is_locked': true};
          cardinalPointIds.add(newId);
        }
        final circleId = _newId('circle');
        final circle = {
          'id': circleId,
          'center_point_id': centerId,
          'radius_point_id': cardinalPointIds.first,
          'radius': radius,
          'construction': construction,
          'cardinal_point_ids': cardinalPointIds,
        };
        circles[circleId] = circle;
        return _json(
          {
            'circle': circle,
            'start_point': centerPoint,
            'end_point': centerPoint,
            'center_point': centerPoint,
          },
          201,
        );
      }
      final lineId = _newId('line');
      final line = {
        'id': lineId,
        'start_point_id': startId,
        'end_point_id': endId,
        'length': 10.0,
        'construction': construction,
        if (asReference) 'is_reference': true,
      };
      lines[lineId] = line;
      return _json({'line': line, 'start_point': startPoint, 'end_point': endPoint}, 201);
    }

    // DIDSA-VR plan, phase 2.2: the face route. Face 0 of any body is a flat face square to the sketch (a line between two corners); face 1 is a round face
    // (a live centre); anything else is the real route's `face_not_perpendicular` 422.
    final convertFaceMatch = RegExp(
      r'^/document/parts/[^/]+/features/sketch/[^/]+/convert-entities/face$',
    ).hasMatch(path);
    if (convertFaceMatch && request.method == 'POST') {
      convertFaceRequestCount++;
      final bodyId = body['body_id'] as String;
      final faceIndex = (body['face_index'] as num).toInt();
      final asReference = body['reference'] == true;
      final faceKey = '$bodyId:$faceIndex';
      final already = _convertedFaces[faceKey]; // idempotent per face, like the real route
      if (already != null) return _json(already, 201);
      Map<String, dynamic> pointAt(double x, double y) {
        final id = _newId('point');
        final point = {'id': id, 'x': x, 'y': y, 'is_locked': true, if (asReference) 'is_reference': true};
        points[id] = point;
        return point;
      }

      if (faceIndex == 0) {
        final startPoint = pointAt(bodyId.length.toDouble(), 0);
        final endPoint = pointAt(bodyId.length.toDouble() + 20, 0);
        final lineId = _newId('line');
        final line = {
          'id': lineId,
          'start_point_id': startPoint['id'],
          'end_point_id': endPoint['id'],
          'length': 20.0,
          'construction': true,
          if (asReference) 'is_reference': true,
        };
        lines[lineId] = line;
        return _json(
          _convertedFaces[faceKey] = {'kind': 'line', 'line': line, 'start_point': startPoint, 'end_point': endPoint},
          201,
        );
      }
      if (faceIndex == 1) {
        return _json(_convertedFaces[faceKey] = {'kind': 'centre', 'center_point': pointAt(7, 8)}, 201);
      }
      return http.Response(jsonEncode({'detail': {'type': 'face_not_perpendicular'}}), 422, headers: {'content-type': 'application/json'});
    }

    // P49 (Sketcher-roadmap Phase 9 v1, Offset Entities): a new, real Line
    // - the fake doesn't replicate the real perpendicular-offset math
    // (covered directly by the real, executable `Sketch.offset_line`
    // tests), just returns a plausible, deterministic result good enough
    // to exercise the controller's own response handling. Reuse (an
    // already-known point/line) is opted into per-test by seeding
    // `points`/`lines` at the exact id this fake will derive, mirroring
    // how the convert-entities routes above let a test simulate reuse.
    final offsetLineMatch = RegExp(r'^/sketch/sketches/[^/]+/lines/[^/]+/offset$').firstMatch(path);
    if (offsetLineMatch != null && request.method == 'POST') {
      final distance = (body['distance'] as num).toDouble();
      final startId = 'offset-start-$distance';
      final endId = 'offset-end-$distance';
      final startPoint = points[startId] ?? {'id': startId, 'x': distance, 'y': 0.0};
      final endPoint = points[endId] ?? {'id': endId, 'x': distance, 'y': 10.0};
      points[startId] = startPoint;
      points[endId] = endPoint;
      final lineId = _newId('line');
      final line = {
        'id': lineId,
        'start_point_id': startId,
        'end_point_id': endId,
        'length': 10.0,
        'construction': false,
      };
      lines[lineId] = line;
      return _json({'line': line, 'start_point': startPoint, 'end_point': endPoint}, 201);
    }

    // P49's Circle-shaped sibling to the Line-offset route above.
    final offsetCircleMatch = RegExp(r'^/sketch/sketches/[^/]+/circles/([^/]+)/offset$').firstMatch(path);
    if (offsetCircleMatch != null && request.method == 'POST') {
      final sourceCircle = circles[offsetCircleMatch.group(1)]!;
      final distance = (body['distance'] as num).toDouble();
      final radiusPointId = 'offset-radius-$distance';
      final radiusPoint = points[radiusPointId] ?? {'id': radiusPointId, 'x': distance, 'y': 0.0};
      points[radiusPointId] = radiusPoint;
      final circleId = _newId('circle');
      final circle = {
        'id': circleId,
        'center_point_id': sourceCircle['center_point_id'],
        'radius_point_id': radiusPointId,
        'radius': (sourceCircle['radius'] as num).toDouble() + distance,
        'construction': false,
        'cardinal_point_ids': <String>[],
      };
      circles[circleId] = circle;
      return _json({'circle': circle, 'radius_point': radiusPoint}, 201);
    }

    // P49's Arc-shaped sibling to the Circle-offset route above.
    final offsetArcMatch = RegExp(r'^/sketch/sketches/[^/]+/arcs/([^/]+)/offset$').firstMatch(path);
    if (offsetArcMatch != null && request.method == 'POST') {
      final sourceArc = arcs[offsetArcMatch.group(1)]!;
      final distance = (body['distance'] as num).toDouble();
      final startId = 'offset-arc-start-$distance';
      final endId = 'offset-arc-end-$distance';
      final startPoint = points[startId] ?? {'id': startId, 'x': distance, 'y': 0.0};
      final endPoint = points[endId] ?? {'id': endId, 'x': 0.0, 'y': distance};
      points[startId] = startPoint;
      points[endId] = endPoint;
      final arcId = _newId('arc');
      final arc = {
        'id': arcId,
        'center_point_id': sourceArc['center_point_id'],
        'start_point_id': startId,
        'end_point_id': endId,
        'radius': (sourceArc['radius'] as num).toDouble() + distance,
        'construction': false,
      };
      arcs[arcId] = arc;
      return _json({'arc': arc, 'start_point': startPoint, 'end_point': endPoint}, 201);
    }

    // P54 (Offset Entities v2, chain-aware/corner-joining Offset) - same
    // "the fake doesn't replicate the real math, just a plausible
    // deterministic result" contract as offsetLineMatch/offsetArcMatch
    // above (the real corner-join math is covered directly by the real,
    // executable `Sketch.offset_chain` tests). Simulates a joined corner
    // by deriving each new Point's id from the *original* shared Point id
    // (`offset-chain-<original id>`) rather than from distance - two
    // entities that shared an original Point naturally derive the exact
    // same new Point id here, the same "same id = same join" signal the
    // real backend's own `add_or_reuse_point` produces.
    final offsetChainMatch = RegExp(r'^/sketch/sketches/[^/]+/offset-chain$').firstMatch(path);
    if (offsetChainMatch != null && request.method == 'POST') {
      final entityIds = (body['entity_ids'] as List).cast<String>();
      final distance = (body['distance'] as num).toDouble();
      final construction = body['construction'] as bool? ?? false;
      final newLines = <Map<String, dynamic>>[];
      final newArcs = <Map<String, dynamic>>[];
      final newPoints = <Map<String, dynamic>>[];
      final seenPointIds = <String>{};
      void addPoint(Map<String, dynamic> point) {
        if (seenPointIds.add(point['id'] as String)) newPoints.add(point);
      }

      for (final entityId in entityIds) {
        final sourceLine = lines[entityId];
        final sourceArc = arcs[entityId];
        if (sourceLine != null) {
          final startId = 'offset-chain-${sourceLine['start_point_id']}';
          final endId = 'offset-chain-${sourceLine['end_point_id']}';
          final startPoint = points[startId] ?? {'id': startId, 'x': distance, 'y': 0.0};
          final endPoint = points[endId] ?? {'id': endId, 'x': distance, 'y': 10.0};
          points[startId] = startPoint;
          points[endId] = endPoint;
          final lineId = _newId('line');
          final line = {
            'id': lineId,
            'start_point_id': startId,
            'end_point_id': endId,
            'length': 10.0,
            'construction': construction,
          };
          lines[lineId] = line;
          newLines.add(line);
          addPoint(startPoint);
          addPoint(endPoint);
        } else if (sourceArc != null) {
          final startId = 'offset-chain-${sourceArc['start_point_id']}';
          final endId = 'offset-chain-${sourceArc['end_point_id']}';
          final startPoint = points[startId] ?? {'id': startId, 'x': distance, 'y': 0.0};
          final endPoint = points[endId] ?? {'id': endId, 'x': 0.0, 'y': distance};
          points[startId] = startPoint;
          points[endId] = endPoint;
          final arcId = _newId('arc');
          final arc = {
            'id': arcId,
            'center_point_id': sourceArc['center_point_id'],
            'start_point_id': startId,
            'end_point_id': endId,
            'radius': (sourceArc['radius'] as num).toDouble() + distance,
            'construction': construction,
          };
          arcs[arcId] = arc;
          newArcs.add(arc);
          addPoint(startPoint);
          addPoint(endPoint);
        }
      }
      return _json({'lines': newLines, 'arcs': newArcs, 'points': newPoints}, 201);
    }

    if (pointsCollectionMatch && request.method == 'GET') {
      return _jsonList(points.values.toList(), 200);
    }

    final pointGetMatch = RegExp(r'^/sketch/sketches/[^/]+/points/(.+)$').firstMatch(path);
    if (pointGetMatch != null && request.method == 'GET') {
      final point = points[pointGetMatch.group(1)];
      if (point == null) return http.Response('not found', 404);
      return _json(point, 200);
    }

    final pointPatchMatch = RegExp(r'^/sketch/sketches/[^/]+/points/(.+)$').firstMatch(path);
    if (pointPatchMatch != null && request.method == 'PATCH') {
      final id = pointPatchMatch.group(1)!;
      final point = points[id];
      if (point == null) return http.Response('not found', 404);
      point['x'] = (body['x'] as num).toDouble();
      point['y'] = (body['y'] as num).toDouble();
      return _json(point, 200);
    }

    final sketchGetMatch = RegExp(r'^/sketch/sketches/([^/]+)$').firstMatch(path);
    if (sketchGetMatch != null && request.method == 'GET') {
      final sketch = sketches[sketchGetMatch.group(1)];
      if (sketch == null) return http.Response('not found', 404);
      return _json(sketch, 200);
    }

    final linesCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/lines$').hasMatch(path);
    if (linesCollectionMatch && request.method == 'POST') {
      final id = _newId('line');
      final line = {
        'id': id,
        'start_point_id': body['start_point_id'],
        'end_point_id': body['end_point_id'],
        'length': 1.0,
        'construction': body['construction'] as bool? ?? false,
      };
      lines[id] = line;
      return _json(line, 201);
    }
    if (linesCollectionMatch && request.method == 'GET') {
      return _jsonList(lines.values.toList(), 200);
    }

    final trimMatch = RegExp(r'^/sketch/sketches/[^/]+/lines/([^/]+)/trim$').firstMatch(path);
    if (trimMatch != null && request.method == 'POST') {
      final lineId = trimMatch.group(1)!;
      final line = lines[lineId];
      if (line == null) return http.Response('not found', 404);
      final movedPointId = body['moved_point_id'] as String;
      final startId = line['start_point_id'] as String;
      final endId = line['end_point_id'] as String;
      if (movedPointId != startId && movedPointId != endId) {
        return _json({'detail': 'moved_point_id is not one of this Line\'s own endpoints'}, 400);
      }
      final target = trimTargetPoint;
      if (target == null) {
        return _json({'detail': 'Nothing found to trim/extend this Line to'}, 422);
      }
      // Mirrors the real backend's shared-Point rule: an endpoint
      // referenced by another Line gets a fresh Point instead of being
      // moved in place.
      final sharedElsewhere = lines.values.any(
        (other) => other != line && (other['start_point_id'] == movedPointId || other['end_point_id'] == movedPointId),
      );
      if (sharedElsewhere) {
        final newPointId = _newId('point');
        points[newPointId] = {'id': newPointId, 'x': target.$1, 'y': target.$2};
        if (movedPointId == startId) {
          line['start_point_id'] = newPointId;
        } else {
          line['end_point_id'] = newPointId;
        }
        return _json({'line': line, 'moved_point': points[newPointId], 'created_new_point': true}, 200);
      }
      final movedPoint = points[movedPointId]!;
      movedPoint['x'] = target.$1;
      movedPoint['y'] = target.$2;
      return _json({'line': line, 'moved_point': movedPoint, 'created_new_point': false}, 200);
    }

    final splitTrimMatch = RegExp(r'^/sketch/sketches/[^/]+/lines/([^/]+)/split-trim$').firstMatch(path);
    if (splitTrimMatch != null && request.method == 'POST') {
      final lineId = splitTrimMatch.group(1)!;
      final line = lines[lineId];
      if (line == null) return http.Response('not found', 404);
      final targets = splitTrimTargets;
      if (targets == null) {
        return _json({'detail': 'Click on line isn\'t bracketed by two interior crossings to split at'}, 422);
      }
      final startId = line['start_point_id'] as String;
      final endId = line['end_point_id'] as String;
      final leftId = _newId('point');
      points[leftId] = {'id': leftId, 'x': targets.$1.$1, 'y': targets.$1.$2};
      final rightId = _newId('point');
      points[rightId] = {'id': rightId, 'x': targets.$2.$1, 'y': targets.$2.$2};
      final line1Id = _newId('line');
      final line1 = {
        'id': line1Id,
        'start_point_id': startId,
        'end_point_id': leftId,
        'length': 0.0,
        'construction': line['construction'],
      };
      final line2Id = _newId('line');
      final line2 = {
        'id': line2Id,
        'start_point_id': rightId,
        'end_point_id': endId,
        'length': 0.0,
        'construction': line['construction'],
      };
      lines.remove(lineId);
      lines[line1Id] = line1;
      lines[line2Id] = line2;
      return _json({'line1': line1, 'line2': line2}, 200);
    }

    final circleTrimMatch = RegExp(r'^/sketch/sketches/[^/]+/circles/([^/]+)/trim$').firstMatch(path);
    if (circleTrimMatch != null && request.method == 'POST') {
      final circleId = circleTrimMatch.group(1)!;
      final circle = circles[circleId];
      if (circle == null) return http.Response('not found', 404);
      final target = curveTrimTargetPoint;
      if (target == null) {
        return _json({'detail': 'Fewer than 2 crossings found to trim circle at'}, 422);
      }
      final startId = _newId('point');
      points[startId] = {'id': startId, 'x': target.$1, 'y': target.$2};
      final endId = _newId('point');
      points[endId] = {'id': endId, 'x': target.$1, 'y': target.$2};
      final arcId = _newId('arc');
      final arc = {
        'id': arcId,
        'center_point_id': circle['center_point_id'],
        'start_point_id': startId,
        'end_point_id': endId,
        'radius': circle['radius'],
        'construction': circle['construction'],
      };
      arcs[arcId] = arc;
      circles.remove(circleId);
      return _json({'arc': arc, 'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final arcTrimMatch = RegExp(r'^/sketch/sketches/[^/]+/arcs/([^/]+)/trim$').firstMatch(path);
    if (arcTrimMatch != null && request.method == 'POST') {
      final arcId = arcTrimMatch.group(1)!;
      final arc = arcs[arcId];
      if (arc == null) return http.Response('not found', 404);
      final movedPointId = body['moved_point_id'] as String;
      final startId = arc['start_point_id'] as String;
      final endId = arc['end_point_id'] as String;
      if (movedPointId != startId && movedPointId != endId) {
        return _json({'detail': 'moved_point_id is not one of this Arc\'s own endpoints'}, 400);
      }
      final target = curveTrimTargetPoint;
      if (target == null) {
        return _json({'detail': 'Nothing found to trim/extend this Arc to'}, 422);
      }
      final sharedElsewhere = lines.values.any(
            (other) => other['start_point_id'] == movedPointId || other['end_point_id'] == movedPointId,
          ) ||
          arcs.values.any(
            (other) => other != arc && (other['start_point_id'] == movedPointId || other['end_point_id'] == movedPointId),
          );
      if (sharedElsewhere) {
        final newPointId = _newId('point');
        points[newPointId] = {'id': newPointId, 'x': target.$1, 'y': target.$2};
        if (movedPointId == startId) {
          arc['start_point_id'] = newPointId;
        } else {
          arc['end_point_id'] = newPointId;
        }
        return _json({'arc': arc, 'moved_point': points[newPointId], 'created_new_point': true}, 200);
      }
      final movedPoint = points[movedPointId]!;
      movedPoint['x'] = target.$1;
      movedPoint['y'] = target.$2;
      return _json({'arc': arc, 'moved_point': movedPoint, 'created_new_point': false}, 200);
    }

    final circlesCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/circles$').hasMatch(path);
    if (circlesCollectionMatch && request.method == 'POST') {
      final id = _newId('circle');
      var radiusPointId = body['radius_point_id'] as String?;
      final requestedRadius = (body['radius'] as num?)?.toDouble() ?? 1.0;
      final cardinalPointIds = <String>[];
      final center = points[body['center_point_id'] as String]!;
      final centerX = (center['x'] as num).toDouble();
      final centerY = (center['y'] as num).toDouble();
      if (radiusPointId == null) {
        // Centre-point circle tool's own mode (bare radius, no
        // radius_point_id/angle) - mirrors the real backend's
        // Sketch.add_circle: the new Point becomes the circle's own north
        // cardinal point directly.
        radiusPointId = _newId('point');
        points[radiusPointId] = {
          'id': radiusPointId,
          'x': centerX,
          'y': centerY + requestedRadius,
        };
        cardinalPointIds.add(radiusPointId);
      }
      // Mirrors the real backend's _add_cardinal_points: North/East/South/
      // West always exist regardless of creation mode - North is either the
      // bare-radius Point above or created below alongside the rest.
      final cardinalOffsets = <String, (double, double)>{
        'north': (centerX, centerY + requestedRadius),
        'east': (centerX + requestedRadius, centerY),
        'south': (centerX, centerY - requestedRadius),
        'west': (centerX - requestedRadius, centerY),
      };
      final remaining = cardinalPointIds.isEmpty
          ? ['north', 'east', 'south', 'west']
          : ['east', 'south', 'west'];
      for (final key in remaining) {
        final newId = _newId('point');
        final offset = cardinalOffsets[key]!;
        points[newId] = {'id': newId, 'x': offset.$1, 'y': offset.$2};
        cardinalPointIds.add(newId);
      }
      final circle = {
        'id': id,
        'center_point_id': body['center_point_id'],
        'radius_point_id': radiusPointId,
        'radius': requestedRadius,
        'construction': false,
        'cardinal_point_ids': cardinalPointIds,
      };
      circles[id] = circle;
      // Mirrors the real backend's Sketch.add_circle, which auto-creates a
      // radius DistanceConstraint alongside the Circle, starting
      // provisional (see DistanceConstraint.provisional).
      final constraintId = _newId('constraint');
      constraints[constraintId] = {
        'id': constraintId,
        'point_a_id': body['center_point_id'],
        'point_b_id': radiusPointId,
        'distance': requestedRadius,
        'provisional': true,
      };
      circle['structural_constraint_ids'] = [constraintId];
      return _json(circle, 201);
    }
    if (circlesCollectionMatch && request.method == 'GET') {
      return _jsonList(circles.values.toList(), 200);
    }

    final arcsCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/arcs$').hasMatch(path);
    if (arcsCollectionMatch && request.method == 'POST') {
      final id = _newId('arc');
      final arc = {
        'id': id,
        'center_point_id': body['center_point_id'],
        'start_point_id': body['start_point_id'],
        'end_point_id': body['end_point_id'],
        'radius': 1.0,
        'construction': false,
      };
      arcs[id] = arc;
      // Mirrors the real backend's Sketch.add_arc: a single real radius
      // DistanceConstraint (centre-start), plus the end Point tied to it
      // via an EqualRadiusConstraint instead of a second independent
      // DistanceConstraint - see the Arc class's own docstring.
      final startConstraintId = _newId('constraint');
      constraints[startConstraintId] = {
        'id': startConstraintId,
        'point_a_id': body['center_point_id'],
        'point_b_id': body['start_point_id'],
        'distance': 1.0,
        'provisional': true,
      };
      final endConstraintId = _newId('constraint');
      constraints[endConstraintId] = {
        'id': endConstraintId,
        'type': 'equal_radius',
        'center1_point_id': body['center_point_id'],
        'radius1_point_id': body['start_point_id'],
        'center2_point_id': body['center_point_id'],
        'radius2_point_id': body['end_point_id'],
      };
      arc['structural_constraint_ids'] = [startConstraintId, endConstraintId];
      return _json(arc, 201);
    }
    if (arcsCollectionMatch && request.method == 'GET') {
      return _jsonList(arcs.values.toList(), 200);
    }

    final ellipsesCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/ellipses$').hasMatch(path);
    if (ellipsesCollectionMatch && request.method == 'POST') {
      final id = _newId('ellipse');
      final centerPoint = points[body['center_point_id']]!;
      final majorPoint = points[body['major_point_id']]!;
      final majorRadius = math.sqrt(
        math.pow((majorPoint['x'] as num) - (centerPoint['x'] as num), 2) +
            math.pow((majorPoint['y'] as num) - (centerPoint['y'] as num), 2),
      );
      final rotation = math.atan2(
        (majorPoint['y'] as num) - (centerPoint['y'] as num),
        (majorPoint['x'] as num) - (centerPoint['x'] as num),
      );
      final minorRadius = (body['minor_radius'] as num).toDouble();
      // Mirrors the real backend's Sketch.add_ellipse: a new minor-axis
      // Point placed exactly perpendicular to the major axis, plus a
      // negative-tip Point per axis (diametrically opposite the positive
      // tip) so each axis Line spans its full diameter.
      final minorAngle = rotation + math.pi / 2;
      final minorPointId = _newId('point');
      points[minorPointId] = {
        'id': minorPointId,
        'x': (centerPoint['x'] as num) + minorRadius * math.cos(minorAngle),
        'y': (centerPoint['y'] as num) + minorRadius * math.sin(minorAngle),
      };
      final majorPointNegId = _newId('point');
      points[majorPointNegId] = {
        'id': majorPointNegId,
        'x': (centerPoint['x'] as num) - majorRadius * math.cos(rotation),
        'y': (centerPoint['y'] as num) - majorRadius * math.sin(rotation),
      };
      final minorPointNegId = _newId('point');
      points[minorPointNegId] = {
        'id': minorPointNegId,
        'x': (centerPoint['x'] as num) - minorRadius * math.cos(minorAngle),
        'y': (centerPoint['y'] as num) - minorRadius * math.sin(minorAngle),
      };
      final majorAxisLineId = _newId('line');
      lines[majorAxisLineId] = {
        'id': majorAxisLineId,
        'start_point_id': majorPointNegId,
        'end_point_id': body['major_point_id'],
        'length': majorRadius * 2,
        'construction': true,
      };
      final minorAxisLineId = _newId('line');
      lines[minorAxisLineId] = {
        'id': minorAxisLineId,
        'start_point_id': minorPointNegId,
        'end_point_id': minorPointId,
        'length': minorRadius * 2,
        'construction': true,
      };
      final ellipse = {
        'id': id,
        'center_point_id': body['center_point_id'],
        'major_point_id': body['major_point_id'],
        'major_point_neg_id': majorPointNegId,
        'minor_point_id': minorPointId,
        'minor_point_neg_id': minorPointNegId,
        'major_axis_line_id': majorAxisLineId,
        'minor_axis_line_id': minorAxisLineId,
        'major_radius': majorRadius,
        'minor_radius': minorRadius,
        'rotation': rotation,
        'construction': body['construction'] as bool? ?? false,
      };
      ellipses[id] = ellipse;
      // Mirrors the real backend's Sketch.add_ellipse, which auto-creates
      // major-axis and minor-axis DistanceConstraints, an AtMidpointConstraint
      // per axis (pinning center as the midpoint of the full axis Line), plus
      // a PerpendicularConstraint tying the two axis Lines together.
      final majorConstraintId = _newId('constraint');
      constraints[majorConstraintId] = {
        'id': majorConstraintId,
        'point_a_id': body['center_point_id'],
        'point_b_id': body['major_point_id'],
        'distance': majorRadius,
        'provisional': true,
      };
      final minorConstraintId = _newId('constraint');
      constraints[minorConstraintId] = {
        'id': minorConstraintId,
        'point_a_id': body['center_point_id'],
        'point_b_id': minorPointId,
        'distance': minorRadius,
        'provisional': true,
      };
      final majorMidpointConstraintId = _newId('constraint');
      constraints[majorMidpointConstraintId] = {
        'id': majorMidpointConstraintId,
        'type': 'at_midpoint',
        'point_id': body['center_point_id'],
        'line_id': majorAxisLineId,
      };
      final minorMidpointConstraintId = _newId('constraint');
      constraints[minorMidpointConstraintId] = {
        'id': minorMidpointConstraintId,
        'type': 'at_midpoint',
        'point_id': body['center_point_id'],
        'line_id': minorAxisLineId,
      };
      final perpendicularConstraintId = _newId('constraint');
      constraints[perpendicularConstraintId] = {
        'id': perpendicularConstraintId,
        'type': 'perpendicular',
        'line1_id': majorAxisLineId,
        'line2_id': minorAxisLineId,
      };
      ellipse['structural_constraint_ids'] = [
        majorConstraintId,
        minorConstraintId,
        majorMidpointConstraintId,
        minorMidpointConstraintId,
        perpendicularConstraintId,
      ];
      return _json(ellipse, 201);
    }
    if (ellipsesCollectionMatch && request.method == 'GET') {
      return _jsonList(ellipses.values.toList(), 200);
    }

    final ellipseTrimMatch = RegExp(r'^/sketch/sketches/[^/]+/ellipses/([^/]+)/trim$').firstMatch(path);
    if (ellipseTrimMatch != null && request.method == 'POST') {
      final ellipseId = ellipseTrimMatch.group(1)!;
      final ellipse = ellipses[ellipseId];
      if (ellipse == null) return http.Response('not found', 404);
      final target = curveTrimTargetPoint;
      if (target == null) {
        return _json({'detail': 'Fewer than 2 crossings found to trim ellipse at'}, 422);
      }
      final minorPointId = _newId('point');
      points[minorPointId] = {'id': minorPointId, 'x': target.$1, 'y': target.$2};
      final startId = _newId('point');
      points[startId] = {'id': startId, 'x': target.$1, 'y': target.$2};
      final endId = _newId('point');
      points[endId] = {'id': endId, 'x': target.$1, 'y': target.$2};
      final majorAxisLineId = _newId('line');
      lines[majorAxisLineId] = {
        'id': majorAxisLineId,
        'start_point_id': ellipse['center_point_id'],
        'end_point_id': ellipse['major_point_id'],
        'length': ellipse['major_radius'],
        'construction': true,
      };
      final minorAxisLineId = _newId('line');
      lines[minorAxisLineId] = {
        'id': minorAxisLineId,
        'start_point_id': ellipse['center_point_id'],
        'end_point_id': minorPointId,
        'length': ellipse['minor_radius'],
        'construction': true,
      };
      final ellipseArcId = _newId('ellipseArc');
      final ellipseArc = {
        'id': ellipseArcId,
        'center_point_id': ellipse['center_point_id'],
        'major_point_id': ellipse['major_point_id'],
        'minor_point_id': minorPointId,
        'start_point_id': startId,
        'end_point_id': endId,
        'major_axis_line_id': majorAxisLineId,
        'minor_axis_line_id': minorAxisLineId,
        'major_radius': ellipse['major_radius'],
        'minor_radius': ellipse['minor_radius'],
        'rotation': ellipse['rotation'],
        'construction': ellipse['construction'],
      };
      ellipseArcs[ellipseArcId] = ellipseArc;
      ellipses.remove(ellipseId);
      return _json({'ellipse_arc': ellipseArc, 'pruned_point_ids': _reportAndApplyPrunedPoints()}, 200);
    }

    final ellipseArcsCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/ellipse-arcs$').hasMatch(path);
    if (ellipseArcsCollectionMatch && request.method == 'POST') {
      final id = _newId('ellipseArc');
      final centerPoint = points[body['center_point_id']]!;
      final majorPoint = points[body['major_point_id']]!;
      final cx = (centerPoint['x'] as num).toDouble();
      final cy = (centerPoint['y'] as num).toDouble();
      final majorRadius = math.sqrt(
        math.pow((majorPoint['x'] as num) - cx, 2) + math.pow((majorPoint['y'] as num) - cy, 2),
      );
      final rotation = math.atan2((majorPoint['y'] as num) - cy, (majorPoint['x'] as num) - cx);
      final minorRadius = (body['minor_radius'] as num).toDouble();
      final startAngle = (body['start_angle'] as num).toDouble();
      final endAngle = (body['end_angle'] as num).toDouble();

      // Mirrors the real backend's Sketch.add_ellipse_arc: a new minor-axis
      // Point placed exactly perpendicular to the major axis, plus two new
      // Points placed exactly on the curve at start_angle/end_angle - see
      // that method's own `_point_on_ellipse` closure.
      final minorAngle = rotation + math.pi / 2;
      final minorPointId = _newId('point');
      points[minorPointId] = {
        'id': minorPointId,
        'x': cx + minorRadius * math.cos(minorAngle),
        'y': cy + minorRadius * math.sin(minorAngle),
      };
      (double, double) pointOnEllipse(double localAngle) {
        final u = majorRadius * math.cos(localAngle);
        final v = minorRadius * math.sin(localAngle);
        final cosR = math.cos(rotation), sinR = math.sin(rotation);
        return (cx + u * cosR - v * sinR, cy + u * sinR + v * cosR);
      }

      final (startX, startY) = pointOnEllipse(startAngle);
      final startPointId = _newId('point');
      points[startPointId] = {'id': startPointId, 'x': startX, 'y': startY};
      final (endX, endY) = pointOnEllipse(endAngle);
      final endPointId = _newId('point');
      points[endPointId] = {'id': endPointId, 'x': endX, 'y': endY};

      final majorAxisLineId = _newId('line');
      lines[majorAxisLineId] = {
        'id': majorAxisLineId,
        'start_point_id': body['center_point_id'],
        'end_point_id': body['major_point_id'],
        'length': majorRadius,
        'construction': true,
      };
      final minorAxisLineId = _newId('line');
      lines[minorAxisLineId] = {
        'id': minorAxisLineId,
        'start_point_id': body['center_point_id'],
        'end_point_id': minorPointId,
        'length': minorRadius,
        'construction': true,
      };
      final ellipseArc = {
        'id': id,
        'center_point_id': body['center_point_id'],
        'major_point_id': body['major_point_id'],
        'minor_point_id': minorPointId,
        'start_point_id': startPointId,
        'end_point_id': endPointId,
        'major_axis_line_id': majorAxisLineId,
        'minor_axis_line_id': minorAxisLineId,
        'major_radius': majorRadius,
        'minor_radius': minorRadius,
        'rotation': rotation,
        'construction': body['construction'] as bool? ?? false,
      };
      ellipseArcs[id] = ellipseArc;
      // Mirrors the real backend's Sketch.add_ellipse_arc, which auto-
      // creates major/minor DistanceConstraints, a PerpendicularConstraint
      // tying the two axis Lines together, and a PointOnEllipseConstraint
      // per curve Point.
      final majorConstraintId = _newId('constraint');
      constraints[majorConstraintId] = {
        'id': majorConstraintId,
        'point_a_id': body['center_point_id'],
        'point_b_id': body['major_point_id'],
        'distance': majorRadius,
        'provisional': true,
      };
      final minorConstraintId = _newId('constraint');
      constraints[minorConstraintId] = {
        'id': minorConstraintId,
        'point_a_id': body['center_point_id'],
        'point_b_id': minorPointId,
        'distance': minorRadius,
        'provisional': true,
      };
      final perpendicularConstraintId = _newId('constraint');
      constraints[perpendicularConstraintId] = {
        'id': perpendicularConstraintId,
        'type': 'perpendicular',
        'line1_id': majorAxisLineId,
        'line2_id': minorAxisLineId,
      };
      final startOnEllipseConstraintId = _newId('constraint');
      constraints[startOnEllipseConstraintId] = {
        'id': startOnEllipseConstraintId,
        'type': 'point_on_ellipse',
        'point_id': startPointId,
        'ellipse_id': id,
        'center_point_id': body['center_point_id'],
        'major_point_id': body['major_point_id'],
        'minor_point_id': minorPointId,
      };
      final endOnEllipseConstraintId = _newId('constraint');
      constraints[endOnEllipseConstraintId] = {
        'id': endOnEllipseConstraintId,
        'type': 'point_on_ellipse',
        'point_id': endPointId,
        'ellipse_id': id,
        'center_point_id': body['center_point_id'],
        'major_point_id': body['major_point_id'],
        'minor_point_id': minorPointId,
      };
      ellipseArc['structural_constraint_ids'] = [
        majorConstraintId,
        minorConstraintId,
        perpendicularConstraintId,
        startOnEllipseConstraintId,
        endOnEllipseConstraintId,
      ];
      return _json(ellipseArc, 201);
    }
    if (ellipseArcsCollectionMatch && request.method == 'GET') {
      return _jsonList(ellipseArcs.values.toList(), 200);
    }

    final polygonsCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/polygons$').hasMatch(path);
    if (polygonsCollectionMatch && request.method == 'POST') {
      final id = _newId('polygon');
      final sides = body['sides'] as int;
      final centerPoint = points[body['center_point_id']]!;
      final firstVertex = points[body['first_vertex_point_id']]!;
      final cx = (centerPoint['x'] as num).toDouble();
      final cy = (centerPoint['y'] as num).toDouble();
      final radius = math.sqrt(
        math.pow((firstVertex['x'] as num) - cx, 2) + math.pow((firstVertex['y'] as num) - cy, 2),
      );
      final baseAngle = math.atan2((firstVertex['y'] as num) - cy, (firstVertex['x'] as num) - cx);
      // Mirrors the real backend's Sketch.add_polygon: the first vertex is
      // reused as-is, every other vertex is a fresh Point placed evenly
      // around the circle.
      final vertexPointIds = <String>[body['first_vertex_point_id'] as String];
      for (var i = 1; i < sides; i++) {
        final angle = baseAngle + 2 * math.pi * i / sides;
        final vertexId = _newId('point');
        points[vertexId] = {'id': vertexId, 'x': cx + radius * math.cos(angle), 'y': cy + radius * math.sin(angle)};
        vertexPointIds.add(vertexId);
      }
      final lineIds = <String>[];
      for (var i = 0; i < sides; i++) {
        final lineId = _newId('line');
        lines[lineId] = {
          'id': lineId,
          'start_point_id': vertexPointIds[i],
          'end_point_id': vertexPointIds[(i + 1) % sides],
          'length': 1.0,
          'construction': false,
        };
        lineIds.add(lineId);
      }
      // Bug fix: mirrors the real backend's Polygon redesign (see
      // app.sketch.models.Polygon's own docstring) - a radial construction
      // Line per vertex (center to that vertex), with AngleConstraint
      // pinning each vertex's own central angle between consecutive radial
      // Lines, replacing the old edge-to-edge EqualLength/Angle chain.
      // `radial_line_ids` is a required field on the real PolygonResponse
      // now (see PolygonDto.fromJson) - omitting it here throws a null-cast
      // the instant any test creates a Polygon through this fake.
      final radialLineIds = <String>[];
      for (var i = 0; i < sides; i++) {
        final radialLineId = _newId('line');
        lines[radialLineId] = {
          'id': radialLineId,
          'start_point_id': body['center_point_id'],
          'end_point_id': vertexPointIds[i],
          'length': radius,
          'construction': true,
        };
        radialLineIds.add(radialLineId);
      }
      final constraintIds = <String>[];
      final radiusConstraintId = _newId('constraint');
      constraints[radiusConstraintId] = {
        'id': radiusConstraintId,
        'point_a_id': body['center_point_id'],
        'point_b_id': vertexPointIds[0],
        'distance': radius,
        'provisional': true,
      };
      constraintIds.add(radiusConstraintId);
      for (var i = 1; i < sides; i++) {
        final equalRadiusId = _newId('constraint');
        constraints[equalRadiusId] = {
          'id': equalRadiusId,
          'type': 'equal_radius',
          'center1_point_id': body['center_point_id'],
          'radius1_point_id': vertexPointIds[0],
          'center2_point_id': body['center_point_id'],
          'radius2_point_id': vertexPointIds[i],
        };
        constraintIds.add(equalRadiusId);
      }
      for (var i = 1; i < sides; i++) {
        final angleId = _newId('constraint');
        constraints[angleId] = {
          'id': angleId,
          'type': 'angle',
          'line1_id': radialLineIds[i - 1],
          'line2_id': radialLineIds[i],
          'angle_degrees': 360.0 / sides,
        };
        constraintIds.add(angleId);
      }
      String? circumscribedCircleId;
      String? inscribedCircleId;
      // Mirrors the real backend's Sketch.add_polygon own reference_circles
      // option (on-device feedback: "the 2 construction circles should be
      // drawn and visible to the user to dimension and use in the
      // sketch") - a minimal stand-in for the full circle-creation POST
      // handler above (same shape: cardinal points + a provisional radius
      // DistanceConstraint), just inlined rather than reused since that's
      // structured as its own HTTP handler.
      final referenceCircleConstraintIds = <String>[];
      Map<String, dynamic> makeReferenceCircle(String radiusPointId, double circleRadius, {bool shareRadius = false}) {
        final circleId = _newId('circle');
        final cardinalPointIds = <String>[];
        final cardinalOffsets = <String, (double, double)>{
          'north': (cx, cy + circleRadius),
          'east': (cx + circleRadius, cy),
          'south': (cx, cy - circleRadius),
          'west': (cx - circleRadius, cy),
        };
        for (final key in ['north', 'east', 'south', 'west']) {
          final newId = _newId('point');
          final offset = cardinalOffsets[key]!;
          points[newId] = {'id': newId, 'x': offset.$1, 'y': offset.$2};
          cardinalPointIds.add(newId);
        }
        circles[circleId] = {
          'id': circleId,
          'center_point_id': body['center_point_id'],
          'radius_point_id': radiusPointId,
          'radius': circleRadius,
          'construction': true,
          'cardinal_point_ids': cardinalPointIds,
        };
        // Mirrors the real backend: the circumscribed circle reuses the Polygon's own radius
        // constraint (`shared_radius_constraint_id`) instead of adding a second one.
        if (!shareRadius) {
          final constraintId = _newId('constraint');
          constraints[constraintId] = {
            'id': constraintId,
            'point_a_id': body['center_point_id'],
            'point_b_id': radiusPointId,
            'distance': circleRadius,
            'provisional': true,
          };
          referenceCircleConstraintIds.add(constraintId);
        }
        return circles[circleId]!;
      }

      if (body['reference_circles'] == true) {
        circumscribedCircleId = makeReferenceCircle(vertexPointIds[0], radius, shareRadius: true)['id'] as String;
        final inradius = radius * math.cos(math.pi / sides);
        final inscribedRadiusPointId = _newId('point');
        points[inscribedRadiusPointId] = {'id': inscribedRadiusPointId, 'x': cx + inradius, 'y': cy};
        inscribedCircleId = makeReferenceCircle(inscribedRadiusPointId, inradius)['id'] as String;
        // Mirrors add_polygon: the inscribed circle is tied to the first edge by a real TangentConstraint.
        final tangentId = _newId('constraint');
        constraints[tangentId] = {
          'id': tangentId,
          'type': 'tangent',
          'center_point_id': body['center_point_id'],
          'radius_point_id': inscribedRadiusPointId,
          'line_id': lineIds[0],
        };
        constraintIds.add(tangentId);
      }

      final polygon = {
        'id': id,
        'center_point_id': body['center_point_id'],
        'vertex_point_ids': vertexPointIds,
        'line_ids': lineIds,
        'radial_line_ids': radialLineIds,
        'radius': radius,
        'sides': sides,
        'construction': body['construction'] as bool? ?? false,
        'circumscribed_circle_id': circumscribedCircleId,
        'inscribed_circle_id': inscribedCircleId,
        // Mirrors the real PolygonResponse.structural_constraint_ids: the
        // constraints that only hold the regular shape (and the reference
        // circles' own radius constraints).
        'structural_constraint_ids': [...constraintIds, ...referenceCircleConstraintIds],
        // Not part of the real API response - kept only so this fake's own
        // DELETE handler above knows which Constraints to cascade, mirroring
        // the real backend's Sketch.delete_polygon.
        '_constraint_ids': constraintIds,
      };
      polygons[id] = polygon;
      return _json(polygon, 201);
    }
    if (polygonsCollectionMatch && request.method == 'GET') {
      return _jsonList(polygons.values.toList(), 200);
    }

    final slotsCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/slots$').hasMatch(path);
    if (slotsCollectionMatch && request.method == 'POST') {
      final id = _newId('slot');
      final center1Id = body['center1_point_id'] as String;
      final center2Id = body['center2_point_id'] as String;
      final radius = (body['radius'] as num).toDouble();
      final c1 = points[center1Id]!;
      final c2 = points[center2Id]!;
      final c1x = (c1['x'] as num).toDouble(), c1y = (c1['y'] as num).toDouble();
      final c2x = (c2['x'] as num).toDouble(), c2y = (c2['y'] as num).toDouble();
      final dx = c2x - c1x, dy = c2y - c1y;
      final length = math.sqrt(dx * dx + dy * dy);
      final dirX = dx / length, dirY = dy / length;
      final normalX = -dirY, normalY = dirX;
      // Mirrors the real backend's Sketch.add_slot exactly - see that
      // method's own doc comment for the corner-pairing geometry.
      String newPointAt(double x, double y) {
        final pid = _newId('point');
        points[pid] = {'id': pid, 'x': x, 'y': y};
        return pid;
      }

      final aId = newPointAt(c1x + normalX * radius, c1y + normalY * radius);
      final bId = newPointAt(c1x - normalX * radius, c1y - normalY * radius);
      final cId = newPointAt(c2x - normalX * radius, c2y - normalY * radius);
      final dId = newPointAt(c2x + normalX * radius, c2y + normalY * radius);

      final centerlineId = _newId('line');
      lines[centerlineId] = {
        'id': centerlineId,
        'start_point_id': center1Id,
        'end_point_id': center2Id,
        'length': length,
        'construction': true,
      };

      final constraintIds = <String>[];
      String newArc(String centerId, String startId, String endId) {
        final arcId = _newId('arc');
        arcs[arcId] = {
          'id': arcId,
          'center_point_id': centerId,
          'start_point_id': startId,
          'end_point_id': endId,
          'radius': radius,
          'construction': false,
        };
        final radiusConstraintId = _newId('constraint');
        constraints[radiusConstraintId] = {
          'id': radiusConstraintId,
          'point_a_id': centerId,
          'point_b_id': startId,
          'distance': radius,
          'provisional': true,
        };
        arcs[arcId]!['_radius_constraint_id'] = radiusConstraintId;
        final endConstraintId = _newId('constraint');
        constraints[endConstraintId] = {
          'id': endConstraintId,
          'type': 'equal_radius',
          'center1_point_id': centerId,
          'radius1_point_id': startId,
          'center2_point_id': centerId,
          'radius2_point_id': endId,
        };
        constraintIds.add(endConstraintId);
        return arcId;
      }

      final arc1Id = newArc(center1Id, aId, bId);
      final line1Id = _newId('line');
      lines[line1Id] = {'id': line1Id, 'start_point_id': bId, 'end_point_id': cId, 'length': 1.0, 'construction': false};
      final arc2Id = newArc(center2Id, cId, dId);
      final line2Id = _newId('line');
      lines[line2Id] = {'id': line2Id, 'start_point_id': dId, 'end_point_id': aId, 'length': 1.0, 'construction': false};

      // arc2's own provisional radius DistanceConstraint is replaced with
      // ties back to arc1's, same as the real backend.
      final arc2RadiusConstraintId = arcs[arc2Id]!.remove('_radius_constraint_id') as String;
      constraints.remove(arc2RadiusConstraintId);
      final radiusConstraintId = arcs[arc1Id]!.remove('_radius_constraint_id') as String;
      // DOF plan part 4d: two construction chords (a to b, c to d) hold each centre between its rim Points, and line1
      // is parallel to the centreline and as long: an independent set, the same as the real backend.
      String newChord(String startId, String endId) {
        final chordId = _newId('line');
        lines[chordId] = {'id': chordId, 'start_point_id': startId, 'end_point_id': endId, 'length': 2 * radius, 'construction': true};
        return chordId;
      }

      final chord1Id = newChord(aId, bId);
      final chord2Id = newChord(cId, dId);
      String newConstraint(Map<String, dynamic> fields) {
        final constraintId = _newId('constraint');
        constraints[constraintId] = {'id': constraintId, ...fields};
        constraintIds.add(constraintId);
        return constraintId;
      }

      newConstraint({'type': 'point_on_line', 'point_id': center1Id, 'line_id': chord1Id});
      newConstraint({'type': 'perpendicular', 'line1_id': chord1Id, 'line2_id': centerlineId});
      newConstraint({'type': 'point_on_line', 'point_id': center2Id, 'line_id': chord2Id});
      newConstraint({'type': 'parallel', 'line1_id': line1Id, 'line2_id': centerlineId});
      newConstraint({'type': 'equal_length', 'line1_id': line1Id, 'line2_id': centerlineId});
      constraintIds.add(radiusConstraintId);

      final slot = {
        'id': id,
        'center1_point_id': center1Id,
        'center2_point_id': center2Id,
        'centerline_id': centerlineId,
        'arc1_id': arc1Id,
        'arc2_id': arc2Id,
        'line1_id': line1Id,
        'line2_id': line2Id,
        'a_point_id': aId,
        'b_point_id': bId,
        'c_point_id': cId,
        'd_point_id': dId,
        'chord1_id': chord1Id,
        'chord2_id': chord2Id,
        'radius': radius,
        'construction': body['construction'] as bool? ?? false,
        // Not part of the real API response - kept only so this fake's own
        // DELETE handler knows which Constraints to cascade.
        'structural_constraint_ids': constraintIds,
        '_constraint_ids': constraintIds,
      };
      slots[id] = slot;
      return _json(slot, 201);
    }
    if (slotsCollectionMatch && request.method == 'GET') {
      return _jsonList(slots.values.toList(), 200);
    }

    final rectanglesCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/rectangles$').hasMatch(path);
    if (rectanglesCollectionMatch && request.method == 'POST') {
      final id = _newId('rectangle');
      final cornerIds = (body['corner_point_ids'] as List).cast<String>();
      final axisAligned = body['axis_aligned'] as bool? ?? true;
      // Mirrors the real backend's Sketch.add_rectangle exactly - see that
      // method's own doc comment for the fixed corner0->1->2->3->0 edge
      // order and the axis-aligned-vs-free constraint chains.
      final lineIds = <String>[];
      for (var i = 0; i < 4; i++) {
        final lineId = _newId('line');
        lines[lineId] = {
          'id': lineId,
          'start_point_id': cornerIds[i],
          'end_point_id': cornerIds[(i + 1) % 4],
          'length': 1.0,
          'construction': false,
        };
        lineIds.add(lineId);
      }

      final constraintIds = <String>[];
      String? centerPointId;
      String? diagonalLineId;
      String? diagonal2LineId;
      if (axisAligned) {
        for (final lineId in [lineIds[0], lineIds[2]]) {
          final line = lines[lineId]!;
          final cid = _newId('constraint');
          constraints[cid] = {
            'id': cid,
            'type': 'horizontal',
            'line_id': lineId,
            'point_a_id': line['start_point_id'],
            'point_b_id': line['end_point_id'],
          };
          constraintIds.add(cid);
        }
        for (final lineId in [lineIds[1], lineIds[3]]) {
          final line = lines[lineId]!;
          final cid = _newId('constraint');
          constraints[cid] = {
            'id': cid,
            'type': 'vertical',
            'line_id': lineId,
            'point_a_id': line['start_point_id'],
            'point_b_id': line['end_point_id'],
          };
          constraintIds.add(cid);
        }
        diagonalLineId = _newId('line');
        lines[diagonalLineId] = {
          'id': diagonalLineId,
          'start_point_id': cornerIds[0],
          'end_point_id': cornerIds[2],
          'length': 1.0,
          'construction': true,
        };
        diagonal2LineId = _newId('line');
        lines[diagonal2LineId] = {
          'id': diagonal2LineId,
          'start_point_id': cornerIds[1],
          'end_point_id': cornerIds[3],
          'length': 1.0,
          'construction': true,
        };
        final corner0 = points[cornerIds[0]]!;
        final corner1 = points[cornerIds[1]]!;
        final corner2 = points[cornerIds[2]]!;
        final corner3 = points[cornerIds[3]]!;
        final centerX = ((corner0['x'] as num).toDouble() +
                (corner1['x'] as num).toDouble() +
                (corner2['x'] as num).toDouble() +
                (corner3['x'] as num).toDouble()) /
            4;
        final centerY = ((corner0['y'] as num).toDouble() +
                (corner1['y'] as num).toDouble() +
                (corner2['y'] as num).toDouble() +
                (corner3['y'] as num).toDouble()) /
            4;
        centerPointId = _newId('point');
        points[centerPointId] = {'id': centerPointId, 'x': centerX, 'y': centerY};
        final midCid = _newId('constraint');
        constraints[midCid] = {
          'id': midCid,
          'type': 'at_midpoint',
          'point_id': centerPointId,
          'line_id': diagonalLineId,
        };
        constraintIds.add(midCid);
      } else {
        for (final pair in [(lineIds[0], lineIds[1]), (lineIds[1], lineIds[2]), (lineIds[2], lineIds[3])]) {
          final cid = _newId('constraint');
          constraints[cid] = {'id': cid, 'type': 'perpendicular', 'line1_id': pair.$1, 'line2_id': pair.$2};
          constraintIds.add(cid);
        }
      }

      final rectangle = {
        'id': id,
        'corner_point_ids': cornerIds,
        'line_ids': lineIds,
        'axis_aligned': axisAligned,
        'center_point_id': centerPointId,
        'diagonal_line_id': diagonalLineId,
        'diagonal2_line_id': diagonal2LineId,
        'construction': body['construction'] as bool? ?? false,
        // Not part of the real API response - kept only so this fake's own
        // DELETE handler knows which Constraints to cascade.
        'structural_constraint_ids': constraintIds,
        '_constraint_ids': constraintIds,
      };
      rectangles[id] = rectangle;
      return _json(rectangle, 201);
    }
    if (rectanglesCollectionMatch && request.method == 'GET') {
      return _jsonList(rectangles.values.toList(), 200);
    }

    final splinesCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/splines$').hasMatch(path);
    if (splinesCollectionMatch && request.method == 'POST') {
      final id = _newId('spline');
      final throughPointIds = (body['through_point_ids'] as List).cast<String>();
      final controlPointIds = <String>[];
      // Mirrors the real backend's Sketch.add_spline, which places 2 control
      // points per segment at a 1/3-offset along each through-point chord,
      // plus a spline_tangent constraint per interior joint.
      for (var i = 0; i < throughPointIds.length - 1; i++) {
        final p0 = points[throughPointIds[i]]!;
        final p3 = points[throughPointIds[i + 1]]!;
        final x0 = p0['x'] as num, y0 = p0['y'] as num;
        final x3 = p3['x'] as num, y3 = p3['y'] as num;
        final c1Id = _newId('point');
        points[c1Id] = {'id': c1Id, 'x': x0 + (x3 - x0) / 3, 'y': y0 + (y3 - y0) / 3};
        final c2Id = _newId('point');
        points[c2Id] = {'id': c2Id, 'x': x0 + 2 * (x3 - x0) / 3, 'y': y0 + 2 * (y3 - y0) / 3};
        controlPointIds.addAll([c1Id, c2Id]);
      }
      final tangentConstraintIds = <String>[];
      for (var i = 0; i < throughPointIds.length - 2; i++) {
        final constraintId = _newId('constraint');
        constraints[constraintId] = {
          'id': constraintId,
          'type': 'spline_tangent',
          'spline_id': id,
          'segment_a_p0': throughPointIds[i],
          'segment_a_p1': controlPointIds[2 * i],
          'segment_a_p2': controlPointIds[2 * i + 1],
          'segment_a_p3': throughPointIds[i + 1],
          'segment_b_p0': throughPointIds[i + 1],
          'segment_b_p1': controlPointIds[2 * (i + 1)],
          'segment_b_p2': controlPointIds[2 * (i + 1) + 1],
          'segment_b_p3': throughPointIds[i + 2],
        };
        tangentConstraintIds.add(constraintId);
      }
      final spline = {
        'id': id,
        'through_point_ids': throughPointIds,
        'control_point_ids': controlPointIds,
        'tangent_constraint_ids': tangentConstraintIds,
        'construction': body['construction'] as bool? ?? false,
      };
      splines[id] = spline;
      return _json(spline, 201);
    }
    if (splinesCollectionMatch && request.method == 'GET') {
      return _jsonList(splines.values.toList(), 200);
    }

    final textsCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/texts$').hasMatch(path);
    if (textsCollectionMatch && request.method == 'POST') {
      final id = _newId('text');
      final text = <String, dynamic>{...textDefaults, ...body, 'id': id}..remove('number');
      texts[id] = text;
      return _json(text, 201);
    }
    if (textsCollectionMatch && request.method == 'GET') {
      return _jsonList(texts.values.toList(), 200);
    }

    final constraintsCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/constraints$').hasMatch(path);
    if (constraintsCollectionMatch && request.method == 'POST') {
      if (failCreate?.call(body) ?? false) return _json({'detail': 'refused for the test'}, 400);
      final refusedKind = body['number'] == null ? redundantKind?.call(body) : null;
      if (refusedKind != null) {
        return _json({
          'detail': {
            'type': 'redundant_constraint',
            'kind': refusedKind,
            'message': refusedKind == 'dimension' ? 'Already defined by other dimensions or relations' : 'Already implied',
          },
        }, 422);
      }
      final id = _newId('constraint');
      final type = body['type'] as String? ?? 'distance';
      Map<String, dynamic> constraint;
      switch (type) {
        case 'vertical':
          final line = lines[body['line_id']];
          constraint = {
            'id': id,
            'type': 'vertical',
            'line_id': body['line_id'],
            'point_a_id': line?['start_point_id'],
            'point_b_id': line?['end_point_id'],
          };
          break;
        case 'horizontal':
          final line = lines[body['line_id']];
          constraint = {
            'id': id,
            'type': 'horizontal',
            'line_id': body['line_id'],
            'point_a_id': line?['start_point_id'],
            'point_b_id': line?['end_point_id'],
          };
          break;
        case 'angle':
          constraint = {
            'id': id,
            'type': 'angle',
            'line1_id': body['line1_id'],
            'line2_id': body['line2_id'],
            'angle_degrees': (body['angle_degrees'] as num).toDouble(),
            if (body['quadrant'] != null) 'quadrant': body['quadrant'],
          };
          break;
        case 'coincident':
          constraint = {
            'id': id,
            'type': 'coincident',
            'point_a_id': body['point_a_id'],
            'point_b_id': body['point_b_id'],
          };
          break;
        case 'concentric':
          constraint = {
            'id': id,
            'type': 'concentric',
            'entity1_id': body['entity1_id'],
            'entity2_id': body['entity2_id'],
            'center1_point_id': _centerRadiusPointIds(body['entity1_id'] as String).$1,
            'center2_point_id': _centerRadiusPointIds(body['entity2_id'] as String).$1,
          };
          break;
        case 'parallel':
          constraint = {
            'id': id,
            'type': 'parallel',
            'line1_id': body['line1_id'],
            'line2_id': body['line2_id'],
          };
          break;
        case 'perpendicular':
          constraint = {
            'id': id,
            'type': 'perpendicular',
            'line1_id': body['line1_id'],
            'line2_id': body['line2_id'],
          };
          break;
        case 'equal_length':
          constraint = {
            'id': id,
            'type': 'equal_length',
            'line1_id': body['line1_id'],
            'line2_id': body['line2_id'],
          };
          break;
        case 'collinear':
          constraint = {
            'id': id,
            'type': 'collinear',
            'line1_id': body['line1_id'],
            'line2_id': body['line2_id'],
          };
          break;
        case 'line_distance':
          constraint = {
            'id': id,
            'type': 'line_distance',
            'line1_id': body['line1_id'],
            'line2_id': body['line2_id'],
            'distance': (body['distance'] as num).toDouble(),
          };
          break;
        case 'point_line_distance':
          constraint = {
            'id': id,
            'type': 'point_line_distance',
            'point_id': body['point_id'],
            'line_id': body['line_id'],
            'distance': (body['distance'] as num).toDouble(),
          };
          break;
        case 'at_midpoint':
          constraint = {
            'id': id,
            'type': 'at_midpoint',
            'point_id': body['point_id'],
            'line_id': body['line_id'],
          };
          break;
        case 'tangent':
          final radiusPointId = _centerRadiusPointIds(body['circle_or_arc_id'] as String).$2;
          constraint = {
            'id': id,
            'type': 'tangent',
            'center_point_id': _centerRadiusPointIds(body['circle_or_arc_id'] as String).$1,
            'radius_point_id': radiusPointId,
            'line_id': body['line_id'],
          };
          break;
        case 'curve_tangent':
          constraint = {
            'id': id,
            'type': 'curve_tangent',
            'entity1_id': body['entity1_id'],
            'entity2_id': body['entity2_id'],
            'center1_point_id': _centerRadiusPointIds(body['entity1_id'] as String).$1,
            'center2_point_id': _centerRadiusPointIds(body['entity2_id'] as String).$1,
            'shared_point_id': body['shared_point_id'],
          };
          break;
        case 'equal_radius':
          final radius1 = _centerRadiusPointIds(body['entity1_id'] as String);
          final entity2Id = body['entity2_id'] as String;
          final radius2PointId = body['radius2_point_id'] as String? ?? _centerRadiusPointIds(entity2Id).$2;
          constraint = {
            'id': id,
            'type': 'equal_radius',
            'center1_point_id': radius1.$1,
            'radius1_point_id': radius1.$2,
            'center2_point_id': _centerRadiusPointIds(entity2Id).$1,
            'radius2_point_id': radius2PointId,
          };
          break;
        case 'equal_radius_points':
          // Mirrors the real backend's Sketch.add_equal_radius_constraint_
          // from_points - the Polygon tool's own raw-Point equal-radius
          // ties, reporting back as a plain 'equal_radius' type same as the
          // entity-based case above (the two creation paths produce the
          // same EqualRadiusConstraint shape server-side).
          constraint = {
            'id': id,
            'type': 'equal_radius',
            'center1_point_id': body['center1_point_id'],
            'radius1_point_id': body['radius1_point_id'],
            'center2_point_id': body['center2_point_id'],
            'radius2_point_id': body['radius2_point_id'],
          };
          break;
        case 'point_on_line':
          constraint = {
            'id': id,
            'type': 'point_on_line',
            'point_id': body['point_id'],
            'line_id': body['line_id'],
          };
          break;
        case 'point_on_circle':
          final centerRadius = _centerRadiusPointIds(body['circle_or_arc_id'] as String);
          constraint = {
            'id': id,
            'type': 'point_on_circle',
            'point_id': body['point_id'],
            'circle_or_arc_id': body['circle_or_arc_id'],
            'center_point_id': centerRadius.$1,
            'radius_point_id': centerRadius.$2,
          };
          break;
        case 'fixed':
          // Mirrors the real backend's Sketch.add_fixed_constraint: resolves
          // entity_id to every Point it references (a bare Point id resolves
          // to itself; Line/Circle resolve to their own defining Points -
          // Arc/Ellipse/etc. aren't needed by any test using this fake yet,
          // so aren't modeled here), then marks each one locked the same way
          // this fake's convert-body-edge routes already do above.
          final entityId = body['entity_id'] as String;
          final List<String> fixedPointIds;
          if (points.containsKey(entityId)) {
            fixedPointIds = [entityId];
          } else if (lines.containsKey(entityId)) {
            final line = lines[entityId]!;
            fixedPointIds = [line['start_point_id'] as String, line['end_point_id'] as String];
          } else if (circles.containsKey(entityId)) {
            final circle = circles[entityId]!;
            fixedPointIds = [
              circle['center_point_id'] as String,
              circle['radius_point_id'] as String,
              ...(circle['cardinal_point_ids'] as List).cast<String>(),
            ];
          } else {
            fixedPointIds = const [];
          }
          for (final pointId in fixedPointIds) {
            points[pointId]?['is_locked'] = true;
          }
          constraint = {
            'id': id,
            'type': 'fixed',
            'point_ids': fixedPointIds,
          };
          break;
        case 'line_circle_distance':
          final line = lines[body['line_id']];
          final circle = circles[body['circle_or_arc_id']];
          final arc = arcs[body['circle_or_arc_id']];
          if (line == null || (circle == null && arc == null)) return http.Response('not found', 404);
          constraint = {
            'id': id,
            'type': 'line_circle_distance',
            'line_id': body['line_id'],
            'line_start_id': line['start_point_id'],
            'line_end_id': line['end_point_id'],
            'circle_or_arc_id': body['circle_or_arc_id'],
            'center_point_id': (circle ?? arc)!['center_point_id'],
            'radius_point_id': circle != null ? circle['radius_point_id'] : arc!['start_point_id'],
            'distance': (body['distance'] as num).toDouble(),
            'side': body['side'] ?? 'min',
          };
          break;
        case 'circle_distance':
          (String, String)? curve(Object? id) {
            final circle = circles[id];
            if (circle != null) return (circle['center_point_id'] as String, circle['radius_point_id'] as String);
            final arc = arcs[id];
            if (arc != null) return (arc['center_point_id'] as String, arc['start_point_id'] as String);
            return null;
          }
          final one = curve(body['entity1_id']), two = curve(body['entity2_id']);
          if (one == null || two == null) return http.Response('not found', 404);
          constraint = {
            'id': id,
            'type': 'circle_distance',
            'entity1_id': body['entity1_id'],
            'center1_point_id': one.$1,
            'radius1_point_id': one.$2,
            'entity2_id': body['entity2_id'],
            'center2_point_id': two.$1,
            'radius2_point_id': two.$2,
            'distance': (body['distance'] as num).toDouble(),
            'side': body['side'] ?? 'min',
          };
          break;
        case 'point_circle_distance':
          final curveId = body['circle_or_arc_id'];
          final circle = circles[curveId];
          final arc = arcs[curveId];
          if (circle == null && arc == null) return http.Response('not found', 404);
          constraint = {
            'id': id,
            'type': 'point_circle_distance',
            'point_id': body['point_id'],
            'circle_or_arc_id': curveId,
            'center_point_id': (circle ?? arc)!['center_point_id'],
            'radius_point_id': circle != null ? circle['radius_point_id'] : arc!['start_point_id'],
            'distance': (body['distance'] as num).toDouble(),
            'side': body['side'] ?? 'min',
          };
          break;
        case 'point_angle':
          constraint = {
            'id': id,
            'type': 'point_angle',
            'vertex_point_id': body['vertex_point_id'],
            'point1_id': body['point1_id'],
            'point2_id': body['point2_id'],
            'angle_degrees': (body['angle_degrees'] as num).toDouble(),
            if (body['quadrant'] != null) 'quadrant': body['quadrant'],
          };
          break;
        case 'horizontal_angle':
          final line = lines[body['line_id']];
          if (line == null) return http.Response('not found', 404);
          constraint = {
            'id': id,
            'type': 'horizontal_angle',
            'line_id': body['line_id'],
            'line_start_id': line['start_point_id'],
            'line_end_id': line['end_point_id'],
            'angle_degrees': (body['angle_degrees'] as num).toDouble(),
            if (body['quadrant'] != null) 'quadrant': body['quadrant'],
          };
          break;
        case 'arc_length':
          // Bug report 2026-11-18 part D: echoes the body with the Arc's own Point ids, as the backend's response carries them.
          final arc = arcs[body['arc_id']];
          if (arc == null) return http.Response('not found', 404);
          constraint = {
            'id': id,
            'type': 'arc_length',
            'arc_id': body['arc_id'],
            'center_point_id': arc['center_point_id'],
            'start_point_id': arc['start_point_id'],
            'end_point_id': arc['end_point_id'],
            'length': (body['length'] as num).toDouble(),
          };
          break;
        default:
          constraint = {
            'id': id,
            'point_a_id': body['point_a_id'],
            'point_b_id': body['point_b_id'],
            'distance': (body['distance'] as num).toDouble(),
            'orientation': body['orientation'] as String? ?? 'linear',
            'provisional': body['provisional'] as bool? ?? false,
          };
      }
      constraints[id] = constraint;
      return _json(constraint, 201);
    }
    if (constraintsCollectionMatch && request.method == 'GET') {
      return _jsonList(constraints.values.toList(), 200);
    }

    final solveMatch = RegExp(r'^/sketch/sketches/[^/]+/solve$').hasMatch(path);
    if (solveMatch && request.method == 'POST') {
      _applyPointUpdates(body);
      return _json(_solveResultBody(body), 200);
    }

    // Phase 0 round-trip reduction: bundles the same solve result with the
    // current Points/Constraints/profile, mirroring the real backend's
    // POST .../solve-and-refresh (SketchStateResponse).
    final solveAndRefreshMatch = RegExp(r'^/sketch/sketches/[^/]+/solve-and-refresh$').hasMatch(path);
    if (solveAndRefreshMatch && request.method == 'POST') {
      _applyPointUpdates(body);
      return _json({
        'solve': _solveResultBody(body),
        'points': points.values.toList(),
        'constraints': constraints.values.toList(),
        'profile': _profileBody(),
        'reference_dimensions': _referenceDimensionBodies(),
      }, 200);
    }

    // DIDSA-VR plan, phase 3: the reference (driven) dimensions. The value is a point-to-point distance (the only shape these tests make) or 0.
    final referenceDimensionsMatch = RegExp(r'^/sketch/sketches/[^/]+/reference-dimensions$').hasMatch(path);
    if (referenceDimensionsMatch && request.method == 'GET') return _jsonList(_referenceDimensionBodies(), 200);
    if (referenceDimensionsMatch && request.method == 'POST') {
      final refs = [for (final r in body['refs'] as List<dynamic>) {'type': r['type'], 'id': r['id']}];
      final existing = referenceDimensions.values.where((d) => d['kind'] == body['kind'] && jsonEncode(d['refs']) == jsonEncode(refs));
      if (existing.isNotEmpty) return _json(existing.first, 201);
      final id = _newId('refdim');
      referenceDimensions[id] = {'id': id, 'kind': body['kind'], 'refs': refs};
      return _json(_referenceDimensionBodies().firstWhere((d) => d['id'] == id), 201);
    }
    final referenceDimensionMatch = RegExp(r'^/sketch/sketches/[^/]+/reference-dimensions/([^/]+)$').firstMatch(path);
    if (referenceDimensionMatch != null && request.method == 'DELETE') {
      referenceDimensions.remove(referenceDimensionMatch.group(1));
      return http.Response('', 204);
    }

    final profileMatch = RegExp(r'^/sketch/sketches/[^/]+/profile$').hasMatch(path);
    if (profileMatch && request.method == 'GET') {
      return _json(_profileBody(), 200);
    }

    // Sketcher-roadmap Phase 7 (2D Pattern/Mirror). [SketchController.
    // adoptSketch] now fetches both of these unconditionally for every
    // Sketch (see `_loadExistingContent`), so these routes must exist for
    // every existing test that adopts a Sketch, not just Phase-7-specific
    // ones - an unmatched route here would 404 and surface as a spurious
    // [SketchController.errorMessage] on every one of them.
    final patternInstancesCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/pattern-instances$').hasMatch(path);
    if (patternInstancesCollectionMatch && request.method == 'POST') {
      final id = _newId('pattern-instance');
      final instance = {
        'id': id,
        'source_entity_ids': body['source_entity_ids'],
        'direction_1': body['direction_1'],
        'count_1': body['count_1'],
        'spacing_1': body['spacing_1'],
        'reverse_1': body['reverse_1'] as bool? ?? false,
        'direction_2': body['direction_2'],
        'count_2': body['count_2'] ?? 1,
        'spacing_2': body['spacing_2'] ?? 0.0,
        'reverse_2': body['reverse_2'] as bool? ?? false,
      };
      patternInstances[id] = instance;
      return _json(instance, 201);
    }
    if (patternInstancesCollectionMatch && request.method == 'GET') {
      return _jsonList(patternInstances.values.toList(), 200);
    }
    final patternInstanceItemMatch = RegExp(r'^/sketch/sketches/[^/]+/pattern-instances/(.+)$').firstMatch(path);
    if (patternInstanceItemMatch != null && request.method == 'PATCH') {
      final instance = patternInstances[patternInstanceItemMatch.group(1)];
      if (instance == null) return http.Response('not found', 404);
      if (body.containsKey('source_entity_ids')) instance['source_entity_ids'] = body['source_entity_ids'];
      if (body.containsKey('direction_1')) instance['direction_1'] = body['direction_1'];
      if (body.containsKey('count_1')) instance['count_1'] = body['count_1'];
      if (body.containsKey('spacing_1')) instance['spacing_1'] = body['spacing_1'];
      if (body.containsKey('reverse_1')) instance['reverse_1'] = body['reverse_1'];
      if (body.containsKey('direction_2')) instance['direction_2'] = body['direction_2'];
      if (body['clear_direction_2'] == true) instance['direction_2'] = null;
      if (body.containsKey('count_2')) instance['count_2'] = body['count_2'];
      if (body.containsKey('spacing_2')) instance['spacing_2'] = body['spacing_2'];
      if (body.containsKey('reverse_2')) instance['reverse_2'] = body['reverse_2'];
      return _json(instance, 200);
    }
    if (patternInstanceItemMatch != null && request.method == 'DELETE') {
      patternInstances.remove(patternInstanceItemMatch.group(1));
      return _json({'id': patternInstanceItemMatch.group(1)}, 200);
    }
    if (patternInstanceItemMatch != null && request.method == 'GET') {
      final instance = patternInstances[patternInstanceItemMatch.group(1)];
      if (instance == null) return http.Response('not found', 404);
      return _json(instance, 200);
    }

    final mirrorInstancesCollectionMatch = RegExp(r'^/sketch/sketches/[^/]+/mirror-instances$').hasMatch(path);
    if (mirrorInstancesCollectionMatch && request.method == 'POST') {
      final id = _newId('mirror-instance');
      final instance = {
        'id': id,
        'source_entity_ids': body['source_entity_ids'],
        'mirror_line_id': body['mirror_line_id'],
      };
      mirrorInstances[id] = instance;
      return _json(instance, 201);
    }
    if (mirrorInstancesCollectionMatch && request.method == 'GET') {
      return _jsonList(mirrorInstances.values.toList(), 200);
    }
    final mirrorInstanceItemMatch = RegExp(r'^/sketch/sketches/[^/]+/mirror-instances/(.+)$').firstMatch(path);
    if (mirrorInstanceItemMatch != null && request.method == 'PATCH') {
      final instance = mirrorInstances[mirrorInstanceItemMatch.group(1)];
      if (instance == null) return http.Response('not found', 404);
      if (body.containsKey('source_entity_ids')) instance['source_entity_ids'] = body['source_entity_ids'];
      if (body.containsKey('mirror_line_id')) instance['mirror_line_id'] = body['mirror_line_id'];
      return _json(instance, 200);
    }
    if (mirrorInstanceItemMatch != null && request.method == 'DELETE') {
      mirrorInstances.remove(mirrorInstanceItemMatch.group(1));
      return _json({'id': mirrorInstanceItemMatch.group(1)}, 200);
    }
    if (mirrorInstanceItemMatch != null && request.method == 'GET') {
      final instance = mirrorInstances[mirrorInstanceItemMatch.group(1)];
      if (instance == null) return http.Response('not found', 404);
      return _json(instance, 200);
    }

    return http.Response('not found: $path', 404);
  }

  /// A minimal stand-in for the backend's real profile-detection algorithm:
  /// good enough to flip between a single simple closed loop (every
  /// involved Point has degree 2, and the line count matches the point
  /// count) and "not a loop" for these tests, without reimplementing the
  /// server's general multi-loop/branch-point logic.
  Map<String, dynamic> _profileBody() {
    final degree = <String, int>{};
    final adjacency = <String, List<String>>{};
    for (final line in lines.values) {
      final a = line['start_point_id'] as String;
      final b = line['end_point_id'] as String;
      degree[a] = (degree[a] ?? 0) + 1;
      degree[b] = (degree[b] ?? 0) + 1;
      adjacency.putIfAbsent(a, () => []).add(b);
      adjacency.putIfAbsent(b, () => []).add(a);
    }
    final involved = degree.keys.toList();
    final branchPointIds = degree.entries.where((e) => e.value > 2).map((e) => e.key).toList();
    if (branchPointIds.isNotEmpty) {
      // Mirrors the real backend's BRANCH status: a Point used by 3+ Lines
      // (a T-junction) excludes the whole component from loop tracing -
      // needed to test SketchController.profileBranchPointIds /
      // SketchCanvas._paintProfileBranchPoints.
      return {
        'status': 'branch',
        'detail': '${branchPointIds.length} point(s) are used by more than two entities.',
        'profile': null,
        'branch_point_ids': branchPointIds,
        'loops': <Map<String, dynamic>>[],
      };
    }
    final isClosedLoop = involved.length >= 3 &&
        degree.values.every((d) => d == 2) &&
        lines.length == involved.length;
    if (!isClosedLoop) {
      // Mirrors the real backend's app.sketch.profile._circle_profile: a
      // standalone Circle (no Lines at all) is its own closed profile,
      // reported as exactly 2 Points (center, radius point) rather than an
      // ordered polygon boundary - needed to test the fix for the client
      // silently never filling a Circle profile's area (see
      // SketchController._refreshProfile / SketchCanvas._addLoopBoundary).
      if (lines.isEmpty && circles.length == 1) {
        final circle = circles.values.first;
        return {
          'status': 'closed_loop',
          'detail': 'ok',
          'profile': {
            'point_ids': [circle['center_point_id'], circle['radius_point_id']],
            'line_ids': [circle['id']],
          },
          'branch_point_ids': <String>[],
          'loops': <Map<String, dynamic>>[],
        };
      }
      return {
        'status': 'open',
        'detail': 'not a closed loop',
        'profile': null,
        'branch_point_ids': <String>[],
        'loops': <Map<String, dynamic>>[],
      };
    }
    final ordered = <String>[involved.first];
    String prev = involved.first;
    String curr = adjacency[involved.first]!.first;
    while (curr != involved.first) {
      ordered.add(curr);
      final neighbors = adjacency[curr]!;
      final next = neighbors[0] == prev ? neighbors[1] : neighbors[0];
      prev = curr;
      curr = next;
    }
    return {
      'status': 'closed_loop',
      'detail': 'ok',
      'profile': {'point_ids': ordered, 'line_ids': lines.keys.toList()},
      'branch_point_ids': <String>[],
      'loops': <Map<String, dynamic>>[],
    };
  }

  /// Phase 3 bug-fix round: lets a test simulate a non-convergent solve
  /// (`converged: false`) and py-slvs's own list of implicated Constraint
  /// ids, same pattern as [dof] above.
  bool converged = true;
  List<String> solverReportedFailedConstraintIds = [];

  /// When 0 or more, this many solves converge and every later one does not (a trial that only fails after the first answer).
  int convergeFirst = -1;

  /// What a solve that does not converge puts in `detail`: the real backend's developer text (`solver.py`), which the flat app must not show.
  String solveDetail = 'Solve did not fully converge. blamed_constraint_ids names the most-recently-added constraint by convention only (result code 1)';

  /// The body of every `.../solve` and `.../solve-and-refresh` request so far (empty map when it had none): lets a test see
  /// that the mid-drag solve sent `freedom: false`.
  final List<Map<String, dynamic>> solveRequestBodies = [];

  Map<String, dynamic> _solveResultBody([Map<String, dynamic> request = const {}]) {
    solveRequestBodies.add(request);
    // A solve that opts out (`freedom: false`) carries no freedom answer, like the real backend.
    final withFreedom = request['freedom'] != false;
    if (convergeFirst > 0) {
      convergeFirst--;
      return _solveBody(true, withFreedom);
    }
    return _solveBody(convergeFirst == 0 ? false : converged, withFreedom);
  }

  /// The freedom answer every solve carries: `free_point_ids` (null leaves the key out, like an older backend, or a solve that
  /// opted out with `freedom: false`) and `dof_is_lower_bound`. A test that wants a Point pinned sets [freePointIds] to every
  /// Point of the sketch that may move; the Points the response lists are the ones the controller then knows.
  List<String>? freePointIds;
  bool dofIsLowerBound = false;

  /// The freedom analysis's answer as the real backend would give it, computed on demand: every Point of the fake sketch
  /// except [pinned] is free (set this to evaluate at solve time instead of fixing a list).
  Set<String>? pinned;

  Map<String, dynamic> _solveBody(bool converged, [bool withFreedom = true]) => {
        'converged': converged,
        'dof': dof,
        'dof_is_lower_bound': dofIsLowerBound,
        if (withFreedom && pinned != null)
          'free_point_ids': [for (final id in points.keys) if (!pinned!.contains(id)) id]
        else if (withFreedom && freePointIds != null)
          'free_point_ids': freePointIds,
        'result_code': converged ? 0 : 1,
        'blamed_constraint_ids': [],
        'solver_reported_failed_constraint_ids': solverReportedFailedConstraintIds,
        'detail': converged ? 'ok' : solveDetail,
      };

  http.Response _json(Map<String, dynamic> body, int statusCode) =>
      http.Response(jsonEncode(body), statusCode);

  http.Response _jsonList(List<Map<String, dynamic>> body, int statusCode) =>
      http.Response(jsonEncode(body), statusCode);
}

void main() {
  late _FakeBackend backend;
  late SketchController controller;

  setUp(() async {
    backend = _FakeBackend();
    final mockClient = MockClient((request) async => backend.handle(request));
    controller = SketchController(api: SketchApiClient(httpClient: mockClient));
    await controller.ensureSketch();
  });

  // --- Part 4a-4c of docs/bug-report-2026-12-03-sketch-dof-plan.md: the backend refuses a redundant constraint or dimension -----------------

  group('a constraint or dimension the backend refuses as already implied (422 redundant_constraint)', () {
    List<Map<String, dynamic>> backendConstraintsOfType(String type) => [
          for (final c in backend.constraints.values)
            if ((c['type'] ?? 'distance') == type) c, // the fake keeps a distance's body as sent, with no type
        ];

    Future<void> twoParallelLinesPickedForDimension() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      await controller.handleCanvasTap(0, 5);
      await controller.handleCanvasTap(10, 5);
      controller.finishChain();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 0.1);
      await controller.handleCanvasTap(8, 5.1);
    }

    test('4b: a refused inferred Horizontal is dropped silently and the line stays', () async {
      backend.redundantKind = (body) => body['type'] == 'horizontal' ? 'relation' : null;
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(5, 5); // away from the origin: no snap constraint
      await controller.handleCanvasTap(15, 5.3); // the line tool infers Horizontal here

      expect(controller.errorMessage, isNull);
      expect(backendConstraintsOfType('horizontal'), isEmpty);
      expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), isEmpty);
      expect(controller.lines, hasLength(1));
      expect(backend.requestLog.where((r) => r.startsWith('POST') && r.endsWith('/constraints')), hasLength(1)); // it was asked for
    });

    test('4c: the line-to-line distance keeps its dimension and makes no Parallel when the Parallel is refused', () async {
      await twoParallelLinesPickedForDimension();
      backend.redundantKind = (body) => body['type'] == 'parallel' ? 'relation' : null;

      await controller.confirmGhostValue('lineDistance', 7.0);

      expect(controller.errorMessage, isNull);
      expect(controller.ghosts, isEmpty);
      expect(backendConstraintsOfType('line_distance'), hasLength(1));
      expect(backendConstraintsOfType('parallel'), isEmpty);
      // One undo takes the dimension out: there is no Parallel entry on the stack.
      await controller.undo();
      expect(backendConstraintsOfType('line_distance'), isEmpty);
    });

    test('4c: the companion Parallel is still made when it is not refused', () async {
      await twoParallelLinesPickedForDimension();
      await controller.confirmGhostValue('lineDistance', 7.0);
      expect(backendConstraintsOfType('line_distance'), hasLength(1));
      expect(backendConstraintsOfType('parallel'), hasLength(1));
    });

    test('a refused dimension cancels the ghost, keeps the pick, adds nothing and says why', () async {
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 4);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 4);
      backend.redundantKind = (body) => body.containsKey('distance') ? 'dimension' : null;
      controller.tapGhost('linear');
      expect(controller.activeGhostKey, 'linear');

      await controller.confirmGhostValue('linear', 5.0);

      expect(controller.errorMessage, 'Already defined by other dimensions or relations');
      expect(controller.ghosts, isEmpty);
      expect(controller.activeGhostKey, isNull);
      expect(controller.dimensionSelection, hasLength(2));
      expect(backendConstraintsOfType('distance'), isEmpty);
    });

    test('a refused horizontal dimension puts back the linear one it would have replaced', () async {
      backend.numbering = true;
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 4);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 4);
      await controller.confirmGhostValue('linear', 5.0);
      final linearNumber = backend._numbers[backendConstraintsOfType('distance').single['id']];
      expect(linearNumber, isNotNull);
      // Anything made without a number is refused: putting the linear one back must carry its number (so it is not checked, and keeps its name).
      backend.redundantKind = (body) => body.containsKey('distance') ? 'dimension' : null;

      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 4);
      await controller.confirmGhostValue('h', 3.0);

      expect(controller.errorMessage, 'Already defined by other dimensions or relations');
      final distances = backendConstraintsOfType('distance');
      expect(distances, hasLength(1));
      expect(distances.single['orientation'], 'linear');
      expect(distances.single['distance'], 5.0);
      expect(backend._numbers[distances.single['id']], linearNumber);
      // The local copy follows: the re-made one (a new id) is there, the deleted one is not.
      expect(controller.constraints.values.whereType<DistanceConstraintDto>().map((c) => c.id), [distances.single['id']]);
    });

    test('a refused relation from the flyout says "Already implied", adds nothing and keeps the selection', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 5);
      controller.finishChain();
      controller.exitToSelectMode();
      await controller.handleCanvasTap(4, 4);
      backend.redundantKind = (body) => body['type'] == 'horizontal' ? 'relation' : null;

      await controller.applyConstraintOption(ConstraintOptionType.horizontal);

      expect(controller.errorMessage, 'Already implied');
      expect(backendConstraintsOfType('horizontal'), isEmpty);
      expect(controller.selectionSet, hasLength(1));
      expect(controller.canUndo, isTrue); // the line's own entry, nothing for the refused constraint
      await controller.undo();
      expect(controller.lines, isEmpty);
    });

    Future<void> linearThenHorizontalOnTwoPoints() async {
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 4);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 4);
      await controller.confirmGhostValue('linear', 5.0);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 4);
    }

    test('a refused horizontal dimension whose linear one has no known number: the re-make is refused too, the refusal still shows', () async {
      await linearThenHorizontalOnTwoPoints(); // numbering off: the client knows no numbers
      backend.redundantKind = (body) => body.containsKey('distance') ? 'dimension' : null;

      await controller.confirmGhostValue('h', 3.0);

      expect(controller.errorMessage, 'Already defined by other dimensions or relations');
      expect(controller.ghosts, isEmpty);
      expect(backendConstraintsOfType('distance'), isEmpty); // the sketch implies the linear one: not put back
    });

    test('a horizontal dimension that fails for another reason also puts back the linear one it replaced', () async {
      await linearThenHorizontalOnTwoPoints();
      backend.failCreate = (body) => body['orientation'] == 'horizontal';

      await controller.confirmGhostValue('h', 3.0);

      expect(controller.errorMessage, isNotNull);
      final distances = backendConstraintsOfType('distance');
      expect(distances, hasLength(1));
      expect(distances.single['orientation'], 'linear');
    });

    Future<void> threeLinesSelected() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      await controller.handleCanvasTap(0, 5);
      await controller.handleCanvasTap(0, 8);
      controller.finishChain();
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(27, 31);
      controller.finishChain();
      controller.exitToSelectMode();
      await controller.handleCanvasTap(8, 0.1);
      await controller.handleCanvasTap(0.15, 7.1);
      await controller.handleCanvasTap(24.5, 27.1);
      expect(controller.selectionSet, hasLength(3));
    }

    test('several lines made equal at once: a pair the others already imply is skipped, the rest are kept', () async {
      await threeLinesSelected();
      var made = 0;
      backend.redundantKind = (body) => body['type'] == 'equal_length' && ++made == 2 ? 'relation' : null;

      await controller.addEqualLengthConstraint();

      expect(controller.errorMessage, isNull);
      expect(backendConstraintsOfType('equal_length'), hasLength(1));
      await controller.undo();
      expect(backendConstraintsOfType('equal_length'), isEmpty);
    });

    test('several lines made equal at once: when every pair is refused, nothing is made and it says why', () async {
      await threeLinesSelected();
      backend.redundantKind = (body) => body['type'] == 'equal_length' ? 'relation' : null;

      await controller.addEqualLengthConstraint();

      expect(controller.errorMessage, 'Already implied');
      expect(backendConstraintsOfType('equal_length'), isEmpty);
      expect(controller.selectionSet, hasLength(3));
    });

    test('Fix on two points: one the first Fix already determines is skipped, the first is kept', () async {
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(5, 5);
      await controller.handleCanvasTap(15, 5);
      controller.exitToSelectMode();
      await controller.handleCanvasTap(5, 5);
      await controller.handleCanvasTap(15, 5);
      expect(controller.selectionSet, hasLength(2));
      var made = 0;
      backend.redundantKind = (body) => body['type'] == 'fixed' && ++made == 2 ? 'relation' : null;

      await controller.fixSelected();

      expect(controller.errorMessage, isNull);
      expect(backendConstraintsOfType('fixed'), hasLength(1));
    });

    test('undoing Unfix re-makes each Fix with its number, so none is refused as implied', () async {
      backend.numbering = true;
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      controller.exitToSelectMode();
      await controller.handleCanvasTap(8, 0.1);
      await controller.fixSelected();
      final fixedNumber = backend._numbers[backendConstraintsOfType('fixed').single['id']];
      await controller.handleCanvasTap(8, 0.1);
      await controller.unfixSelected();
      expect(backendConstraintsOfType('fixed'), isEmpty);
      backend.redundantKind = (body) => body['type'] == 'fixed' ? 'relation' : null; // anything made without a number

      await controller.undo();

      expect(controller.errorMessage, isNull);
      final remade = backendConstraintsOfType('fixed');
      expect(remade, hasLength(2)); // one per Point (see unfixSelected)
      expect(remade.map((c) => backend._numbers[c['id']]), contains(fixedNumber));
    });
  });

  group('a drag starts where the pointer was pressed (F3)', () {
    // A mouse in the Orbit View never moves the controller's cursor while selecting, so the cursor model can be anywhere.
    Future<(String, String, String)> drawLine() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(10, 10);
      await controller.handleCanvasTap(30, 10);
      controller.exitToSelectMode();
      final line = controller.lines.values.first;
      return (line.id, line.startPointId, line.endPointId);
    }

    test('a point grabbed with the cursor far away moves by the pointer travel only', () async {
      final (_, startId, _) = await drawLine();
      controller.moveCursorToSketchPoint(-500, 700);
      final before = controller.points[startId]!;
      expect(controller.beginPointDrag(startId, originX: before.x, originY: before.y), isTrue);
      await controller.updatePointDrag(before.x + 1, before.y);
      final after = controller.points[startId]!;
      expect(after.x - before.x, closeTo(1, 1e-9));
      expect(after.y - before.y, closeTo(0, 1e-9));
    });

    test('a line grabbed with the cursor far away moves both ends by the pointer travel only', () async {
      final (lineId, startId, endId) = await drawLine();
      controller.moveCursorToSketchPoint(-500, 700);
      final s0 = controller.points[startId]!;
      final e0 = controller.points[endId]!;
      final px = (s0.x + e0.x) / 2, py = (s0.y + e0.y) / 2;
      expect(controller.beginLineDrag(lineId, originX: px, originY: py), isTrue);
      await controller.updateLineDrag(px + 1, py);
      expect(controller.points[startId]!.x - s0.x, closeTo(1, 1e-9));
      expect(controller.points[endId]!.x - e0.x, closeTo(1, 1e-9));
      expect(controller.points[startId]!.y - s0.y, closeTo(0, 1e-9));
    });

    test('a Polygon edge grabbed with the cursor far away (the redirect to its vertex) does not move on a zero-travel update', () async {
      controller.selectDrawTool(SketchTool.polygon);
      controller.setPolygonSides(6);
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(30, 20);
      controller.exitToSelectMode();
      final polygon = controller.polygons.values.single;
      final edge = controller.lines[polygon.lineIds.first]!;
      final vertex = controller.points[edge.startPointId]!;
      controller.moveCursorToSketchPoint(-500, 700);
      expect(controller.beginLineDrag(edge.id, originX: vertex.x, originY: vertex.y), isTrue);
      expect(controller.draggingPointId, edge.startPointId);
      await controller.updatePointDrag(vertex.x, vertex.y);
      final after = controller.points[edge.startPointId]!;
      expect(after.x, closeTo(vertex.x, 1e-6));
      expect(after.y, closeTo(vertex.y, 1e-6));
    });

    test('a Circle centre grabbed with the cursor far away moves by the pointer travel only', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(25, 20);
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;
      final centre = controller.points[circle.centerPointId]!;
      controller.moveCursorToSketchPoint(-500, 700);
      expect(controller.beginPointDrag(circle.centerPointId, originX: centre.x, originY: centre.y), isTrue);
      await controller.updatePointDrag(centre.x + 1, centre.y);
      final after = controller.points[circle.centerPointId]!;
      expect(after.x - centre.x, closeTo(1, 1e-9));
      expect(after.y - centre.y, closeTo(0, 1e-9));
    });

    test('without a press point the drag still starts from the cursor (touch, 2D canvas)', () async {
      final (_, startId, _) = await drawLine();
      final before = controller.points[startId]!;
      controller.moveCursorToSketchPoint(before.x, before.y);
      expect(controller.beginPointDrag(startId), isTrue);
      await controller.updatePointDrag(before.x + 1, before.y);
      expect(controller.points[startId]!.x - before.x, closeTo(1, 1e-9));
    });
  });

  test('first tap in Line mode starts a chain with a single point and no line', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(1, 2);

    // 2, not 1: the Sketch's real origin Point is already present from
    // ensureSketch(), and this tap is far enough from it to create a
    // distinct new Point rather than snapping onto the origin.
    expect(controller.points.length, 2);
    expect(controller.lines.length, 0);
    expect(controller.chainInProgress, isTrue);
    expect(controller.errorMessage, isNull);
  });

  test('second tap creates a line sharing the chain start point and solves', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    final firstPointId = controller.chainFirstPointId;

    await controller.handleCanvasTap(5, 0);

    // Bug fix: the origin, plus a new start Point coincident with it (see
    // SketchController._pointIdAt's own doc comment), plus the end Point.
    expect(controller.points.length, 3);
    expect(controller.lines.length, 1);
    expect(controller.lines.values.first.startPointId, firstPointId);
    expect(controller.currentChainStartPointId, isNot(firstPointId));
    expect(controller.errorMessage, isNull);
  });

  test('chain continues from the shared end point for a third segment', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // start point
    await controller.handleCanvasTap(5, 0); // first line
    final secondPointId = controller.currentChainStartPointId;

    await controller.handleCanvasTap(5, 5); // second line

    expect(controller.lines.length, 2);
    final secondLine = controller.lines.values.last;
    expect(secondLine.startPointId, secondPointId);
    // Bug fix: the origin, plus a new start Point coincident with it (see
    // SketchController._pointIdAt's own doc comment), plus the other two.
    expect(controller.points.length, 4);
  });

  test('tapping back near the chain start closes the loop using its real point id', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    final startId = controller.chainFirstPointId;

    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(5, 5);

    // Hover back close to the start point - within snapRadius.
    controller.cursorX = 0.1;
    controller.cursorY = 0.1;
    expect(controller.isHoveringChainStart, isTrue);

    await controller.handleCanvasTap(0.1, 0.1);

    expect(controller.lines.length, 3);
    expect(controller.lines.values.last.endPointId, startId);
    expect(controller.chainInProgress, isFalse);
    // Bug fix: the origin, plus a new start Point coincident with it (see
    // SketchController._pointIdAt's own doc comment), plus the other two -
    // the closing tap itself still creates no *additional* Point (it
    // reuses [startId] directly via [_chainFirstPointId], bypassing
    // [_pointIdAt] entirely).
    expect(controller.points.length, 4);
  });

  test('finishChain ends the chain without closing a loop', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    expect(controller.chainInProgress, isTrue);

    controller.finishChain();

    expect(controller.chainInProgress, isFalse);
    // Bug fix: the origin, plus a new start Point coincident with it (see
    // SketchController._pointIdAt's own doc comment).
    expect(controller.points.length, 2);
    expect(controller.lines.length, 0);
  });

  test('selecting a different draw tool abandons an in-progress chain, starting clean', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // starts a line chain
    expect(controller.chainInProgress, isTrue);

    controller.selectDrawTool(SketchTool.circle);

    expect(controller.activeTool, SketchTool.circle);
    expect(controller.chainInProgress, isFalse);
  });

  test('first tap in circle tool places only a center point, no circle yet', () async {
    controller.selectDrawTool(SketchTool.circle);

    await controller.handleCanvasTap(3, 4);

    // 2, not 1: the origin Point already exists, and (3, 4) is outside its
    // snap radius, so this places a genuinely new center Point.
    expect(controller.points.length, 2);
    expect(controller.circles.length, 0);
    expect(controller.circleInProgress, isTrue);
    expect(controller.errorMessage, isNull);
  });

  test('second tap in circle tool creates the circle, solves, and ends the in-progress circle', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    final centerId = controller.circleCenterPointId;

    await controller.handleCanvasTap(5, 0);

    // Bug fix: the origin, plus a new centre Point coincident with it (see
    // SketchController._pointIdAt's own doc comment - no longer shared
    // directly with the origin's own id), plus all four North/East/South/
    // West cardinal Points (see Sketch._add_cardinal_points).
    expect(controller.points.length, 6);
    expect(controller.circles.length, 1);
    final circle = controller.circles.values.first;
    expect(circle.centerPointId, centerId);
    expect(circle.radiusPointId, isNot(centerId));
    expect(controller.circleInProgress, isFalse);
    expect(controller.errorMessage, isNull);
  });

  test(
      'feedback round: a freshly-drawn circle\'s auto-created radius dimension starts hidden, '
      'and only becomes visible once the user explicitly confirms it via the ghost flow', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);

    final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    expect(radiusConstraint.provisional, isTrue);

    controller.enterDimensionMode();
    // On the boundary but off every cardinal axis (see
    // Sketch._add_cardinal_points).
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));
    await controller.confirmGhostValue('radius', 5.0);

    final confirmed = controller.constraints[radiusConstraint.id] as DistanceConstraintDto;
    expect(confirmed.provisional, isFalse);
  });

  test('a third tap after a completed circle starts a fresh circle', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    expect(controller.circles.length, 1);

    await controller.handleCanvasTap(20, 20);

    expect(controller.circleInProgress, isTrue);
    expect(controller.circles.length, 1);
  });

  test('Two Corner rectangle: first tap places only a point, second tap completes the rectangle', () async {
    controller.selectDrawTool(SketchTool.rectangle);
    controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);

    await controller.handleCanvasTap(2, 2);

    expect(controller.rectangleInProgress, isTrue);
    expect(controller.lines.length, 0);
    // 2: the real origin Point plus this first corner.
    expect(controller.points.length, 2);

    await controller.handleCanvasTap(10, 8);

    expect(controller.rectangleInProgress, isFalse);
    // 6: the 4 sides plus B2's 2 construction diagonals.
    expect(controller.lines.length, 6);
    expect(controller.lines.values.where((l) => l.construction).length, 2);
    // 6: origin + the two tapped corners (2,2) and (10,8) + the two
    // computed corners (10,2) and (2,8) + B2's new center Point.
    expect(controller.points.length, 6);
    expect(
      controller.constraints.values.whereType<PerpendicularConstraintDto>().length,
      0,
    );
    expect(
      controller.constraints.values.whereType<HorizontalConstraintDto>().length,
      2,
    );
    expect(
      controller.constraints.values.whereType<VerticalConstraintDto>().length,
      2,
    );
    // Bug-fix round 2: only one, not two - see _buildRectangle's doc
    // comment (a second AtMidpoint on the same centre Point is redundant
    // once H/V hold, and made the whole solve fail to converge).
    expect(
      controller.constraints.values.whereType<AtMidpointConstraintDto>().length,
      1,
    );
    expect(controller.errorMessage, isNull);
  });

  test('a two-corner rectangle\'s new center Point starts at the average of its 4 corners', () async {
    controller.selectDrawTool(SketchTool.rectangle);
    controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);

    await controller.handleCanvasTap(2, 2);
    await controller.handleCanvasTap(10, 8);

    // Corners are (2,2), (10,2), (10,8), (2,8) - average (6, 5). The center
    // Point is created last (after the 4 corners and 2 diagonals), and
    // `points` is insertion-ordered, so it's the final entry.
    final centerPoint = controller.points.values.last;
    expect(centerPoint.x, closeTo(6.0, 1e-9));
    expect(centerPoint.y, closeTo(5.0, 1e-9));
  });

  test('Centre + Corner rectangle: first tap is a virtual centre, second tap mirrors it into 4 corners', () async {
    controller.selectDrawTool(SketchTool.rectangle);
    controller.setRectangleConstructionMethod(RectangleConstructionMethod.centreCorner);

    await controller.handleCanvasTap(5, 5);

    expect(controller.rectangleInProgress, isTrue);
    // The centre tap is virtual - no Point created for it yet.
    expect(controller.points.length, 1);
    expect(controller.lines.length, 0);

    await controller.handleCanvasTap(8, 8);

    expect(controller.rectangleInProgress, isFalse);
    // 6: the 4 sides plus B2's 2 construction diagonals.
    expect(controller.lines.length, 6);
    expect(controller.lines.values.where((l) => l.construction).length, 2);
    // 6: origin + the tapped corner (8,8) + the 3 mirrored corners
    // (2,8), (2,2), (8,2) + B2's new center Point.
    expect(controller.points.length, 6);
    final xs = controller.points.values.map((p) => p.x).toSet();
    final ys = controller.points.values.map((p) => p.y).toSet();
    expect(xs.containsAll([2, 8]), isTrue);
    expect(ys.containsAll([2, 8]), isTrue);
    expect(
      controller.constraints.values.whereType<PerpendicularConstraintDto>().length,
      0,
    );
    expect(
      controller.constraints.values.whereType<HorizontalConstraintDto>().length,
      2,
    );
    expect(
      controller.constraints.values.whereType<VerticalConstraintDto>().length,
      2,
    );
    // Bug-fix round 2: only one, not two - see _buildRectangle's doc
    // comment (a second AtMidpoint on the same centre Point is redundant
    // once H/V hold, and made the whole solve fail to converge).
    expect(
      controller.constraints.values.whereType<AtMidpointConstraintDto>().length,
      1,
    );
    expect(controller.errorMessage, isNull);
  });

  test('3-Point rectangle: builds a non-axis-aligned rectangle from two corners plus a height pick', () async {
    controller.selectDrawTool(SketchTool.rectangle);
    controller.setRectangleConstructionMethod(RectangleConstructionMethod.threePoint);

    await controller.handleCanvasTap(1, 1);
    expect(controller.rectangleInProgress, isTrue);
    expect(controller.rectangleSecondX, isNull);

    await controller.handleCanvasTap(5, 4);
    expect(controller.rectangleSecondX, 5);
    expect(controller.lines.length, 0);

    // A 3-4-5 right triangle's normal off the first side, scaled by 5, so
    // the resulting rectangle's far corners land on clean coordinates.
    await controller.handleCanvasTap(-2, 5);

    expect(controller.rectangleInProgress, isFalse);
    expect(controller.lines.length, 4);
    // 5: origin + the two side-defining taps (1,1)/(5,4) + the two
    // computed far corners (2,8)/(-2,5).
    expect(controller.points.length, 5);
    final coords = controller.points.values.map((p) => (p.x, p.y)).toSet();
    expect(coords.contains((1.0, 1.0)), isTrue);
    expect(coords.contains((5.0, 4.0)), isTrue);
    expect(
      coords.any((c) => (c.$1 - 2.0).abs() < 1e-6 && (c.$2 - 8.0).abs() < 1e-6),
      isTrue,
    );
    expect(
      coords.any((c) => (c.$1 - (-2.0)).abs() < 1e-6 && (c.$2 - 5.0).abs() < 1e-6),
      isTrue,
    );
    expect(
      controller.constraints.values.whereType<PerpendicularConstraintDto>().length,
      3,
    );
    expect(controller.errorMessage, isNull);
  });

  test('3-Point rectangle rejects a degenerate first side (two identical points)', () async {
    controller.selectDrawTool(SketchTool.rectangle);
    controller.setRectangleConstructionMethod(RectangleConstructionMethod.threePoint);

    await controller.handleCanvasTap(1, 1);
    await controller.handleCanvasTap(1, 1);
    await controller.handleCanvasTap(5, 5);

    expect(controller.lines.length, 0);
    expect(controller.errorMessage, isNotNull);
  });

  test('a rectangle corner snaps onto an existing nearby Point instead of duplicating it', () async {
    // Place a real Point at (10, 2) via the point tool first.
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(10, 2);
    final preplacedId = controller.points.keys.last;
    expect(controller.points.length, 2); // origin + this Point

    controller.selectDrawTool(SketchTool.rectangle);
    controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);

    await controller.handleCanvasTap(2, 2);
    await controller.handleCanvasTap(10, 8);

    // The computed corner at (10, 2) should reuse the pre-placed Point
    // rather than creating a new one (6: origin + the reused Point + the
    // two tapped corners + the other computed corner + B2's center Point).
    expect(controller.points.length, 6);
    expect(controller.points.containsKey(preplacedId), isTrue);
    final reused = controller.points[preplacedId]!;
    expect(reused.x, 10);
    expect(reused.y, 2);
    final cornerLines = controller.lines.values
        .where((l) => l.startPointId == preplacedId || l.endPointId == preplacedId)
        .toList();
    // The reused corner's own 2 sides, plus the 1 construction diagonal
    // (B2) that runs through it (the other diagonal connects the opposite
    // corner pair).
    expect(cornerLines.length, 3);
  });

  group('Rectangle closed-form drag (parity follow-up: extends the same solver-free drag pattern '
      'already shipped for Polygon/Slot/Circle/Arc/Ellipse to the newly-promoted Rectangle entity - '
      'unlike those, a Rectangle has no provisional-radius collapse risk (its H/V constraints are '
      'always real, never provisional), but the same "drag a corner and let a formula place the rest" '
      'approach still eliminates the solver from the hot drag path entirely)', () {
    test('dragging the centre translates every corner by the same delta, with zero solver/network '
        'calls', () async {
      controller.selectDrawTool(SketchTool.rectangle);
      controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(10, 8);
      controller.exitToSelectMode();
      final rectangle = controller.rectangles.values.single;
      final cornersBefore = [for (final id in rectangle.cornerPointIds) controller.points[id]!];

      backend.requestLog.clear();
      final centerId = rectangle.centerPointId!;
      final center0 = controller.points[centerId]!;
      controller.cursorX = center0.x;
      controller.cursorY = center0.y;
      expect(controller.beginPointDrag(centerId), isTrue);
      await controller.updatePointDrag(center0.x + 5, center0.y + 5);

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse,
          reason: 'the closed-form path never needs to solve anything');
      for (var i = 0; i < 4; i++) {
        final after = controller.points[rectangle.cornerPointIds[i]]!;
        expect(after.x, closeTo(cornersBefore[i].x + 5, 1e-9));
        expect(after.y, closeTo(cornersBefore[i].y + 5, 1e-9));
      }
    });

    test('dragging a corner keeps the opposite corner fixed and recomputes the other two to stay '
        'axis-aligned - the exact formula the Rectangle\'s own Horizontal/Vertical constraint chain '
        'enforces, evaluated directly instead of via a solve', () async {
      controller.selectDrawTool(SketchTool.rectangle);
      controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(10, 8);
      controller.exitToSelectMode();
      final rectangle = controller.rectangles.values.single;
      // Corners are (2,2), (10,2), (10,8), (2,8) in that cycle order - see
      // the "Two Corner rectangle" test above. Corner 0 is dragged below;
      // corner 2 (opposite) is its fixed anchor.
      final corner0Id = rectangle.cornerPointIds[0];
      final corner1Id = rectangle.cornerPointIds[1];
      final corner2Id = rectangle.cornerPointIds[2];
      final corner3Id = rectangle.cornerPointIds[3];
      expect(controller.points[corner0Id]!.x, closeTo(2, 1e-9));
      expect(controller.points[corner0Id]!.y, closeTo(2, 1e-9));
      expect(controller.points[corner2Id]!.x, closeTo(10, 1e-9));
      expect(controller.points[corner2Id]!.y, closeTo(8, 1e-9));

      backend.requestLog.clear();
      controller.cursorX = 2;
      controller.cursorY = 2;
      expect(controller.beginPointDrag(corner0Id), isTrue);
      await controller.updatePointDrag(0, 0);

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
      expect(controller.points[corner0Id]!.x, closeTo(0, 1e-9));
      expect(controller.points[corner0Id]!.y, closeTo(0, 1e-9));
      // Opposite corner (2) never moved.
      expect(controller.points[corner2Id]!.x, closeTo(10, 1e-9));
      expect(controller.points[corner2Id]!.y, closeTo(8, 1e-9));
      // Corner 1 shares Y with the dragged corner, X with the fixed anchor.
      expect(controller.points[corner1Id]!.x, closeTo(10, 1e-9));
      expect(controller.points[corner1Id]!.y, closeTo(0, 1e-9));
      // Corner 3 shares X with the dragged corner, Y with the fixed anchor.
      expect(controller.points[corner3Id]!.x, closeTo(0, 1e-9));
      expect(controller.points[corner3Id]!.y, closeTo(8, 1e-9));
      // The centre must track the new true centre too.
      final center = controller.points[rectangle.centerPointId!]!;
      expect(center.x, closeTo(5, 1e-9));
      expect(center.y, closeTo(4, 1e-9));
    });

    test('once the centre Point is gone (no longer intact), dragging a corner falls back to the '
        'ordinary drag path instead of the closed-form one', () async {
      controller.selectDrawTool(SketchTool.rectangle);
      controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(10, 8);
      controller.exitToSelectMode();
      final rectangle = controller.rectangles.values.single;
      // Direct local removal (see the analogous Ellipse fallback test's own
      // doc comment) - exactly what [_intactRectangleForPoint]'s live
      // points-map check reads, with no other side effects.
      controller.points.remove(rectangle.centerPointId);
      final oppositeBefore = controller.points[rectangle.cornerPointIds[2]]!;

      final corner0Id = rectangle.cornerPointIds[0];
      final corner0 = controller.points[corner0Id]!;
      controller.cursorX = corner0.x;
      controller.cursorY = corner0.y;
      expect(controller.beginPointDrag(corner0Id), isTrue);
      await controller.updatePointDrag(0, 0);

      // The closed-form path (which resizes about the centre and never touches the constraint clamp) didn't run:
      // the general path clamped this frame, and the opposite corner - which a centre-based resize would have moved -
      // stayed where it was.
      expect(controller.dragStats.frames, 1);
      final oppositeAfter = controller.points[rectangle.cornerPointIds[2]]!;
      expect(oppositeAfter.x, closeTo(oppositeBefore.x, 1e-9));
      expect(oppositeAfter.y, closeTo(oppositeBefore.y, 1e-9));
    });
  });

  test('snapCandidatePointId is null outside draw mode and when nothing is nearby', () {
    controller.cursorX = 0;
    controller.cursorY = 0;
    expect(controller.snapCandidatePointId, isNull); // select mode by default

    controller.selectDrawTool(SketchTool.line);
    controller.cursorX = 50;
    controller.cursorY = 50;
    expect(controller.snapCandidatePointId, isNull); // nothing within snapRadius
  });

  test('snapCandidatePointId reports the nearby existing Point while in draw mode', () {
    controller.selectDrawTool(SketchTool.line);
    expect(controller.snapCandidatePointId, controller.originPointId); // cursor starts at (0, 0)

    controller.cursorX = 10;
    controller.cursorY = 10;
    expect(controller.snapCandidatePointId, isNull);
  });

  test('activeDrawGhost is null when idle and tracks the cursor for an end-to-end line', () async {
    expect(controller.activeDrawGhost, isNull); // select mode by default

    controller.selectDrawTool(SketchTool.line);
    controller.setLineConstructionMethod(LineConstructionMethod.endToEnd);
    expect(controller.activeDrawGhost, isNull); // no first point placed yet

    await controller.handleCanvasTap(1, 1);
    controller.cursorX = 4;
    controller.cursorY = 5;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<LineGhost>());
    final line = ghost as LineGhost;
    expect(line.startX, 1);
    expect(line.startY, 1);
    expect(line.endX, 4);
    expect(line.endY, 5);
  });

  test('activeDrawGhost previews a center-radius circle from its center to the cursor', () async {
    controller.selectDrawTool(SketchTool.circle);
    controller.setCircleConstructionMethod(CircleConstructionMethod.centerRadius);

    await controller.handleCanvasTap(2, 2);
    controller.cursorX = 6;
    controller.cursorY = 2;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<CircleGhost>());
    final circle = ghost as CircleGhost;
    expect(circle.centerX, 2);
    expect(circle.centerY, 2);
    expect(circle.edgeX, 6);
    expect(circle.edgeY, 2);
  });

  test('activeDrawGhost previews a two-corner rectangle from its first corner to the cursor', () async {
    controller.selectDrawTool(SketchTool.rectangle);
    controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);

    await controller.handleCanvasTap(1, 1);
    controller.cursorX = 5;
    controller.cursorY = 4;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<RectGhost>());
    final rect = ghost as RectGhost;
    expect(rect.corner0, (1.0, 1.0));
    expect(rect.corner1, (5.0, 1.0));
    expect(rect.corner2, (5.0, 4.0));
    expect(rect.corner3, (1.0, 4.0));
  });

  // --- Phase 6.1: line snap-to-horizontal/vertical --------------------------

  test('activeLineSnapAxis and the ghost preview snap to horizontal within the angle threshold', () async {
    controller.selectDrawTool(SketchTool.line);
    controller.setLineConstructionMethod(LineConstructionMethod.endToEnd);
    await controller.handleCanvasTap(0, 0);

    // atan2(0.3, 10) ~= 1.7 degrees off horizontal - within the 4 degree
    // threshold.
    controller.cursorX = 10;
    controller.cursorY = 0.3;
    expect(controller.activeLineSnapAxis, LineSnapAxis.horizontal);
    final ghost = controller.activeDrawGhost as LineGhost;
    expect(ghost.endX, 10);
    expect(ghost.endY, 0); // snapped flat, not the raw cursor's 0.3
  });

  test('activeLineSnapAxis and the ghost preview snap to vertical within the angle threshold', () async {
    controller.selectDrawTool(SketchTool.line);
    controller.setLineConstructionMethod(LineConstructionMethod.endToEnd);
    await controller.handleCanvasTap(0, 0);

    controller.cursorX = 0.3;
    controller.cursorY = 10;
    expect(controller.activeLineSnapAxis, LineSnapAxis.vertical);
    final ghost = controller.activeDrawGhost as LineGhost;
    expect(ghost.endX, 0);
    expect(ghost.endY, 10);
  });

  test('activeLineSnapAxis is null once the angle is outside the snap threshold', () async {
    controller.selectDrawTool(SketchTool.line);
    controller.setLineConstructionMethod(LineConstructionMethod.endToEnd);
    await controller.handleCanvasTap(0, 0);

    controller.cursorX = 4;
    controller.cursorY = 5; // far from either axis
    expect(controller.activeLineSnapAxis, isNull);
    final ghost = controller.activeDrawGhost as LineGhost;
    expect(ghost.endX, 4);
    expect(ghost.endY, 5);
  });

  // --- Session N: live auto-constraint inference (parallel/perpendicular/
  // tangent/point-on-curve), generalizing the Phase 6.1 H/V snap above -----

  test('a Line drawn near-parallel to an existing Line reports/auto-adds a ParallelConstraint, live',
      () async {
    controller.selectDrawTool(SketchTool.line);
    // ~30 degrees off horizontal - well outside the H/V snap threshold, so
    // this is unambiguously a parallel candidate, not an axis one.
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 5.773502691896258);
    controller.finishChain();
    final targetLineId = controller.lines.keys.single;

    // Offset in y so the cursor does not line up with the target line's own end point (alignment outranks parallel).
    await controller.handleCanvasTap(20, -3); // new chain start, well clear of the target Line
    controller.moveCursorToSketchPoint(30, 2.773502691896258); // same direction, from the new anchor

    final inference = controller.activeLineInference;
    expect(inference?.kind, LineInferenceKind.parallel);
    expect(inference?.target?.id, targetLineId);

    await controller.handleCanvasTap(30, 2.773502691896258);

    final created = controller.constraints.values.whereType<ParallelConstraintDto>().single;
    final newLineId = controller.lines.keys.last;
    expect({created.line1Id, created.line2Id}, {targetLineId, newLineId});
  });

  test(
      'a parallel candidate snaps toward the cursor even when the target Line was drawn in the '
      'opposite direction (bug fix: "the detection flipped to go away from the cursor")', () async {
    controller.selectDrawTool(SketchTool.line);
    // Drawn end-to-start relative to the other parallel test above - the
    // target Line's own stored direction (start->end) now points at ~210
    // degrees, the exact opposite of the ~30 degree direction the second
    // Line below is actually dragged toward.
    await controller.handleCanvasTap(10, 5.773502691896258);
    await controller.handleCanvasTap(0, 0);
    controller.finishChain();
    final targetLineId = controller.lines.keys.single;

    await controller.handleCanvasTap(20, -3);
    controller.moveCursorToSketchPoint(30, 2.773502691896258); // ~30 degrees from the new anchor

    final inference = controller.activeLineInference;
    expect(inference?.kind, LineInferenceKind.parallel);
    expect(inference?.target?.id, targetLineId);
    // The bug: snapping to the target Line's raw stored angle (~210
    // degrees, not its ~30 degree reverse) would place the free end at
    // (20 + 11.547*cos(210deg), 0 + 11.547*sin(210deg)) = (10, -5.77...) -
    // behind and below the anchor, visibly flipped away from the cursor
    // instead of toward it.
    expect(inference?.snappedX, closeTo(30, 1e-9));
    expect(inference?.snappedY, closeTo(2.773502691896258, 1e-9));

    final ghost = controller.activeDrawGhost as LineGhost;
    expect(ghost.endX, closeTo(30, 1e-9));
    expect(ghost.endY, closeTo(2.773502691896258, 1e-9));
  });

  test(
      'a perpendicular candidate snaps toward the cursor regardless of which of the two possible '
      'perpendicular directions the target Line\'s own stored angle implies', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(10, 5.773502691896258);
    await controller.handleCanvasTap(0, 0);
    controller.finishChain();
    final targetLineId = controller.lines.keys.single;

    await controller.handleCanvasTap(20, 0);
    // ~30 + 90 degrees, same as the other perpendicular test below.
    controller.moveCursorToSketchPoint(15, 8.660254037844387);

    final inference = controller.activeLineInference;
    expect(inference?.kind, LineInferenceKind.perpendicular);
    expect(inference?.target?.id, targetLineId);
    expect(inference?.snappedX, closeTo(15, 1e-9));
    expect(inference?.snappedY, closeTo(8.660254037844387, 1e-9));
  });

  test('a Line drawn near-perpendicular to an existing Line reports/auto-adds a PerpendicularConstraint, '
      'live', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 5.773502691896258); // ~30 degrees off horizontal
    controller.finishChain();
    final targetLineId = controller.lines.keys.single;

    await controller.handleCanvasTap(20, 0);
    // ~30 + 90 degrees: perpendicular to the target Line, not parallel to it.
    controller.moveCursorToSketchPoint(15, 8.660254037844387);

    final inference = controller.activeLineInference;
    expect(inference?.kind, LineInferenceKind.perpendicular);
    expect(inference?.target?.id, targetLineId);

    await controller.handleCanvasTap(15, 8.660254037844387);

    final created = controller.constraints.values.whereType<PerpendicularConstraintDto>().single;
    final newLineId = controller.lines.keys.last;
    expect({created.line1Id, created.line2Id}, {targetLineId, newLineId});
  });

  test('a Line drawn from an external point toward the true tangent direction to a Circle reports/'
      'auto-adds a TangentConstraint, live', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(5, 0); // radius point: radius 5
    final circleId = controller.circles.keys.single;

    controller.selectDrawTool(SketchTool.line);
    // Anchor at (5*sqrt(2), 0), an external point 5*sqrt(2) from the
    // origin; the free end at (5/sqrt(2), 5/sqrt(2)) is the *exact* point
    // where the true tangent line from that anchor touches the radius-5
    // Circle (standard external-point tangent-line construction: tangent
    // length = sqrt(d^2 - r^2) = sqrt(50 - 25) = 5, landing exactly on the
    // boundary) - both close to the Circle's own curve *and* at the
    // correct tangent angle, not just one or the other.
    const anchorX = 7.0710678118654755;
    const anchorY = 0.0;
    const cursorX = 3.5355339059327378;
    const cursorY = 3.5355339059327378;
    await controller.handleCanvasTap(anchorX, anchorY);
    controller.moveCursorToSketchPoint(cursorX, cursorY);

    final inference = controller.activeLineInference;
    expect(inference?.kind, LineInferenceKind.tangent);
    expect(inference?.target?.id, circleId);

    await controller.handleCanvasTap(cursorX, cursorY);

    final created = controller.constraints.values.whereType<TangentConstraintDto>().single;
    // The Circle never creates a Line of its own - the new one from the
    // anchor to the tangent point is the only Line in the sketch.
    final newLineId = controller.lines.keys.single;
    expect(created.lineId, newLineId);
    // Regression: the free end lands exactly on the Circle's own boundary
    // (that's what makes it a genuine tangent point), which would *also*
    // match _pointOnCurveTarget's own generic check inside _pointIdAt -
    // the Line tool's own two _pointIdAtCursor call sites must pass
    // inferPointOnCurve: false so this doesn't also pick up a redundant/
    // conflicting PointOnCircleConstraint alongside the Tangent one.
    expect(controller.constraints.values.whereType<PointOnCircleConstraintDto>(), isEmpty);
  });

  test(
      "a Line endpoint landing on an existing Line's curve (not one of its Points) reports/auto-adds "
      'a PointOnLineConstraint, live - and wins over the plain Vertical snap it also qualifies for', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 4); // ~21.8 degrees off horizontal
    controller.finishChain();
    final targetLineId = controller.lines.keys.single;

    // (5, 2) sits exactly on the target Line's own segment (its midpoint).
    // The new segment's anchor is placed straight below it, so this
    // candidate is *also* a perfectly vertical one - point-on-curve must
    // still win, per this feature's fixed priority order.
    await controller.handleCanvasTap(5, -5);
    controller.moveCursorToSketchPoint(5, 2);

    final inference = controller.activeLineInference;
    expect(inference?.kind, LineInferenceKind.pointOnCurve);
    expect(inference?.target?.id, targetLineId);
    expect(inference?.snappedX, 5);
    expect(inference?.snappedY, 2);

    await controller.handleCanvasTap(5, 2);

    final created = controller.constraints.values.whereType<PointOnLineConstraintDto>().single;
    final newLine = controller.lines.values.last;
    expect(created.lineId, targetLineId);
    expect(created.pointId, newLine.endPointId);
  });

  test('inferenceSuppressed turns off every live inference kind, H/V included, until toggled back on',
      () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 5.773502691896258);
    controller.finishChain();

    await controller.handleCanvasTap(20, -3);
    controller.moveCursorToSketchPoint(30, 2.773502691896258); // would be a parallel candidate

    expect(controller.activeLineInference?.kind, LineInferenceKind.parallel);

    controller.toggleInferenceSuppressed();
    expect(controller.inferenceSuppressed, isTrue);
    expect(controller.activeLineInference, isNull);
    // The ghost preview also falls back to the raw, un-snapped cursor
    // position while suppressed.
    final ghost = controller.activeDrawGhost as LineGhost;
    expect(ghost.endX, 30);
    expect(ghost.endY, 2.773502691896258);

    controller.toggleInferenceSuppressed();
    expect(controller.inferenceSuppressed, isFalse);
    expect(controller.activeLineInference?.kind, LineInferenceKind.parallel);
  });

  test(
      'bug fix (on-device feedback: "when I drop a point on a line or on a circle I would expect an '
      'inferred constraint with line or curve to be applied") - the Point tool adds a PointOnLineConstraint '
      'when dropped directly on an existing Line\'s curve, not just on one of its own Points', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 4);
    controller.finishChain();
    final targetLineId = controller.lines.keys.single;

    controller.selectDrawTool(SketchTool.point);
    // On the Line's curve at t=0.3 - deliberately not its midpoint (5, 2),
    // which [_nearestLineMidpointId] already snaps to via a different,
    // higher-priority path ([_materializeMidpoint]) than the one this test
    // means to exercise.
    await controller.handleCanvasTap(3, 1.2);

    final created = controller.constraints.values.whereType<PointOnLineConstraintDto>().single;
    expect(created.lineId, targetLineId);
    final droppedPointId = controller.points.keys.last;
    expect(created.pointId, droppedPointId);
  });

  test(
      "a Point dropped on an existing Line's infinite extension - not its drawn segment at all - "
      'still adds a PointOnLineConstraint, since the backend constraint already pins to the infinite '
      'line and this only widens detection to match', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    final targetLineId = controller.lines.keys.single;

    controller.selectDrawTool(SketchTool.point);
    // 5 units past the Line's own drawn end (10, 0), still exactly on its
    // infinite extension.
    await controller.handleCanvasTap(15, 0);

    final created = controller.constraints.values.whereType<PointOnLineConstraintDto>().single;
    expect(created.lineId, targetLineId);
    final droppedPointId = controller.points.keys.last;
    expect(created.pointId, droppedPointId);
  });

  test(
      "a Point dropped past an existing Line's end but off to the side (not on its infinite "
      "extension) adds no PointOnLineConstraint - proximity to the drawn segment's own endpoint "
      "doesn't count as 'on the extension'", () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();

    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(15, 5); // past the end, but well off the Line's own direction

    expect(controller.constraints.values.whereType<PointOnLineConstraintDto>(), isEmpty);
  });

  test(
      'the Point tool adds a PointOnCircleConstraint when dropped directly on an existing Circle\'s '
      'boundary, not just on one of its own Points', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0); // radius 5
    final circleId = controller.circles.keys.single;

    controller.selectDrawTool(SketchTool.point);
    // On the boundary but off every cardinal axis (see
    // Sketch._add_cardinal_points), so this can't be mistaken for landing
    // on one of the Circle's own existing Points.
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));

    final created = controller.constraints.values.whereType<PointOnCircleConstraintDto>().single;
    expect(created.circleOrArcId, circleId);
    final droppedPointId = controller.points.keys.last;
    expect(created.pointId, droppedPointId);
  });

  test(
      'the Point tool still prefers an existing-Point coincidence over point-on-curve when dropped '
      'near both at once', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 4);
    controller.finishChain();

    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0); // the target Line's own start Point

    expect(controller.constraints.values.whereType<PointOnLineConstraintDto>(), isEmpty);
    expect(controller.constraints.values.whereType<CoincidentConstraintDto>(), isNotEmpty);
  });

  test(
      'bug fix, generalized beyond the Point tool: a Circle\'s own centre Point tapped directly on an '
      'existing Line\'s curve also adds a PointOnLineConstraint, via the shared _pointIdAt every '
      'tap-to-place tool funnels through', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 4);
    controller.finishChain();
    final targetLineId = controller.lines.keys.single;

    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(3, 1.2); // on the target Line's curve, not its midpoint (5, 2)
    await controller.handleCanvasTap(8, 1.2); // radius point, off the Line

    final circle = controller.circles.values.single;
    final created = controller.constraints.values.whereType<PointOnLineConstraintDto>().single;
    expect(created.lineId, targetLineId);
    expect(created.pointId, circle.centerPointId);
  });

  test(
      "bug fix, generalized beyond the Point tool: a Rectangle's own first corner Point tapped "
      "directly on an existing Circle's boundary also adds a PointOnCircleConstraint", () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0); // radius 5
    final circleId = controller.circles.keys.single;

    controller.selectDrawTool(SketchTool.rectangle);
    controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);
    // On the boundary but off every cardinal axis, same as the Point-tool
    // circle test above.
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));
    await controller.handleCanvasTap(20, 20); // opposite corner, well clear of the Circle

    final rectangle = controller.rectangles.values.single;
    final created = controller.constraints.values.whereType<PointOnCircleConstraintDto>().single;
    expect(created.circleOrArcId, circleId);
    expect(created.pointId, rectangle.cornerPointIds.first);
  });

  // --- Session N: concentric/collinear live inference -----------------------

  test('placing a new Circle\'s centre near (but not on) an existing Circle\'s centre auto-adds a '
      'ConcentricConstraint', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0); // radius 5
    final circle1Id = controller.circles.keys.single;

    // 0.5 units off the first Circle's own centre - beyond snapRadius (0.2,
    // which would instead literally merge the two centre Points into one,
    // no Constraint needed) but within the wider, zoom-scaled concentric
    // tolerance.
    await controller.handleCanvasTap(0.5, 0);
    await controller.handleCanvasTap(10, 0); // radius point, arbitrary
    final circle2Id = controller.circles.keys.last;

    final created = controller.constraints.values.whereType<ConcentricConstraintDto>().single;
    expect({created.entity1Id, created.entity2Id}, {circle1Id, circle2Id});
  });

  test(
      'placing a new Arc\'s centre near an existing Circle\'s centre auto-adds a ConcentricConstraint '
      '(cross-type)', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    final circleId = controller.circles.keys.single;

    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0.5, 0); // centre, 0.5 units off the Circle's own
    await controller.handleCanvasTap(10, 0); // start
    await controller.handleCanvasTap(0, 10); // end

    final arcId = controller.arcs.keys.single;
    final created = controller.constraints.values.whereType<ConcentricConstraintDto>().single;
    expect({created.entity1Id, created.entity2Id}, {circleId, arcId});
  });

  test(
      "a new Circle's centre tapped exactly on an existing Circle's own centre merges into the same "
      'Point instead - no separate ConcentricConstraint needed for something already structurally true',
      () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    final circle1 = controller.circles.values.single;

    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0); // exactly the first Circle's own centre
    await controller.handleCanvasTap(10, 0);
    final circle2 = controller.circles.values.last;

    expect(circle2.centerPointId, circle1.centerPointId);
    expect(controller.constraints.values.whereType<ConcentricConstraintDto>(), isEmpty);
  });

  test(
      'continuing a Line chain collinear with the connected previous segment reports/auto-adds a '
      'CollinearConstraint, live, correctly scoped to the connected segment rather than an unrelated '
      'Line at the same angle', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 5.773502691896258); // ~30 degrees off horizontal
    controller.finishChain();
    final segment1Id = controller.lines.keys.single;

    // An unrelated Line at the same ~30 degree angle, nowhere connected to
    // the chain below - if collinear detection weren't correctly scoped to
    // the *connected* Line specifically, this could be mistaken for the
    // intended target instead of segment1.
    await controller.handleCanvasTap(100, 100);
    await controller.handleCanvasTap(110, 105.773502691896258);
    controller.finishChain();

    // Resume the chain from segment1's own endpoint and continue straight.
    await controller.handleCanvasTap(10, 5.773502691896258);
    controller.moveCursorToSketchPoint(20, 2 * 5.773502691896258);

    final inference = controller.activeLineInference;
    expect(inference?.kind, LineInferenceKind.collinear);
    expect(inference?.target?.id, segment1Id);

    await controller.handleCanvasTap(20, 2 * 5.773502691896258);

    final created = controller.constraints.values.whereType<CollinearConstraintDto>().single;
    final newLineId = controller.lines.values.last.id;
    expect({created.line1Id, created.line2Id}, {segment1Id, newLineId});
  });

  test(
      'a Line continuing from a connected Point but at a non-collinear angle falls back to plain '
      'parallel/perpendicular, not Collinear', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 5.773502691896258); // ~30 degrees
    controller.finishChain();
    final segment1Id = controller.lines.keys.single;

    await controller.handleCanvasTap(10, 5.773502691896258); // resume from segment1's endpoint
    // ~30 + 90 degrees from the anchor: perpendicular to segment1, not a
    // straight continuation of it.
    controller.moveCursorToSketchPoint(10 - 5.0, 5.773502691896258 + 8.660254037844387);

    final inference = controller.activeLineInference;
    expect(inference?.kind, LineInferenceKind.perpendicular);
    expect(inference?.target?.id, segment1Id);
  });

  // --- Session N (#7): tangent-arc chain continuation ------------------------

  test(
      'toggling tangentArcMode on and continuing a Line chain from a connected Line\'s endpoint '
      'previews an ArcGhost, tangent to that Line, instead of a LineGhost', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0); // horizontal - direction (1, 0) at its own end
    controller.finishChain();

    await controller.handleCanvasTap(10, 0); // resume from segment1's own endpoint
    controller.toggleTangentArcMode();
    expect(controller.tangentArcModeEnabled, isTrue);
    controller.moveCursorToSketchPoint(20, 10);

    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<ArcGhost>());
    final arcGhost = ghost as ArcGhost;
    // The unique circle through (10, 0) and (20, 10), tangent to (1, 0) at
    // (10, 0), by construction (see _tangentArcCenterFrom's own doc
    // comment): centre (10, 10), radius 10 - verified independently by
    // hand (perpendicular check: (10,10)-(10,0) = (0,10), dot (1,0) = 0;
    // equidistant check: both (10,0) and (20,10) are exactly 10 from
    // (10, 10)).
    expect(arcGhost.centerX, closeTo(10, 1e-9));
    expect(arcGhost.centerY, closeTo(10, 1e-9));
    expect(arcGhost.startX, closeTo(10, 1e-9));
    expect(arcGhost.startY, closeTo(0, 1e-9));
    expect(arcGhost.endX, closeTo(20, 1e-9));
    expect(arcGhost.endY, closeTo(10, 1e-9));
  });

  test(
      'committing a tangent-arc continuation from a Line creates an Arc tangent to it '
      '(TangentConstraint) and continues the chain from the Arc\'s own new end', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    final segment1Id = controller.lines.keys.single;

    await controller.handleCanvasTap(10, 0);
    controller.toggleTangentArcMode();
    await controller.handleCanvasTap(20, 10);

    final arc = controller.arcs.values.single;
    final tangent = controller.constraints.values.whereType<TangentConstraintDto>().single;
    expect(tangent.lineId, segment1Id);
    final center = controller.points[arc.centerPointId]!;
    expect(center.x, closeTo(10, 1e-9));
    expect(center.y, closeTo(10, 1e-9));

    // The Arc's own far end (not the shared Point with segment1) is
    // exactly where the chain continues from next.
    final sharedWithSegment1 = controller.lines[segment1Id]!.endPointId;
    final arcFarEndId = arc.startPointId == sharedWithSegment1 ? arc.endPointId : arc.startPointId;

    controller.toggleTangentArcMode();
    expect(controller.tangentArcModeEnabled, isFalse);
    await controller.handleCanvasTap(30, 30); // an ordinary follow-up Line segment
    final segment2 = controller.lines.values.last;
    expect(segment2.startPointId, arcFarEndId);
  });

  test(
      'committing a tangent-arc continuation from an Arc creates a second Arc tied to it by a '
      'CurveTangentConstraint at their shared Point', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0); // centre
    await controller.handleCanvasTap(10, 0); // start
    await controller.handleCanvasTap(0, 10); // end (quarter-circle, CCW)
    final firstArc = controller.arcs.values.single;

    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 10); // resume from the first Arc's own end Point
    controller.toggleTangentArcMode();
    controller.moveCursorToSketchPoint(-10, 20);
    await controller.handleCanvasTap(-10, 20);

    expect(controller.arcs.length, 2);
    final created = controller.constraints.values.whereType<CurveTangentConstraintDto>().single;
    expect({created.entity1Id, created.entity2Id}, {firstArc.id, controller.arcs.keys.last});
    expect(created.sharedPointId, firstArc.endPointId);
  });

  test(
      'tangentArcMode with no tangent source at the current chain Point (a fresh, unconnected '
      'start) falls back to an ordinary LineGhost/straight Line', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // fresh chain start, connects to nothing
    controller.toggleTangentArcMode();
    controller.moveCursorToSketchPoint(10, 7);

    expect(controller.activeDrawGhost, isA<LineGhost>());

    await controller.handleCanvasTap(10, 7);
    expect(controller.arcs, isEmpty);
    expect(controller.lines.length, 1);
  });

  test('tangentArcMode never applies while closing the chain loop - closing always draws a straight '
      'edge back to the chain\'s own first Point', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(10, 10);
    controller.toggleTangentArcMode();
    // Hovering back over the chain's own first Point (0, 0) closes the
    // loop - see isHoveringChainStart.
    controller.moveCursorToSketchPoint(0, 0);
    await controller.handleCanvasTap(0, 0);

    expect(controller.arcs, isEmpty);
    expect(controller.lines.length, 3);
    expect(controller.chainInProgress, isFalse);
  });

  // --- Phase 6.2.1: Arc tool -------------------------------------------------

  test('activeDrawGhost previews a plain circle while only the arc center is placed', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(2, 2);

    controller.cursorX = 6;
    controller.cursorY = 2;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<CircleGhost>());
    final circle = ghost as CircleGhost;
    expect(circle.centerX, 2);
    expect(circle.centerY, 2);
    expect(circle.edgeX, 6);
    expect(circle.edgeY, 2);
  });

  test('activeDrawGhost previews an arc snapped onto the fixed radius once center and start are both placed',
      () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(5, 0); // start - fixes the radius at 5

    // Cursor far off the circle - the ghost's end must still land exactly
    // on the radius-5 circle, in the cursor's direction from center.
    controller.cursorX = 0;
    controller.cursorY = 100;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<ArcGhost>());
    final arc = ghost as ArcGhost;
    expect(arc.centerX, 0);
    expect(arc.centerY, 0);
    expect(arc.startX, 5);
    expect(arc.startY, 0);
    expect(arc.endX, closeTo(0, 1e-9));
    expect(arc.endY, closeTo(5, 1e-9));
  });

  test('the arc tool places center, start, then end across three taps, creating one Arc and two radius '
      'constraints', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0); // center
    expect(controller.arcInProgress, isTrue);
    await controller.handleCanvasTap(5, 0); // start - radius 5
    expect(controller.arcCenterPointId, isNotNull);
    expect(controller.arcStartPointId, isNotNull);

    // Aimed far past the circle - the created end Point must still land
    // exactly on the radius-5 circle, not the raw tap position.
    await controller.handleCanvasTap(0, 100);

    expect(controller.errorMessage, isNull);
    expect(controller.arcInProgress, isFalse);
    expect(controller.arcs.length, 1);
    final arc = controller.arcs.values.single;
    final end = controller.points[arc.endPointId]!;
    expect(end.x, closeTo(0, 1e-9));
    expect(end.y, closeTo(5, 1e-9));
    // Two independent radius DistanceConstraints: center-start, center-end,
    // plus the CoincidentConstraint tying the new centre Point to the
    // origin (see SketchController._pointIdAt's own doc comment).
    expect(controller.constraints.length, 3);
  });

  test('on-device feedback: a small clockwise cursor sweep after placing the start Point creates a '
      'small clockwise-looking arc, not its complementary ~350-degree counter-clockwise sweep',
      () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(5, 0); // start, angle 0 degrees, radius 5

    // A real cursor-movement event (unlike handleCanvasTap, which jumps
    // straight to the tap position with no tracked movement in between) -
    // 10 degrees clockwise from the start Point's own angle.
    controller.cursorX = 5 * math.cos(-10 * math.pi / 180);
    controller.cursorY = 5 * math.sin(-10 * math.pi / 180);
    controller.moveCursorRelative(0, 0, 1);

    final ghost = controller.activeDrawGhost as ArcGhost;
    // Swapped for preview: the new (swept-to) point reads as "start", the
    // originally-placed Point reads as "end" - so the backend's own
    // always-counter-clockwise-from-start-to-end convention still produces
    // this same small 10-degree arc, not its ~350-degree complement.
    expect(ghost.startX, closeTo(5 * math.cos(-10 * math.pi / 180), 1e-6));
    expect(ghost.startY, closeTo(5 * math.sin(-10 * math.pi / 180), 1e-6));
    expect(ghost.endX, closeTo(5, 1e-6));
    expect(ghost.endY, closeTo(0, 1e-6));

    await controller.handleCanvasTap(
      5 * math.cos(-10 * math.pi / 180),
      5 * math.sin(-10 * math.pi / 180),
    );

    expect(controller.errorMessage, isNull);
    expect(controller.arcs.length, 1);
    final arc = controller.arcs.values.single;
    final start = controller.points[arc.startPointId]!;
    final end = controller.points[arc.endPointId]!;
    expect(start.x, closeTo(5 * math.cos(-10 * math.pi / 180), 1e-6));
    expect(start.y, closeTo(5 * math.sin(-10 * math.pi / 180), 1e-6));
    expect(end.x, closeTo(5, 1e-6));
    expect(end.y, closeTo(0, 1e-6));
  });

  test('on-device feedback: continuing a clockwise cursor sweep past 180 degrees keeps building the '
      'same clockwise arc instead of snapping back to the short counter-clockwise interpretation',
      () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(5, 0); // start, angle 0 degrees, radius 5

    // Sweeps clockwise through -90, -179 degrees, in small steps (each
    // individually far short of 180 degrees, so every step's own shortest-
    // path delta is unambiguous), ending at -179 degrees - net just under a
    // half-circle swept clockwise.
    for (final degrees in [-30, -60, -90, -120, -150, -179]) {
      controller.cursorX = 5 * math.cos(degrees * math.pi / 180);
      controller.cursorY = 5 * math.sin(degrees * math.pi / 180);
      controller.moveCursorRelative(0, 0, 1);
    }

    await controller.handleCanvasTap(
      5 * math.cos(-179 * math.pi / 180),
      5 * math.sin(-179 * math.pi / 180),
    );

    expect(controller.errorMessage, isNull);
    final arc = controller.arcs.values.single;
    final start = controller.points[arc.startPointId]!;
    final end = controller.points[arc.endPointId]!;
    // Swapped, same as the small-sweep case: the swept-to point is "start",
    // the originally-placed Point is "end" - so the backend's own CCW-from-
    // start-to-end convention reconstructs this as a ~181-degree sweep
    // (clockwise-intended), not the short ~179-degree counter-clockwise arc
    // the raw endpoint angles alone would otherwise suggest.
    expect(start.x, closeTo(5 * math.cos(-179 * math.pi / 180), 1e-6));
    expect(start.y, closeTo(5 * math.sin(-179 * math.pi / 180), 1e-6));
    expect(end.x, closeTo(5, 1e-6));
    expect(end.y, closeTo(0, 1e-6));
  });

  group('catmullRomPolyline', () {
    test('fewer than 2 points passes through unchanged (nothing to draw a curve between)', () {
      expect(catmullRomPolyline([]), isEmpty);
      expect(catmullRomPolyline([(1, 2)]), [(1, 2)]);
    });

    test('passes through every input point exactly, at each span boundary', () {
      final points = [(0.0, 0.0), (2.0, 3.0), (5.0, 1.0), (7.0, 4.0)];
      final sampled = catmullRomPolyline(points, segmentsPerSpan: 8);
      // Each span contributes 8 new samples after the shared starting
      // point, so span boundaries land at 0, 8, 16, 24.
      expect(sampled[0], points[0]);
      expect(sampled[8].$1, closeTo(points[1].$1, 1e-9));
      expect(sampled[8].$2, closeTo(points[1].$2, 1e-9));
      expect(sampled[16].$1, closeTo(points[2].$1, 1e-9));
      expect(sampled[16].$2, closeTo(points[2].$2, 1e-9));
      expect(sampled[24].$1, closeTo(points[3].$1, 1e-9));
      expect(sampled[24].$2, closeTo(points[3].$2, 1e-9));
      expect(sampled.length, 25);
    });

    test('exactly 2 points degenerates to a straight line (no neighbours to curve toward)', () {
      final sampled = catmullRomPolyline([(0.0, 0.0), (10.0, 0.0)], segmentsPerSpan: 4);
      for (final p in sampled) {
        expect(p.$2, closeTo(0, 1e-9)); // stays exactly on the straight line y=0
      }
      expect(sampled.last.$1, closeTo(10, 1e-9));
    });
  });

  test('tapping an Arc in select mode, away from its defining Points, recognizes SelectionKind.arc', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(5, 0); // start, angle 0 degrees
    await controller.handleCanvasTap(0, 5); // end, angle 90 degrees
    controller.exitToSelectMode();

    // On the rim at 45 degrees - within the swept quarter-circle, away
    // from center/start/end.
    final onRim = 5 * math.sqrt(0.5);
    await controller.handleCanvasTap(onRim, onRim);

    expect(controller.selectionSet.length, 1);
    expect(controller.selectionSet.first.kind, SelectionKind.arc);
  });

  test('selecting an Arc in dimension mode builds radius+diameter ghosts', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(0, 5);
    final arcId = controller.arcs.keys.single;
    controller.enterDimensionMode();

    final onRim = 5 * math.sqrt(0.5);
    await controller.handleCanvasTap(onRim, onRim);

    expect(controller.dimensionSelection.single.kind, SelectionKind.arc);
    expect(controller.dimensionSelection.single.id, arcId);
    // Part A: the kinds are the drawer's options now; one of them (Radius for an arc) is previewed.
    expect(controller.pendingDimensionOptions.map((g) => g.kind), containsAll([GhostKind.radius, GhostKind.diameter]));
  });

  test('confirming a new radius for an Arc updates its one real DistanceConstraint - feedback round: '
      'an Arc now has a single editable radius, with the end Point tied via EqualRadiusConstraint '
      'instead of a second independent DistanceConstraint the solver had to be kept in sync by hand',
      () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(0, 5);
    controller.enterDimensionMode();
    final onRim = 5 * math.sqrt(0.5);
    await controller.handleCanvasTap(onRim, onRim);

    await controller.confirmGhostValue('radius', 8.0);

    expect(controller.errorMessage, isNull);
    final distanceConstraints = controller.constraints.values.whereType<DistanceConstraintDto>();
    expect(distanceConstraints, hasLength(1));
    expect(distanceConstraints.single.distance, closeTo(8.0, 1e-9));
    expect(controller.constraints.values.whereType<EqualRadiusConstraintDto>(), hasLength(1));
  });

  test('computeDeleteCascade for a directly-selected Arc reports just the Arc - its center/start/end '
      'Points stay (same as Circle) and its own radius constraints are backend-auto-cascaded, not '
      'client-cascaded', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(0, 5);
    final arc = controller.arcs.values.single;
    controller.exitToSelectMode();

    final cascade = controller.computeDeleteCascade(
      [SketchSelection(kind: SelectionKind.arc, id: arc.id)],
    );

    expect(cascade.arcs, {arc.id});
    expect(cascade.points, isEmpty);
    expect(cascade.constraints, isEmpty);
  });

  test('computeDeleteCascade cascades a deleted Point to the Arc that references it', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(0, 5);
    final arc = controller.arcs.values.single;
    controller.exitToSelectMode();

    // The start Point specifically, not the center (which snapped onto the
    // origin on the first tap - the origin is never a deletable selection,
    // see [SketchController.selectAll]'s own exclusion).
    final cascade = controller.computeDeleteCascade(
      [SketchSelection(kind: SelectionKind.point, id: arc.startPointId)],
    );

    expect(cascade.arcs, {arc.id});
  });

  group('dimension label placement (docs/dimension-labels-scope.md)', () {
    Future<String> confirmedLinearDimension() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 0.1);
      controller.tapGhost('length');
      await controller.confirmGhostValue('length', 25.0);
      return controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;
    }

    test('a drag follows the cursor into the placement without touching the backend, and release saves it once', () async {
      final id = await confirmedLinearDimension();

      controller.beginLabelDrag(id);
      await controller.updateGrabbedPosition(6.0, 2.0);
      await controller.updateGrabbedPosition(6.5, 1.4);
      expect(controller.labelPlacementFor(id)!.offset, closeTo(1.4, 1e-9));
      expect(backend.labelWrites, isEmpty, reason: 'nothing is written while the label is still being dragged');

      controller.endLabelDrag();
      await Future<void>.delayed(Duration.zero);

      expect(backend.labelWrites, hasLength(1));
      expect(backend.labelWrites.single['id'], id);
      expect(backend.labelWrites.single['offset'], closeTo(1.4, 1e-9));
      expect(backend.labelWrites.single['along'], closeTo(1.5, 1e-9));
    });

    test('the grab offset keeps the label under the pointer instead of jumping to it', () async {
      final id = await confirmedLinearDimension();

      // The pointer grabbed 0.5 right of and 0.25 below the label's centre.
      controller.beginLabelDrag(id, grabOffset: (-0.5, 0.25));
      await controller.updateGrabbedPosition(7.0, 1.0);

      expect(controller.labelPlacementFor(id)!.along, closeTo(1.5, 1e-9));
      expect(controller.labelPlacementFor(id)!.offset, closeTo(1.25, 1e-9));
    });

    test('moving a label is not undoable: the undo stack is untouched', () async {
      final id = await confirmedLinearDimension();
      final undoBefore = controller.canUndo;

      controller.beginLabelDrag(id);
      await controller.updateGrabbedPosition(6.5, 1.4);
      controller.endLabelDrag();

      expect(controller.canUndo, undoBefore);
      await controller.undo();
      expect(controller.constraints.containsKey(id), isFalse, reason: 'undo took back the dimension itself, not the move');
    });

    test('a relationship glyph is not a placement: it keeps its pixel offset and writes nothing', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 5);
      await controller.handleCanvasTap(10, 5);
      controller.finishChain();
      final lines = controller.lines.keys.toList();
      controller.constraints['glyph'] = ParallelConstraintDto(id: 'glyph', line1Id: lines[0], line2Id: lines[1]);

      expect(controller.labelUsesPlacement('glyph'), isFalse);
      controller.beginLabelDrag('glyph');
      controller.updateLabelDrag(const Offset(12, 4), 20);
      await controller.updateGrabbedPosition(3.0, 3.0); // the cursor route does nothing for a glyph
      controller.endLabelDrag();

      expect(controller.labelOffsetFor('glyph'), const Offset(12, 4));
      expect(controller.labelPlacementFor('glyph'), isNull);
      expect(backend.labelWrites, isEmpty);
    });

    test('a placement saved on the backend comes back with the constraint list when the sketch is re-opened', () async {
      final id = await confirmedLinearDimension();
      controller.beginLabelDrag(id);
      await controller.updateGrabbedPosition(6.5, 1.4);
      controller.endLabelDrag();
      await Future<void>.delayed(Duration.zero);

      final reopened = SketchController(api: SketchApiClient(httpClient: MockClient((request) async => backend.handle(request))));
      backend.sketches[controller.sketchId!] = {'id': controller.sketchId!, 'plane': 'XY', 'origin_point_id': 'origin-1'};
      await reopened.adoptSketch(controller.sketchId!);

      expect(reopened.labelPlacementFor(id), controller.labelPlacementFor(id));
      // The re-opened sketch lays the dimension out from the saved placement, not the default.
      final item = reopened.constraintOverlayItems().whereType<ConstraintLinearDimensionItem>().single;
      expect(item.sketchLocalOffsetDistance, closeTo(1.4, 1e-9));
      expect(item.sketchLocalAlongOffset, closeTo(1.5, 1e-9));
    });

    test('an older server with no label route keeps the placement for the session and says so', () async {
      final id = await confirmedLinearDimension();
      backend.labelWritesFail = true;

      controller.beginLabelDrag(id);
      await controller.updateGrabbedPosition(6.5, 1.4);
      controller.endLabelDrag();
      await Future<void>.delayed(Duration.zero);

      expect(controller.labelPlacementFor(id)!.offset, closeTo(1.4, 1e-9));
      expect(controller.errorMessage, contains('Could not save the dimension position'));
    });

    test('deleting a dimension drops its placement', () async {
      final id = await confirmedLinearDimension();
      controller.beginLabelDrag(id);
      await controller.updateGrabbedPosition(6.5, 1.4);
      controller.endLabelDrag();
      await Future<void>.delayed(Duration.zero);

      controller.selectConstraint(id);
      await controller.deleteSelected();

      expect(controller.constraints.containsKey(id), isFalse);
      expect(controller.labelPlacementFor(id), isNull);
    });

    test('a dimension\'s 2D label lands where the user dragged it, in every kind and at any zoom', () async {
      final id = await confirmedLinearDimension();
      // Aim the label at sketch point (6.5, 1.4) at two zoom levels: the painter's label must be drawn at that very point both times.
      controller.beginLabelDrag(id);
      await controller.updateGrabbedPosition(6.5, 1.4);
      controller.endLabelDrag();
      for (final ppu in [20.0, 55.0]) {
        final transform = ViewTransform(pixelsPerUnit: ppu, originScreen: const Offset(400, 300));
        final center = dimensionLabelCenterScreen(controller, transform, id)!;
        final expected = transform.sketchToScreen(6.5, 1.4);
        expect(center.dx, closeTo(expected.dx, 1e-6), reason: 'zoom $ppu');
        expect(center.dy, closeTo(expected.dy, 1e-6), reason: 'zoom $ppu');
      }
    });
  });

  test('dimensionLabelAt hits a dragged label at its offset position and misses its old default anchor', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1); // away from the line's midpoint (5, 0)
    controller.tapGhost('length');
    await controller.confirmGhostValue('length', 25.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // Default anchor for this Line's DistanceConstraint label, per
    // _paintDistanceDimension's own layout: the two Points' screen
    // positions, each nudged 18px along the perpendicular normal, then
    // averaged - the normal here is _canonicalPerpendicular's fixed
    // "prefer up-screen" convention (negative dy), not raw
    // Offset(-delta.dy, delta.dx), so a rightward line offsets *up* (300 -
    // 18 = 282), not down.
    const defaultAnchor = Offset(500, 282);

    expect(dimensionLabelAt(controller, transform, defaultAnchor, 5), constraintId);

    // Drag the label to the sketch point under screen (530, 272): 1.4 units above the line and 1.5 right of its middle. The dimension
    // line itself moves up to sit 28px from the line (18 + 10) and the label slides 30px right along it.
    controller.beginLabelDrag(constraintId);
    await controller.updateGrabbedPosition(6.5, 1.4);
    controller.endLabelDrag();

    expect(controller.labelPlacementFor(constraintId)!.offset, closeTo(1.4, 1e-9));
    expect(controller.labelPlacementFor(constraintId)!.along, closeTo(1.5, 1e-9));
    expect(dimensionLabelAt(controller, transform, defaultAnchor, 5), isNull);
    expect(dimensionLabelAt(controller, transform, const Offset(530, 272), 5), constraintId);
  });

  test(
      'bug fix (on-device feedback: "on a vertical dimension, up/down swiping is reversed") - dragging '
      'a vertical point-to-point DistanceConstraint label by an identical delta lands at the same '
      'relative offset off its own dimension line, regardless of which of its two Points was tapped '
      'first when the dimension was created (unlike a Line-length dimension, a point-to-point one lets '
      'the user tap either Point first, so nothing else pins their pointA/pointB order)', () async {
    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));

    // Pair A: the lower Point (0, 0) tapped first, then the upper one (0, 5).
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 5);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 5);
    await controller.confirmGhostValue('v', 5.0);
    final idA = controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;
    controller.exitToSelectMode();

    // Pair B: the same 5-unit vertical separation, offset sideways so its own
    // dimension line never overlaps pair A's - but tapped in the OPPOSITE
    // order (the upper Point (20, 5) first, then the lower one (20, 0)).
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(20, 5);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(20, 5);
    await controller.handleCanvasTap(20, 0);
    await controller.confirmGhostValue('v', 5.0);
    final idB =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto && e.key != idA).key;
    controller.exitToSelectMode();

    // Both dimension lines rest at their own default anchor: (offsetX, the
    // midpoint of the two Points' screen y) - offsetX = the pair's max
    // screen x plus the 18px default offset (see _dimensionOffsetDistance).
    // Pair A's Points sit at screen x 400 (sketch x=0), pair B's at 800
    // (sketch x=20); both pairs share the same screen-y midpoint (250,
    // between sketch y=0's screen y=300 and y=5's screen y=200).
    const anchorA = Offset(418, 250);
    const anchorB = Offset(818, 250);
    expect(dimensionLabelAt(controller, transform, anchorA, 5), idA);
    expect(dimensionLabelAt(controller, transform, anchorB, 5), idB);

    // Drag both labels down by the same 20px (one sketch unit), regardless of tap order: the pointer goes to the sketch point under
    // each label's new place.
    controller.beginLabelDrag(idA);
    await controller.updateGrabbedPosition(0.9, 1.5);
    controller.endLabelDrag();
    controller.beginLabelDrag(idB);
    await controller.updateGrabbedPosition(20.9, 1.5);
    controller.endLabelDrag();

    // Both must have moved straight down by the same 20px - never up, and
    // never by different amounts - regardless of which Point was tapped
    // first when each dimension was created.
    const draggedA = Offset(418, 270);
    const draggedB = Offset(818, 270);
    expect(dimensionLabelAt(controller, transform, anchorA, 5), isNull);
    expect(dimensionLabelAt(controller, transform, anchorB, 5), isNull);
    expect(dimensionLabelAt(controller, transform, draggedA, 5), idA);
    expect(dimensionLabelAt(controller, transform, draggedB, 5), idB);
  });

  test(
      'P52 bug fix: setLinearOffsetDistance flows through constraintOverlayItems as '
      'sketchLocalOffsetDistance for a confirmed DistanceConstraint, camera-independent unlike '
      'labelOffset', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    controller.tapGhost('length');
    await controller.confirmGhostValue('length', 25.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    final beforeItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintLinearDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(beforeItem.sketchLocalOffsetDistance, isNull);
    expect(controller.labelPlacementFor(constraintId)?.offset, isNull);

    controller.setLabelPlacementForTesting(constraintId, DimensionLabelPlacement(offset: 3.5));

    final afterItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintLinearDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(afterItem.sketchLocalOffsetDistance, 3.5);
    expect(controller.labelPlacementFor(constraintId)?.offset, 3.5);
  });

  test(
      'bug fix (on-device feedback: "the linear dimension only moves left/right"): '
      'setLinearAlongOffset flows through constraintOverlayItems as sketchLocalAlongOffset for a '
      'confirmed DistanceConstraint', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    controller.tapGhost('length');
    await controller.confirmGhostValue('length', 25.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    final beforeItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintLinearDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(beforeItem.sketchLocalAlongOffset, isNull);
    expect(controller.labelPlacementFor(constraintId)?.along, isNull);

    controller.setLabelPlacementForTesting(constraintId, DimensionLabelPlacement(along: 4.0));

    final afterItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintLinearDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(afterItem.sketchLocalAlongOffset, 4.0);
    expect(controller.labelPlacementFor(constraintId)?.along, 4.0);
  });

  test(
      'bug fix (on-device feedback: "radius and diameter dimensions are locked a set distance '
      'from the arc or circle - I should be able to move them anywhere"): setRadialLegLength '
      'flows through constraintOverlayItems as sketchLocalLegLength for a confirmed radial '
      'DistanceConstraint, camera-independent unlike labelOffset', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));
    await controller.confirmGhostValue('radius', 5.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    final beforeItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintRadialDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(beforeItem.sketchLocalLegLength, isNull);
    expect(controller.labelPlacementFor(constraintId)?.leg, isNull);

    controller.setLabelPlacementForTesting(constraintId, DimensionLabelPlacement(leg: 12.0));

    final afterItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintRadialDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(afterItem.sketchLocalLegLength, 12.0);
    expect(controller.labelPlacementFor(constraintId)?.leg, 12.0);
  });

  test(
      'bug fix (on-device feedback: "dimensions should match technical drawing conventions"): '
      'setAngleArcRadius flows through constraintOverlayItems as sketchLocalArcRadius for a '
      'confirmed AngleConstraint', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 10);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1); // horizontal line, away from its own midpoint
    await controller.handleCanvasTap(0.1, 8); // vertical line, away from its own midpoint
    await controller.confirmGhostValue('angle', 90.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is AngleConstraintDto).key;

    final beforeItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintAngleDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(beforeItem.sketchLocalArcRadius, isNull);
    expect(controller.labelPlacementFor(constraintId)?.radius, isNull);

    controller.setLabelPlacementForTesting(constraintId, DimensionLabelPlacement(radius: 2.5));

    final afterItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintAngleDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(afterItem.sketchLocalArcRadius, 2.5);
    expect(controller.labelPlacementFor(constraintId)?.radius, 2.5);
  });

  test(
      'bug fix (same class as linear dimension\'s own along-offset fix): setAngleAlongOffset '
      'flows through constraintOverlayItems as sketchLocalAlongOffset for a confirmed '
      'AngleConstraint', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 10);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1); // horizontal line, away from its own midpoint
    await controller.handleCanvasTap(0.1, 8); // vertical line, away from its own midpoint
    await controller.confirmGhostValue('angle', 90.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is AngleConstraintDto).key;

    final beforeItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintAngleDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(beforeItem.sketchLocalAlongOffset, isNull);
    expect(controller.labelPlacementFor(constraintId)?.along, isNull);

    controller.setLabelPlacementForTesting(constraintId, DimensionLabelPlacement(along: 1.5));

    final afterItem = controller
        .constraintOverlayItems()
        .whereType<ConstraintAngleDimensionItem>()
        .singleWhere((i) => i.constraintId == constraintId);
    expect(afterItem.sketchLocalAlongOffset, 1.5);
    expect(controller.labelPlacementFor(constraintId)?.along, 1.5);
  });

  test(
      'bug fix (on-device feedback: "when zooming in and out, the dimensions should not move '
      'relative to the geometry"): labelOffsetForZoom rescales a raw screen-pixel offset recorded '
      'at one pixelsPerUnit back to the same effective sketch-local vector at a different one',
      () {
    controller.beginLabelDrag('c0');
    controller.updateLabelDrag(const Offset(20, 0), 10.0); // 2.0 sketch units at 10 px/unit
    controller.endLabelDrag();

    expect(controller.labelOffsetFor('c0'), const Offset(20, 0));
    // Same pixelsPerUnit it was recorded at - unchanged.
    expect(controller.labelOffsetForZoom('c0', 10.0), const Offset(20, 0));
    // Zoomed in 2x since the drag - the same 2.0 sketch-unit offset is now
    // 40px, not still 20px (the pre-fix bug: it used to stay a fixed 20px
    // regardless of zoom, silently drifting relative to the geometry).
    expect(controller.labelOffsetForZoom('c0', 20.0), const Offset(40, 0));
    // Zoomed out 4x - correspondingly smaller.
    expect(controller.labelOffsetForZoom('c0', 2.5), const Offset(5, 0));
  });

  test(
      'labelOffsetForZoom falls back to the raw, unscaled offset when there is no recorded zoom '
      'reference yet (e.g. a label offset written before this fix shipped, or via the embedded 3D '
      'viewport\'s own fallback drag path, which passes no pixelsPerUnit)', () {
    controller.beginLabelDrag('c0');
    controller.updateLabelDrag(const Offset(15, 5)); // no pixelsPerUnit passed
    controller.endLabelDrag();

    expect(controller.labelOffsetForZoom('c0', 999.0), const Offset(15, 5));
  });

  test('updateLabelDrag sums successive deltas onto the offset', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    controller.tapGhost('length');
    await controller.confirmGhostValue('length', 25.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    controller.beginLabelDrag(constraintId);
    controller.updateLabelDrag(const Offset(5, 3));
    controller.updateLabelDrag(const Offset(-2, 7));

    expect(controller.labelOffsetFor(constraintId), const Offset(3, 10));
  });

  test('endLabelDrag retains the accumulated offset and clears draggingLabelId', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    controller.tapGhost('length');
    await controller.confirmGhostValue('length', 25.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    controller.beginLabelDrag(constraintId);
    controller.updateLabelDrag(const Offset(12, -4));
    controller.endLabelDrag();

    expect(controller.draggingLabelId, isNull);
    expect(controller.labelOffsetFor(constraintId), const Offset(12, -4));
  });

  test(
      'P44c bug fix: beginLabelDrag and endLabelDrag both notify listeners, so a widget-prop-driven '
      'consumer (PartViewport.isDraggingConstraintLabel) sees the grab/drop immediately - on-device '
      'feedback: "when I try to grab a constraint glyph, nothing happens" traced to this being missing',
      () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    controller.tapGhost('length');
    await controller.confirmGhostValue('length', 25.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    var notifyCount = 0;
    controller.addListener(() => notifyCount++);

    controller.beginLabelDrag(constraintId);
    expect(notifyCount, greaterThan(0), reason: 'beginLabelDrag must notify so isDraggingConstraintLabel flips');

    notifyCount = 0;
    controller.endLabelDrag();
    expect(notifyCount, greaterThan(0), reason: 'endLabelDrag must notify so isDraggingConstraintLabel flips back');
  });

  test('closedProfileFills is populated with the ordered loop once a chain closes', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    expect(controller.closedProfileFills, isEmpty);

    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(5, 5);
    expect(controller.closedProfileFills, isEmpty); // still open

    controller.cursorX = 0.1;
    controller.cursorY = 0.1;
    await controller.handleCanvasTap(0.1, 0.1); // closes the loop

    expect(controller.closedProfileFills, hasLength(1));
    expect(controller.closedProfileFills.single.pointIds, hasLength(3));
    // Bug fix: the origin itself is no longer one of the loop's own Points
    // (see SketchController._pointIdAt's own doc comment) - it sits
    // alongside the loop, merely coincident with one of its vertices, so
    // it's excluded from this comparison.
    expect(
      controller.closedProfileFills.single.pointIds.toSet(),
      controller.points.keys.where((id) => id != controller.originPointId).toSet(),
    );
  });

  test(
    'closedProfileFills is populated for a standalone Circle profile (bug fix: '
    'a >= 3 point-count filter previously dropped every Circle, which is reported '
    'as exactly 2 points)',
    () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 0);

      expect(controller.closedProfileFills, hasLength(1));
      expect(controller.closedProfileFills.single.pointIds, hasLength(2));
    },
  );

  test(
    'P35/P45: availableConstraintOptions offers Radius and Diameter for a lone Circle with no '
    'dimension yet, and addRadiusDimensionFor jumps straight into Dimension mode with it '
    'pre-picked and the matching ghost pre-activated',
    () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 0);
      final circleId = controller.circles.keys.single;

      controller.selectEntity(SketchSelection(kind: SelectionKind.circle, id: circleId));
      final options = controller.availableConstraintOptions;
      expect(options, hasLength(2));
      expect(options.map((o) => o.type), [ConstraintOptionType.radius, ConstraintOptionType.diameter]);

      await controller.applyConstraintOption(ConstraintOptionType.radius);

      expect(controller.mode, SketchMode.dimension);
      expect(controller.dimensionSelection, hasLength(1));
      expect(controller.dimensionSelection.single.kind, SelectionKind.circle);
      expect(controller.dimensionSelection.single.id, circleId);
      expect(controller.ghosts, isNotEmpty);
      expect(controller.activeGhostKey, 'radius');
    },
  );

  test(
    'P45: applyConstraintOption(diameter) jumps into Dimension mode with the diameter ghost '
    'pre-activated instead of radius',
    () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 0);
      final circleId = controller.circles.keys.single;

      controller.selectEntity(SketchSelection(kind: SelectionKind.circle, id: circleId));
      await controller.applyConstraintOption(ConstraintOptionType.diameter);

      expect(controller.mode, SketchMode.dimension);
      expect(controller.activeGhostKey, 'diameter');
    },
  );

  test('closedProfileFills reverts to empty once the loop is broken by deleting a line', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(5, 5);
    controller.cursorX = 0.1;
    controller.cursorY = 0.1;
    await controller.handleCanvasTap(0.1, 0.1); // closes the loop
    expect(controller.closedProfileFills, isNotEmpty);

    controller.exitToSelectMode();
    final lineToDelete = controller.lines.keys.first; // the (0, 0)-(5, 0) edge

    // Away from the line's midpoint (2.5, 0) - see the deleteSelected line
    // test above for why.
    await controller.handleCanvasTap(4, 0.1);
    expect(controller.selection!.id, lineToDelete);

    await controller.deleteSelected();

    expect(controller.closedProfileFills, isEmpty);
  });

  test(
      'Bug fix: profileBranchPointIds surfaces the T-junction Point when a third Line lands on an '
      'existing closed-loop corner, so a visually-closed shape shows why it is not picked up as a '
      'profile', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(5, 5);
    controller.cursorX = 0.1;
    controller.cursorY = 0.1;
    await controller.handleCanvasTap(0.1, 0.1); // closes the triangle at (0, 0)
    expect(controller.closedProfileFills, isNotEmpty);
    expect(controller.profileBranchPointIds, isEmpty);

    final corner = controller.lines.values
        .map((l) => l.startPointId)
        .toSet()
        .intersection(controller.lines.values.map((l) => l.endPointId).toSet())
        .first;
    final cornerPoint = controller.points[corner]!;

    // A third Line landing on that same corner (not a new, separate Point)
    // makes it a real T-junction - three non-construction Lines meeting at
    // one Point - which correctly excludes the loop from closed-profile
    // detection, unlike the earlier "closing an open chain" case.
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(cornerPoint.x, cornerPoint.y);
    await controller.handleCanvasTap(10, 10);

    expect(controller.closedProfileFills, isEmpty);
    expect(controller.profileBranchPointIds, contains(corner));
  });

  test('ensureSketch tracks the real backend origin Point at (0, 0)', () {
    expect(controller.originPointId, isNotNull);
    final origin = controller.points[controller.originPointId];
    expect(origin, isNotNull);
    expect(origin!.x, 0);
    expect(origin.y, 0);
  });

  test('ensureSketch also exposes the Sketch\'s plane', () {
    expect(controller.plane, 'XY');
  });

  test(
      'bug fix (on-device feedback: "no entity should be able to use the origin point as one of '
      'its points - there should be a new point with a coincidence constraint created when a '
      'point is dropped on the origin, otherwise the user can\'t decouple the entity from the '
      'origin"): tapping within the snap radius of the origin creates a new, distinct Point tied '
      'to it by a CoincidentConstraint, not a direct reuse of the origin\'s own id', () async {
    controller.selectDrawTool(SketchTool.line);

    await controller.handleCanvasTap(0.1, 0.1);

    expect(controller.chainFirstPointId, isNot(controller.originPointId));
    expect(controller.points.length, 2); // the origin, plus a new Point coincident with it
    expect(controller.errorMessage, isNull);
    // Bug fix: the new Point is created exactly on the origin ((0, 0), not
    // the raw (0.1, 0.1) tap it snapped from) - see
    // SketchController._createPointCoincidentWithExisting's own doc
    // comment for why leaving it merely *near* the origin (a small
    // solve away from actually satisfying its own fresh
    // CoincidentConstraint) reliably collapsed a freshly-placed Polygon
    // to a single point.
    final newPoint = controller.points[controller.chainFirstPointId]!;
    expect(newPoint.x, 0);
    expect(newPoint.y, 0);
  });

  test(
      'a line placed with both taps within the origin\'s snap radius gets two distinct, '
      'newly-created Points, each individually coincident with the origin - never the origin\'s '
      'own id, and never each other\'s (same fix as above)', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    final startId = controller.chainFirstPointId;
    expect(startId, isNot(controller.originPointId));

    // Still hovering the origin for the second tap of the same segment.
    await controller.handleCanvasTap(0, 0);

    expect(controller.lines.length, 1);
    final line = controller.lines.values.first;
    expect(line.startPointId, startId);
    expect(line.endPointId, isNot(startId));
    expect(line.endPointId, isNot(controller.originPointId));
    expect(controller.errorMessage, isNull);
  });

  test(
      'bug fix: placing a Circle centred on the origin creates a new, distinct centre Point tied '
      'to the origin by a real CoincidentConstraint (rolled out via _pointIdAt to every '
      'tap-to-place tool, not just the standalone Point tool)', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0.1, 0.1); // within snap radius of the origin
    final centerId = controller.circleCenterPointId;
    expect(centerId, isNot(controller.originPointId));

    await controller.handleCanvasTap(5, 0);

    final circle = controller.circles.values.single;
    expect(circle.centerPointId, centerId);
    final coincidentToOrigin = controller.constraints.values
        .whereType<CoincidentConstraintDto>()
        .where((c) => c.pointAId == controller.originPointId || c.pointBId == controller.originPointId)
        .toList();
    expect(coincidentToOrigin, hasLength(1));
    expect(
      {coincidentToOrigin.single.pointAId, coincidentToOrigin.single.pointBId},
      {centerId, controller.originPointId},
    );
  });

  test('a circle cannot be completed with a zero radius - tapping back on the centre is rejected', () async {
    // Feedback round: the second tap now only ever measures a *distance*
    // from the centre (see SketchController._clickCircleTool's own doc
    // comment) - there is no more point-snap/reuse-avoidance step to test
    // here, so tapping back on the exact centre position is simply a
    // zero-radius circle, rejected outright rather than silently falling
    // back to some other nearby Point the way a Line's second tap does.
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0); // center snaps to the origin
    // Bug fix (on-device feedback: "no entity should be able to use the
    // origin point as one of its points"): a new, distinct centre Point
    // coincident with the origin now, not the origin's own id directly.
    expect(controller.circleCenterPointId, isNot(controller.originPointId));

    // Still hovering the origin for the radius tap.
    await controller.handleCanvasTap(0, 0);

    expect(controller.circles.length, 0);
    expect(controller.circleInProgress, isFalse);
    expect(controller.errorMessage, isNotNull);
  });

  test('moveCursorRelative sensitivity scales inversely with zoom', () {
    controller.cursorX = 0;
    controller.cursorY = 0;
    controller.moveCursorRelative(100, 0, 1);
    final atDefaultZoom = controller.cursorX;

    controller.cursorX = 0;
    controller.moveCursorRelative(100, 0, 2);
    final atDoubleZoom = controller.cursorX;

    controller.cursorX = 0;
    controller.moveCursorRelative(100, 0, 0.5);
    final atHalfZoom = controller.cursorX;

    // Zoomed in (zoom 2): same drag covers less sketch-space.
    expect(atDoubleZoom, closeTo(atDefaultZoom / 2, 1e-9));
    // Zoomed out (zoom 0.5): same drag covers more sketch-space.
    expect(atHalfZoom, closeTo(atDefaultZoom * 2, 1e-9));
  });

  group('clampCursorToCanvas', () {
    const canvasSize = Size(400, 300);

    test('in-bounds input is returned unchanged', () {
      const candidate = Offset(200, 150);
      expect(clampCursorToCanvas(candidate, canvasSize), candidate);
    });

    test('escaping left (dx < 0) snaps to the canvas centre', () {
      final result = clampCursorToCanvas(const Offset(-1, 150), canvasSize);
      expect(result, const Offset(200, 150));
    });

    test('escaping right (dx > width) snaps to the canvas centre', () {
      final result = clampCursorToCanvas(const Offset(401, 150), canvasSize);
      expect(result, const Offset(200, 150));
    });

    test('escaping up (dy < 0) snaps to the canvas centre', () {
      final result = clampCursorToCanvas(const Offset(200, -1), canvasSize);
      expect(result, const Offset(200, 150));
    });

    test('escaping down (dy > height) snaps to the canvas centre', () {
      final result = clampCursorToCanvas(const Offset(200, 301), canvasSize);
      expect(result, const Offset(200, 150));
    });

    test('points exactly on the boundary count as in-bounds', () {
      expect(clampCursorToCanvas(const Offset(0, 0), canvasSize), const Offset(0, 0));
      expect(clampCursorToCanvas(const Offset(400, 0), canvasSize), const Offset(400, 0));
      expect(clampCursorToCanvas(const Offset(0, 300), canvasSize), const Offset(0, 300));
      expect(clampCursorToCanvas(const Offset(400, 300), canvasSize), const Offset(400, 300));
    });
  });

  test('moveCursorRelative never clamps/resets, even across many consecutive calls (bug-fix '
      'round 2: doing so here, rather than only at a fresh gesture start, is what caused the '
      'cursor to visibly teleport to centre mid-drag during active RTS panning)', () {
    // originScreen at the canvas centre, 10px/unit - a cursor more than 20
    // sketch-units off in X escapes a 400-wide canvas (200px either side).
    const transform = ViewTransform(pixelsPerUnit: 10, originScreen: Offset(200, 150));
    const canvasSize = Size(400, 300);
    controller.cursorX = 0;
    controller.cursorY = 0;

    controller.moveCursorRelative(5000, 0, 1);
    // touchSensitivity (0.05) * 5000 = 250 sketch units - genuinely off-canvas
    // now, and that's fine; it isn't yanked back.
    expect(controller.cursorX, closeTo(250, 1e-9));
    expect(controller.isCursorVisible(canvasSize, transform), isFalse);

    // A second, further delta - simulating the same continuous drag - must
    // keep accumulating normally, not snap back to centre just because the
    // cursor was already off-canvas from the previous call.
    controller.moveCursorRelative(100, 0, 1);
    expect(controller.cursorX, closeTo(255, 1e-9));
  });

  group('resetCursorToCentreIfHidden', () {
    const transform = ViewTransform(pixelsPerUnit: 10, originScreen: Offset(200, 150));
    const canvasSize = Size(400, 300);

    test('resets an off-canvas cursor to canvas centre', () {
      controller.cursorX = 1000;
      controller.cursorY = 0;

      controller.resetCursorToCentreIfHidden(canvasSize, transform);

      final screen = transform.sketchToScreen(controller.cursorX, controller.cursorY);
      expect(screen.dx, closeTo(200, 1e-9));
      expect(screen.dy, closeTo(150, 1e-9));
    });

    test('leaves an on-canvas cursor untouched', () {
      controller.cursorX = 5;
      controller.cursorY = 5;

      controller.resetCursorToCentreIfHidden(canvasSize, transform);

      expect(controller.cursorX, 5);
      expect(controller.cursorY, 5);
    });
  });

  group('isCursorVisible', () {
    const transform = ViewTransform(pixelsPerUnit: 10, originScreen: Offset(200, 150));
    const canvasSize = Size(400, 300);

    test('is true for a cursor within canvas bounds', () {
      controller.cursorX = 0;
      controller.cursorY = 0;
      expect(controller.isCursorVisible(canvasSize, transform), isTrue);
    });

    test('is false once the cursor has drifted off-canvas', () {
      controller.cursorX = 1000;
      controller.cursorY = 0;
      expect(controller.isCursorVisible(canvasSize, transform), isFalse);
    });
  });

  test('hitRadiusForPixelsPerUnit grows the hit radius for small/zoomed-out geometry', () {
    final farZoomedOut = controller.hitRadiusForPixelsPerUnit(10);
    final zoomedIn = controller.hitRadiusForPixelsPerUnit(100);

    expect(farZoomedOut, greaterThan(zoomedIn));
    expect(zoomedIn, greaterThanOrEqualTo(SketchController.snapRadius));
  });

  test('a failed request surfaces a visible error message, not a silent failure', () async {
    final failingClient = MockClient((request) async => http.Response('boom', 500));
    final failingController = SketchController(api: SketchApiClient(httpClient: failingClient));

    await failingController.ensureSketch();

    expect(failingController.sketchId, isNull);
    expect(failingController.errorMessage, isNotNull);
    expect(failingController.busy, isFalse);
  });

  // --- Phase 6.2.2: Polygon tool ----------------------------------------------

  test('activeDrawGhost is null while only the polygon center is placed, then previews the full '
      'N-vertex outline once aiming the first vertex', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(4);
    await controller.handleCanvasTap(0, 0); // center
    expect(controller.polygonInProgress, isTrue);

    controller.cursorX = 0;
    controller.cursorY = 0;
    expect(controller.activeDrawGhost, isNull); // cursor exactly on center: no defined rotation

    controller.cursorX = 5;
    controller.cursorY = 0;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<PolygonGhost>());
    final polygon = ghost as PolygonGhost;
    expect(polygon.centerX, 0);
    expect(polygon.centerY, 0);
    expect(polygon.vertices.length, 4);
    expect(polygon.vertices[0].$1, closeTo(5, 1e-9));
    expect(polygon.vertices[0].$2, closeTo(0, 1e-9));
    // A square's opposite vertex, 180 degrees around.
    expect(polygon.vertices[2].$1, closeTo(-5, 1e-9));
    expect(polygon.vertices[2].$2, closeTo(0, 1e-9));
  });

  test('the polygon tool places center then first vertex across two taps, creating N Points, N edge '
      'Lines, N radial construction Lines, one real circumradius DistanceConstraint, N-1 '
      'EqualRadiusConstraint ties locking every vertex onto the same circle, and N-1 AngleConstraint '
      'ties locking every vertex\'s own central angle (feedback round: form is now locked, not '
      'free-floating)', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(5);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // first vertex - radius 10

    expect(controller.errorMessage, isNull);
    expect(controller.polygonInProgress, isFalse);
    // Bug fix (Polygon redesign - see app.sketch.models.Polygon's own
    // docstring): 5 edges plus 5 radial construction Lines (centre to
    // each vertex) - the radial Lines didn't exist before that redesign.
    expect(controller.lines.length, 10);
    // Bug fix: the origin, plus a new centre Point coincident with it (see
    // SketchController._pointIdAt's own doc comment), plus the 5 vertices.
    expect(
      controller.points.length,
      2 /* origin + centre */ + 5,
    );
    // No EqualLengthConstraint at all anymore - equal edge length follows
    // automatically from equal radii + equal central angles below, rather
    // than being separately asserted.
    expect(controller.constraints.values.whereType<EqualLengthConstraintDto>(), isEmpty);
    final distanceConstraints = controller.constraints.values.whereType<DistanceConstraintDto>().toList();
    expect(distanceConstraints.length, 1);
    expect(distanceConstraints.single.distance, closeTo(10, 1e-9));
    expect(controller.constraints.values.whereType<EqualRadiusConstraintDto>().length, 4);
    expect(controller.constraints.values.whereType<AngleConstraintDto>().length, 4);
  });

  test('a regular polygon survives a vertex drag - equal radii and equal edge lengths are preserved '
      '(feedback round: dragging used to destroy the shape)', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    // Away from the origin, so the shape isn't topologically grounded to it
    // and this fake backend's default dof: 0 doesn't make beginPointDrag
    // treat it as already fully pinned - see isPointPinned.
    await controller.handleCanvasTap(20, 20);
    await controller.handleCanvasTap(30, 20);
    controller.exitToSelectMode();
    // The circumradius DistanceConstraint's own two points are exactly the
    // center and the first vertex - the most direct way to identify either
    // one without guessing at Line ordering.
    final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    final vertexId = radiusConstraint.pointBId;

    expect(controller.beginPointDrag(vertexId), isTrue);
    controller.updatePointDrag(8, 6);
    await controller.endPointDrag();

    expect(controller.errorMessage, isNull);
  });

  test(
      'a Polygon edge drag is redirected to a vertex drag on its own start Point, not a '
      'rigid-body line drag (bug fix: independently PATCHing both endpoints used to fight the '
      "equal-radius chain and break the shape - see beginLineDrag)", () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(20, 20);
    await controller.handleCanvasTap(30, 20);
    controller.exitToSelectMode();

    final polygon = controller.polygons.values.single;
    final edgeLineId = polygon.lineIds.first;
    final edgeLine = controller.lines[edgeLineId]!;

    expect(controller.beginLineDrag(edgeLineId), isTrue);

    expect(controller.draggingPointId, edgeLine.startPointId);
    expect(controller.draggingLineId, isNull);
    controller.dropGrabbedEntity(); // clean up the started drag for this assertion-only test.
  });

  test(
      'dragging a Polygon edge (via the beginLineDrag redirect) is clamped by a confirmed '
      'circumradius dimension the same way dragging its vertex directly is - the dimension '
      'drives, reached through the edge-drag entry point too', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(20, 20); // center
    await controller.handleCanvasTap(30, 20); // first vertex - radius 10

    final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    // Confirming first, same as task #94's own test - see its doc comment
    // for why only the confirmed case resizes deterministically against
    // this fake backend (a still-provisional radius relies on a real
    // constraint solve to reflow the *other* vertices, which this fake
    // doesn't simulate - see updateConstraintValue's own polygon-scaling
    // special case below instead).
    controller.selectConstraint(radiusConstraint.id);
    await controller.updateSelectedConstraintValue(10);
    controller.exitToSelectMode();

    final polygon = controller.polygons.values.single;
    final edgeLineId = polygon.lineIds.first;
    final edgeLine = controller.lines[edgeLineId]!;
    final startVertex = controller.points[edgeLine.startPointId]!;
    controller.cursorX = startVertex.x;
    controller.cursorY = startVertex.y;

    expect(controller.beginLineDrag(edgeLineId), isTrue);
    controller.updatePointDrag(45, 20); // 25 units from the (20, 20) center
    await controller.endPointDrag();

    expect(controller.errorMessage, isNull);
    final updatedRadiusConstraint =
        controller.constraints.values.whereType<DistanceConstraintDto>().single;
    // The confirmed dimension drives: the radius stays 10, not the dragged 25.
    expect(updatedRadiusConstraint.distance, closeTo(10, 1e-6));

    final center = controller.points[polygon.centerPointId]!;
    for (final id in polygon.vertexPointIds) {
      final vertex = controller.points[id]!;
      final radius = math.sqrt(math.pow(vertex.x - center.x, 2) + math.pow(vertex.y - center.y, 2));
      expect(radius, closeTo(10, 1e-6));
    }
  });

  test(
      'dragging a Polygon vertex is clamped by its confirmed circumradius dimension: the '
      'polygon rotates but its size stays driven by the dimension', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(20, 20); // center
    await controller.handleCanvasTap(30, 20); // first vertex - radius 10

    final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    final vertexId = radiusConstraint.pointBId;
    // Confirming the radius dimension first (mirrors a user having already
    // set it via the dimension-ghost flow) clears `provisional`, which is
    // exactly the state where a plain point drag used to just fight the
    // now-real DistanceConstraint back to the old radius.
    controller.selectConstraint(radiusConstraint.id);
    await controller.updateSelectedConstraintValue(10);
    controller.exitToSelectMode();

    // Origin cursor set to the vertex's own current position first, so
    // updatePointDrag's (x, y) argument below lands the vertex at exactly
    // that absolute sketch-space position (see [updatePointDrag]'s own doc
    // comment: it moves the Point by the *delta* from this origin cursor,
    // not directly to (x, y)).
    final startVertex = controller.points[vertexId]!;
    controller.cursorX = startVertex.x;
    controller.cursorY = startVertex.y;
    expect(controller.beginPointDrag(vertexId), isTrue);
    controller.updatePointDrag(35, 20); // 15 units from the (20, 20) center
    await controller.endPointDrag();

    expect(controller.errorMessage, isNull);
    final updatedRadiusConstraint =
        controller.constraints.values.whereType<DistanceConstraintDto>().single;
    // The drag tried to grow the circumradius from 10 to 15 - the dimension clamps it.
    expect(updatedRadiusConstraint.distance, closeTo(10, 1e-6));

    final center = controller.points[controller.polygons.values.single.centerPointId]!;
    for (final id in controller.polygons.values.single.vertexPointIds) {
      final vertex = controller.points[id]!;
      final radius = math.sqrt(math.pow(vertex.x - center.x, 2) + math.pow(vertex.y - center.y, 2));
      expect(radius, closeTo(10, 1e-6));
    }
  });

  test(
      'a confirmed circumscribed reference-circle dimension clamps the polygon size while a '
      'vertex is dragged', () async {
    controller.togglePolygonReferenceCircles();
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(5);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // first vertex - radius 10

    final polygon = controller.polygons.values.single;
    final circle = controller.circles[polygon.circumscribedCircleId]!;
    final radiusConstraint = controller.constraints.values
        .whereType<DistanceConstraintDto>()
        .firstWhere((c) => c.pointAId == circle.centerPointId && c.pointBId == circle.radiusPointId);
    controller.selectConstraint(radiusConstraint.id);
    await controller.updateSelectedConstraintValue(10);
    controller.exitToSelectMode();

    final vertexId = polygon.vertexPointIds[0];
    final startVertex = controller.points[vertexId]!;
    controller.cursorX = startVertex.x;
    controller.cursorY = startVertex.y;
    expect(controller.beginPointDrag(vertexId), isTrue);
    controller.updatePointDrag(20, 0); // would be radius 20
    await controller.endPointDrag();

    expect(controller.errorMessage, isNull);
    final center = controller.points[polygon.centerPointId]!;
    for (final id in polygon.vertexPointIds) {
      final vertex = controller.points[id]!;
      final radius = math.sqrt(math.pow(vertex.x - center.x, 2) + math.pow(vertex.y - center.y, 2));
      expect(radius, closeTo(10, 1e-6));
    }
    for (final c in controller.constraints.values.whereType<DistanceConstraintDto>()) {
      if (!c.provisional) expect(c.distance, closeTo(10, 1e-6));
    }
  });

  test(
      'bug fix: dragging a Polygon vertex while its circumradius is still provisional does not '
      'silently confirm the dimension (a plain drag already resizes it correctly via the '
      'equal-radius chain - confirming it on every drag used to over-constrain the sketch the '
      'moment a second dimension, e.g. an across-flats one, was added on top)', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(20, 20); // center
    await controller.handleCanvasTap(30, 20); // first vertex - radius 10
    controller.exitToSelectMode();

    final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    expect(radiusConstraint.provisional, isTrue);
    final vertexId = radiusConstraint.pointBId;

    final startVertex = controller.points[vertexId]!;
    controller.cursorX = startVertex.x;
    controller.cursorY = startVertex.y;
    expect(controller.beginPointDrag(vertexId), isTrue);
    controller.updatePointDrag(38, 20);
    await controller.endPointDrag();

    expect(controller.errorMessage, isNull);
    expect(
      controller.constraints.values.whereType<DistanceConstraintDto>().single.provisional,
      isTrue,
      reason: 'a provisional radius drag must not confirm the dimension',
    );
    expect(
      backend.requestLog.any((r) => r.startsWith('PATCH') && r.contains('/constraints/')),
      isFalse,
      reason: 'a provisional radius drag must never PATCH the circumradius constraint at all',
    );
  });

  test(
      'togglePolygonReferenceCircles flips createPolygonReferenceCircles, reflected in the next '
      'ghost preview', () async {
    expect(controller.createPolygonReferenceCircles, isFalse);
    controller.selectDrawTool(SketchTool.polygon);
    await controller.handleCanvasTap(0, 0);
    controller.cursorX = 5;
    controller.cursorY = 0;
    expect((controller.activeDrawGhost as PolygonGhost).showGuideCircles, isFalse);

    controller.togglePolygonReferenceCircles();

    expect(controller.createPolygonReferenceCircles, isTrue);
    expect((controller.activeDrawGhost as PolygonGhost).showGuideCircles, isTrue);
  });

  test(
      'Fix #7: a placed polygon is tracked in controller.polygons so its guide circles can keep '
      'rendering after placement, and undo removes the tracking entry', () async {
    expect(controller.polygons, isEmpty);

    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(5);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);

    expect(controller.polygons, hasLength(1));
    final polygon = controller.polygons.values.single;
    expect(polygon.centerPointId, isNotEmpty);
    expect(polygon.vertexPointIds, hasLength(5));

    await controller.undo();

    expect(controller.polygons, isEmpty);
  });

  test(
      'bug fix (on-device feedback: "the 2 construction circles should be drawn and visible to the '
      'user to dimension and use in the sketch - at the moment they are not shown after placing '
      'the polygon"): with createPolygonReferenceCircles toggled on, placing a Polygon also '
      'creates two real, selectable Circles in controller.circles, and undo removes them too',
      () async {
    expect(controller.createPolygonReferenceCircles, isFalse, reason: 'off by default');
    controller.togglePolygonReferenceCircles();
    expect(controller.circles, isEmpty);

    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);

    final polygon = controller.polygons.values.single;
    expect(polygon.circumscribedCircleId, isNotNull);
    expect(polygon.inscribedCircleId, isNotNull);
    expect(controller.circles.keys, containsAll([polygon.circumscribedCircleId, polygon.inscribedCircleId]));

    final circumscribed = controller.circles[polygon.circumscribedCircleId]!;
    expect(circumscribed.centerPointId, polygon.centerPointId);
    expect(circumscribed.radiusPointId, polygon.vertexPointIds[0]);
    // Every cardinal Point must have actually been fetched into
    // controller.points, not just referenced by id.
    for (final id in circumscribed.cardinalPointIds) {
      expect(controller.points.containsKey(id), isTrue);
    }

    final inscribed = controller.circles[polygon.inscribedCircleId]!;
    expect(inscribed.centerPointId, polygon.centerPointId);
    final inscribedRadiusPoint = controller.points[inscribed.radiusPointId];
    expect(inscribedRadiusPoint, isNotNull);
    final center = controller.points[polygon.centerPointId]!;
    final actualInradius = math.sqrt(
      math.pow(inscribedRadiusPoint!.x - center.x, 2) + math.pow(inscribedRadiusPoint.y - center.y, 2),
    );
    expect(actualInradius, closeTo(10.0 * math.cos(math.pi / 6), 1e-6));

    await controller.undo();

    expect(controller.circles.keys, isNot(containsAll([polygon.circumscribedCircleId, polygon.inscribedCircleId])));
  });

  test(
      'createPolygonReferenceCircles off (the default) creates a Polygon with no reference '
      'circles at all', () async {
    expect(controller.createPolygonReferenceCircles, isFalse);

    controller.selectDrawTool(SketchTool.polygon);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);

    final polygon = controller.polygons.values.single;
    expect(polygon.circumscribedCircleId, isNull);
    expect(polygon.inscribedCircleId, isNull);
    expect(controller.circles, isEmpty);
  });

  test(
      'bug fix (on-device feedback: "when dragging a polygon with the reference circles in place, '
      'the drag does not behave as desired (jumpy and bad solving)... reference circles not being '
      'considered as a part of the polygon closed profile"): dragging a vertex keeps the inscribed '
      'circle live-tracking its own tangent position throughout the closed-form drag, instead of '
      'staying frozen at its pre-drag position until an unrelated later solve catches it up',
      () async {
    controller.togglePolygonReferenceCircles();
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(0, 0); // centre
    await controller.handleCanvasTap(10, 0); // first vertex - radius 10
    controller.exitToSelectMode();
    final polygon = controller.polygons.values.single;
    final inscribed = controller.circles[polygon.inscribedCircleId]!;
    final inscribedBefore = controller.points[inscribed.radiusPointId]!;

    backend.requestLog.clear();
    final vertex0 = controller.points[polygon.vertexPointIds[0]]!;
    controller.cursorX = vertex0.x;
    controller.cursorY = vertex0.y;
    expect(controller.beginPointDrag(polygon.vertexPointIds[0]), isTrue);
    // Resize to radius 20, rotated 90 degrees.
    await controller.updatePointDrag(0, 20);

    expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse,
        reason: 'the closed-form path never needs to solve anything');
    final center = controller.points[polygon.centerPointId]!;
    final inscribedAfter = controller.points[inscribed.radiusPointId]!;
    final actualInradius = math.sqrt(
      math.pow(inscribedAfter.x - center.x, 2) + math.pow(inscribedAfter.y - center.y, 2),
    );
    expect(actualInradius, closeTo(20.0 * math.cos(math.pi / 6), 1e-6),
        reason: 'the inscribed circle must resize live along with the vertex drag, not lag behind it');
    // Tangent to the first edge (vertex0-vertex1), i.e. in the direction of
    // that edge's own midpoint from centre - vertex0 is now at (0, 20)
    // (base angle pi/2), so the first edge's midpoint direction is
    // pi/2 + pi/6 = 2*pi/3.
    final expectedAngle = math.pi / 2 + math.pi / 6;
    expect(inscribedAfter.x, closeTo(actualInradius * math.cos(expectedAngle), 1e-6));
    expect(inscribedAfter.y, closeTo(actualInradius * math.sin(expectedAngle), 1e-6));
    expect(
      math.sqrt(math.pow(inscribedAfter.x - inscribedBefore.x, 2) + math.pow(inscribedAfter.y - inscribedBefore.y, 2)),
      greaterThan(1.0),
      reason: 'sanity check: the inscribed radius Point actually moved, this is not a no-op fixture',
    );
  });

  test(
      'bug fix: a confirmed dimension on the inscribed reference circle acts as a driving dimension '
      'and holds the circle at its confirmed size while dragging a polygon vertex, instead of being '
      'silently overwritten by the live tangent-circle formula', () async {
    controller.togglePolygonReferenceCircles();
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(0, 0); // centre
    await controller.handleCanvasTap(10, 0); // first vertex - radius 10
    controller.exitToSelectMode();
    final polygon = controller.polygons.values.single;
    final inscribed = controller.circles[polygon.inscribedCircleId]!;

    final inscribedConstraintId =
        controller.constraints.values.whereType<DistanceConstraintDto>().firstWhere((c) =>
            (c.pointAId == inscribed.centerPointId && c.pointBId == inscribed.radiusPointId) ||
            (c.pointAId == inscribed.radiusPointId && c.pointBId == inscribed.centerPointId)).id;
    final inscribedConstraint = controller.constraints[inscribedConstraintId] as DistanceConstraintDto;
    final confirmedInradius = inscribedConstraint.distance;
    controller.constraints[inscribedConstraintId] = DistanceConstraintDto(
      id: inscribedConstraint.id,
      pointAId: inscribedConstraint.pointAId,
      pointBId: inscribedConstraint.pointBId,
      distance: inscribedConstraint.distance,
      provisional: false,
    );

    backend.requestLog.clear();
    final vertex0 = controller.points[polygon.vertexPointIds[0]]!;
    controller.cursorX = vertex0.x;
    controller.cursorY = vertex0.y;
    expect(controller.beginPointDrag(polygon.vertexPointIds[0]), isTrue);
    // Resize to radius 20 - the inscribed circle must NOT resize to match.
    await controller.updatePointDrag(0, 20);
    await controller.endPointDrag();

    expect(
      backend.requestLog.any((r) => r.contains('/constraints/$inscribedConstraintId')),
      isFalse,
      reason: 'a confirmed reference-circle dimension must never be PATCHed by a vertex drag',
    );
    final center = controller.points[polygon.centerPointId]!;
    final inscribedAfter = controller.points[inscribed.radiusPointId]!;
    final actualInradius = math.sqrt(
      math.pow(inscribedAfter.x - center.x, 2) + math.pow(inscribedAfter.y - center.y, 2),
    );
    expect(actualInradius, closeTo(confirmedInradius, 1e-6),
        reason: 'the confirmed dimension must drive/clamp the inscribed circle\'s size, not the '
            'live vertex-drag formula');
    // The circle should still rotate to stay tangent to the moved edge.
    final expectedAngle = math.pi / 2 + math.pi / 6;
    expect(inscribedAfter.x, closeTo(actualInradius * math.cos(expectedAngle), 1e-6));
    expect(inscribedAfter.y, closeTo(actualInradius * math.sin(expectedAngle), 1e-6));
  });

  test(
      'the inscribed circle also translates correctly when dragging the Polygon\'s own centre, same '
      'as every vertex', () async {
    controller.togglePolygonReferenceCircles();
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(20, 20); // centre, off the origin
    await controller.handleCanvasTap(30, 20); // first vertex - radius 10
    controller.exitToSelectMode();
    final polygon = controller.polygons.values.single;
    final inscribed = controller.circles[polygon.inscribedCircleId]!;
    final inscribedBefore = controller.points[inscribed.radiusPointId]!;

    backend.requestLog.clear();
    final center0 = controller.points[polygon.centerPointId]!;
    controller.cursorX = center0.x;
    controller.cursorY = center0.y;
    expect(controller.beginPointDrag(polygon.centerPointId), isTrue);
    await controller.updatePointDrag(center0.x + 5, center0.y + 7);

    expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
    final inscribedAfter = controller.points[inscribed.radiusPointId]!;
    expect(inscribedAfter.x, closeTo(inscribedBefore.x + 5, 1e-6));
    expect(inscribedAfter.y, closeTo(inscribedBefore.y + 7, 1e-6));
  });

  test('a placed polygon drops out of controller.polygons once one of its Points is deleted',
      () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(4);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    expect(controller.polygons, hasLength(1));

    final vertexId = controller.polygons.values.single.vertexPointIds.first;
    controller.exitToSelectMode();
    final vertex = controller.points[vertexId]!;
    await controller.handleCanvasTap(vertex.x, vertex.y);
    expect(controller.selection!.id, vertexId);

    await controller.deleteSelected();

    expect(controller.polygons, isEmpty);
  });

  test('deleteSelected on a directly-selected polygon vertex Point cascades to its tied '
      'EqualRadiusConstraint (bug fix: _constraintReferences used to omit EqualRadiusConstraintDto, '
      'so the backend rejected the deletion as still-referenced)', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(5);
    await controller.handleCanvasTap(20, 20);
    await controller.handleCanvasTap(30, 20);
    // A vertex tied only via EqualRadiusConstraint (not the single real
    // DistanceConstraint, which is already covered by the drag test above) -
    // any of the equal-radius ties' own radius2_point_id works.
    final equalRadius = controller.constraints.values.whereType<EqualRadiusConstraintDto>().first;
    final vertexId = equalRadius.radius2PointId;
    controller.exitToSelectMode();

    final cascade = controller.computeDeleteCascade([SketchSelection(kind: SelectionKind.point, id: vertexId)]);
    expect(cascade.constraints, contains(equalRadius.id));

    final vertex = controller.points[vertexId]!;
    await controller.handleCanvasTap(vertex.x, vertex.y);
    expect(controller.selection!.id, vertexId);

    await controller.deleteSelected();

    expect(controller.errorMessage, isNull);
    expect(controller.points.containsKey(vertexId), isFalse);
  });

  test('bug fix: after deleting a whole Polygon (reference circles included), selectAll no longer '
      'picks up its now backend-deleted edge/radial Lines and Circles as stale local entries',
      () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.togglePolygonReferenceCircles();
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    final polygon = controller.polygons.values.single;
    final staleLineIds = [...polygon.lineIds, ...polygon.radialLineIds];
    final staleCircleIds = [polygon.circumscribedCircleId, polygon.inscribedCircleId];
    controller.exitToSelectMode();

    controller.selectAll();
    await controller.deleteSelected();

    expect(controller.errorMessage, isNull);
    expect(controller.polygons, isEmpty);
    for (final lineId in staleLineIds) {
      expect(controller.lines.containsKey(lineId), isFalse);
    }
    for (final circleId in staleCircleIds) {
      expect(controller.circles.containsKey(circleId), isFalse);
    }

    controller.selectAll();
    expect(controller.selectionSet, isEmpty);

    await controller.deleteSelected();
    expect(controller.errorMessage, isNull);
  });

  test('computeDeleteCascade leaves a whole Polygon\'s reference circles to the Polygon delete, and undo '
      'brings the polygon and both reference circles back', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.togglePolygonReferenceCircles();
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    final polygon = controller.polygons.values.single;
    controller.exitToSelectMode();

    controller.selectAll();
    final cascade = controller.computeDeleteCascade(controller.selectionSet);
    expect(cascade.polygons, contains(polygon.id));
    expect(cascade.circles, isNot(contains(polygon.circumscribedCircleId)));
    expect(cascade.circles, isNot(contains(polygon.inscribedCircleId)));

    await controller.deleteSelected();
    expect(controller.errorMessage, isNull);
    expect(controller.circles, isEmpty);

    await controller.undo();
    expect(controller.errorMessage, isNull);
    expect(controller.polygons, hasLength(1));
    final restored = controller.polygons.values.single;
    expect(restored.circumscribedCircleId, isNotNull);
    expect(restored.inscribedCircleId, isNotNull);
    expect(controller.circles.keys, unorderedEquals([restored.circumscribedCircleId, restored.inscribedCircleId]));
  });

  test('a polygon\'s inscribed-circle tangency is implicit: no Tangent overlay item, but a user Tangent still shows', () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.togglePolygonReferenceCircles();
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    final polygon = controller.polygons.values.single;
    final tangents = controller.constraints.values.whereType<TangentConstraintDto>().toList();
    expect(tangents, hasLength(1));
    expect(controller.isImplicitPolygonInscribedTangent(tangents.single), isTrue);
    expect(
      controller.constraintOverlayItems().where((i) => i.constraintId == tangents.single.id),
      isEmpty,
      reason: 'a hidden glyph cannot be drawn or tapped',
    );

    // The same circle tangent to some other (user) line is a real relation.
    final circle = controller.circles[polygon.inscribedCircleId]!;
    controller.points['u1'] = const SketchPointView(id: 'u1', x: 50, y: 50);
    controller.points['u2'] = const SketchPointView(id: 'u2', x: 60, y: 50);
    controller.lines['u'] = const SketchLineView(id: 'u', startPointId: 'u1', endPointId: 'u2');
    final user = TangentConstraintDto(
      id: 'user-tan',
      centerPointId: circle.centerPointId,
      radiusPointId: circle.radiusPointId,
      lineId: 'u',
    );
    controller.constraints[user.id] = user;
    expect(controller.isImplicitPolygonInscribedTangent(user), isFalse);
    expect(controller.constraintOverlayItems().where((i) => i.constraintId == 'user-tan'), hasLength(1));
  });

  test('setPolygonSides clamps to [3, 20]', () {
    controller.setPolygonSides(1);
    expect(controller.polygonSides, 3);
    controller.setPolygonSides(50);
    expect(controller.polygonSides, 20);
    controller.setPolygonSides(8);
    expect(controller.polygonSides, 8);
  });

  // --- Phase 6.2.3: Slot tool -------------------------------------------------

  test('activeDrawGhost previews the centerline while only the first slot center is placed', () async {
    controller.selectDrawTool(SketchTool.slot);
    await controller.handleCanvasTap(0, 0);
    expect(controller.slotInProgress, isTrue);

    controller.cursorX = 20;
    controller.cursorY = 0;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<LineGhost>());
    final line = ghost as LineGhost;
    expect(line.startX, 0);
    expect(line.startY, 0);
    expect(line.endX, 20);
    expect(line.endY, 0);
  });

  test('activeDrawGhost previews the full slot outline (2 arc caps + 2 straight sides) once both '
      'centers are placed', () async {
    controller.selectDrawTool(SketchTool.slot);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(20, 0);
    expect(controller.slotCenter1PointId, isNotNull);
    expect(controller.slotCenter2PointId, isNotNull);

    // Perpendicular distance from (10, 5) to the y=0 centerline is 5.
    controller.cursorX = 10;
    controller.cursorY = 5;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<SlotGhost>());
    final slot = ghost as SlotGhost;
    expect(slot.a.$1, closeTo(0, 1e-9));
    expect(slot.a.$2, closeTo(5, 1e-9));
    expect(slot.b.$1, closeTo(0, 1e-9));
    expect(slot.b.$2, closeTo(-5, 1e-9));
    expect(slot.c.$1, closeTo(20, 1e-9));
    expect(slot.c.$2, closeTo(-5, 1e-9));
    expect(slot.d.$1, closeTo(20, 1e-9));
    expect(slot.d.$2, closeTo(5, 1e-9));
  });

  test('the slot tool places both centers then width across three taps, creating 2 Arcs, 2 Lines, a '
      'construction centerline and two construction chords, wired with a single shared radius and an independent set', () async {
    controller.selectDrawTool(SketchTool.slot);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(10, 5);

    expect(controller.errorMessage, isNull);
    expect(controller.slotInProgress, isFalse);
    expect(controller.arcs.length, 2);
    // 2 straight sides + the construction centerline between the two centres + the two construction chords
    // across the end caps (DOF plan part 4d).
    expect(controller.lines.length, 5);
    final slot = controller.slots.values.single;
    final centerline = controller.lines[slot.centerlineId]!;
    expect(centerline.construction, isTrue);
    expect(centerline.startPointId, slot.center1PointId);
    expect(centerline.endPointId, slot.center2PointId);
    final chord1 = controller.lines[slot.chord1Id]!, chord2 = controller.lines[slot.chord2Id]!;
    expect((chord1.startPointId, chord1.endPointId, chord1.construction), (slot.aPointId, slot.bPointId, true));
    expect((chord2.startPointId, chord2.endPointId, chord2.construction), (slot.cPointId, slot.dPointId, true));
    // A single real, editable radius dimension for the whole Slot: arc1's own one real DistanceConstraint. Each
    // Arc keeps its own end tied to its start by an EqualRadiusConstraint; each centre lies on its chord, chord1 is
    // square to the centreline, and line1 is parallel to the centreline and as long: no tangency, nothing implied.
    expect(controller.constraints.values.whereType<DistanceConstraintDto>().length, 1);
    expect(controller.constraints.values.whereType<EqualRadiusConstraintDto>().length, 2);
    expect(controller.constraints.values.whereType<TangentConstraintDto>(), isEmpty);
    expect(controller.constraints.values.whereType<PointOnLineConstraintDto>().length, 2);
    expect(controller.constraints.values.whereType<PerpendicularConstraintDto>().length, 1);
    expect(controller.constraints.values.whereType<ParallelConstraintDto>().length, 1);
    expect(controller.constraints.values.whereType<EqualLengthConstraintDto>().length, 1);

    final arc1 = controller.arcs.values.first; // centered at center 1 (the origin)
    final arc2 = controller.arcs.values.last; // centered at center 2
    expect(controller.points[arc1.centerPointId]!.x, closeTo(0, 1e-9));
    expect(controller.points[arc1.centerPointId]!.y, closeTo(0, 1e-9));
    expect(controller.points[arc2.centerPointId]!.x, closeTo(20, 1e-9));
    expect(controller.points[arc2.centerPointId]!.y, closeTo(0, 1e-9));

    // The two non-construction Lines close the loop: arc1's end -> arc2's
    // start, and arc2's end back to arc1's start.
    final sides = controller.lines.values.where((line) => !line.construction).toList();
    expect(sides.length, 2);
    final line1 = sides.first;
    final line2 = sides.last;
    expect(line1.startPointId, arc1.endPointId);
    expect(line1.endPointId, arc2.startPointId);
    expect(line2.startPointId, arc2.endPointId);
    expect(line2.endPointId, arc1.startPointId);
  });

  test(
      'dragging an intact Slot corner recomputes every other corner instantly via the closed-form '
      'path - no constraint solve involved at all (sketcher rebuild: "the most robust method for '
      'defining these shapes" - a formula has exactly one answer, so there is no wrong root for a '
      'solver to find in the first place). Confirmed by the complete absence of any /solve call '
      'during the drag itself, not just by the end result looking right', () async {
    controller.selectDrawTool(SketchTool.slot);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(10, 5); // radius 5
    controller.exitToSelectMode();
    final arc1 = controller.arcs.values.first;
    final arc2 = controller.arcs.values.last;
    final aId = arc1.startPointId;
    final cIdBefore = arc2.startPointId;
    final cPointBefore = controller.points[cIdBefore]!;

    backend.requestLog.clear();
    expect(controller.beginPointDrag(aId), isTrue);
    await controller.updatePointDrag(2, 8); // (0,5) dragged to (2,8) - a bigger radius

    expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse,
        reason: 'the closed-form path never needs to solve anything');
    // Every corner recomputed instantly, in the very same call - not just
    // the touched one.
    final cPointAfter = controller.points[cIdBefore]!;
    expect(cPointAfter.y, isNot(closeTo(cPointBefore.y, 1e-9)));
    final newRadius = math.sqrt(math.pow(controller.points[aId]!.x - 0, 2) + math.pow(controller.points[aId]!.y, 2));
    final cRadius = math.sqrt(
      math.pow(cPointAfter.x - 20, 2) + math.pow(cPointAfter.y, 2),
    );
    expect(cRadius, closeTo(newRadius, 1e-6));
  });

  test(
      'once a Slot is no longer intact (one of its own Lines individually gone), dragging its '
      'remaining corners falls back to the ordinary drag path instead of the closed-form one - '
      'the shape is no longer intact, so the formula that assumed it still had all its own pieces '
      'no longer applies. Confirmed by the sibling corner staying put instead of being instantly '
      'recomputed, which only the closed-form path ever does synchronously', () async {
    controller.selectDrawTool(SketchTool.slot);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(10, 5); // radius 5
    controller.exitToSelectMode();
    final arc1 = controller.arcs.values.first;
    final arc2 = controller.arcs.values.last;
    final aId = arc1.startPointId;
    final cId = arc2.startPointId;

    final line1 = controller.lines.values.firstWhere(
      (line) => !line.construction && (line.startPointId == arc1.endPointId || line.endPointId == arc1.endPointId),
    );
    // Direct local removal, not deleteSelected(): a real delete now
    // correctly cascades the *whole* Slot away (computeDeleteCascade's own
    // Slot block - see the on-device feedback fix for "some points are not
    // deleting because they are part of a slot but the slot has been
    // deleted"), so there's no longer a "partially trimmed but the Slot
    // record still hangs around" state reachable that way. Removing the
    // Line directly from the local cache is exactly what
    // [_intactSlotForPoint]'s live lines-map check reads, with no other
    // side effects - the same pattern the Ellipse/Rectangle fallback tests
    // already use for the same reason.
    controller.lines.remove(line1.id);
    final cPointBefore = controller.points[cId]!;

    expect(controller.beginPointDrag(aId), isTrue);
    await controller.updatePointDrag(2, 8);

    // The sibling corner never moved - the closed-form path (which would
    // have recomputed it instantly, same as the test above) didn't run,
    // because the Slot is no longer intact.
    final cPointAfter = controller.points[cId]!;
    expect(cPointAfter.x, closeTo(cPointBefore.x, 1e-9));
    expect(cPointAfter.y, closeTo(cPointBefore.y, 1e-9));
  });

  // Every case runs on the bundled projector (no solver); where the host SolveSpace build exists it also runs on it as the
  // reference engine, so the two are pinned to the same behaviour (see tools/solvespace-reference/CMakeLists.txt).
  for (final engine in ['projector', 'solvespace']) {
  group('hybrid drag ($engine): the formula proposes, the constraints clamp', () {
    final libraryPath = engine == 'solvespace' ? _findHostSlvsLibrary() : null;
    if (engine == 'solvespace' && libraryPath == null) {
      test('hybrid drag on SolveSpace (skipped - host didsa_slvs_ffi library not built)', () {}, skip: true);
      return;
    }
    late SketchController solved;
    late _FakeBackend solvedBackend;

    setUp(() async {
      final bindings = libraryPath == null ? null : SlvsNativeBindings(ffi.DynamicLibrary.open(libraryPath));
      final localBackend = _FakeBackend();
      solvedBackend = localBackend;
      final localClient = MockClient((request) async => localBackend.handle(request));
      solved = SketchController(api: SketchApiClient(httpClient: localClient), dragClampOverride: solveSpaceDragClamp(bindings));
      await solved.ensureSketch();
    });

    double dist(String a, String b) {
      final pa = solved.points[a]!;
      final pb = solved.points[b]!;
      return math.sqrt(math.pow(pb.x - pa.x, 2) + math.pow(pb.y - pa.y, 2));
    }

    test('a regular hexagon with a horizontal edge stays regular and keeps that edge horizontal while a corner is dragged',
        () async {
      solved.selectDrawTool(SketchTool.polygon);
      solved.setPolygonSides(6);
      await solved.handleCanvasTap(20, 20); // centre
      await solved.handleCanvasTap(30, 20); // first vertex, radius 10
      solved.exitToSelectMode();
      final polygon = solved.polygons.values.single;
      final edge = solved.lines[polygon.lineIds[1]]!;
      solved.constraints['user-horizontal'] = HorizontalConstraintDto(
        id: 'user-horizontal',
        pointAId: edge.startPointId,
        pointBId: edge.endPointId,
        lineId: edge.id,
      );

      final vertexId = polygon.vertexPointIds[0];
      final start = solved.points[vertexId]!;
      solved.cursorX = start.x;
      solved.cursorY = start.y;
      expect(solved.beginPointDrag(vertexId), isTrue);
      for (final target in [(31.0, 24.0), (32.0, 28.0), (30.0, 33.0), (26.0, 36.0)]) {
        await solved.updatePointDrag(target.$1, target.$2);

        final a = solved.points[edge.startPointId]!;
        final b = solved.points[edge.endPointId]!;
        expect((b.y - a.y).abs(), lessThan(1e-4), reason: 'the horizontal edge must hold at every frame');
        final radii = [for (final id in polygon.vertexPointIds) dist(polygon.centerPointId, id)];
        for (final r in radii) {
          expect(r, closeTo(radii.first, 1e-4), reason: 'still a regular polygon at every frame');
        }
      }
      await solved.endPointDrag();
      expect(solved.errorMessage, isNull);
    });

    test('an arc whose start point is dimensioned to another point slides around it, still on its own circle',
        () async {
      solved.selectDrawTool(SketchTool.point);
      await solved.handleCanvasTap(60, 20);
      final anchor = solved.points.values.firstWhere((p) => p.x == 60 && p.y == 20);

      solved.selectDrawTool(SketchTool.arc);
      await solved.handleCanvasTap(40, 20); // centre
      await solved.handleCanvasTap(50, 20); // start, radius 10
      await solved.handleCanvasTap(40, 30); // end
      solved.exitToSelectMode();
      final arc = solved.arcs.values.single;
      solved.constraints['user-distance'] = DistanceConstraintDto(
        id: 'user-distance',
        pointAId: arc.startPointId,
        pointBId: anchor.id,
        distance: 10,
      );

      final start = solved.points[arc.startPointId]!;
      solved.cursorX = start.x;
      solved.cursorY = start.y;
      expect(solved.beginPointDrag(arc.startPointId), isTrue);
      for (final target in [(51.0, 25.0), (53.0, 31.0), (50.0, 38.0)]) {
        await solved.updatePointDrag(target.$1, target.$2);
        expect(dist(arc.startPointId, anchor.id), closeTo(10, 1e-3), reason: 'the dimension drives every frame');
        expect(dist(arc.centerPointId, arc.startPointId), closeTo(dist(arc.centerPointId, arc.endPointId), 1e-3),
            reason: 'start and end stay on the same circle');
      }
      await solved.endPointDrag();
    });

    test('an ellipse whose major tip is dimensioned to another point keeps its axes perpendicular', () async {
      solved.selectDrawTool(SketchTool.point);
      await solved.handleCanvasTap(60, 20);
      final anchor = solved.points.values.firstWhere((p) => p.x == 60 && p.y == 20);

      solved.selectDrawTool(SketchTool.ellipse);
      await solved.handleCanvasTap(40, 20); // centre
      await solved.handleCanvasTap(50, 20); // major, radius 10
      await solved.handleCanvasTap(45, 24); // minor radius 4
      solved.exitToSelectMode();
      final ellipse = solved.ellipses.values.single;
      solved.constraints['user-distance'] = DistanceConstraintDto(
        id: 'user-distance',
        pointAId: ellipse.majorPointId,
        pointBId: anchor.id,
        distance: 10,
      );

      final major = solved.points[ellipse.majorPointId]!;
      solved.cursorX = major.x;
      solved.cursorY = major.y;
      expect(solved.beginPointDrag(ellipse.majorPointId), isTrue);
      for (final target in [(51.0, 24.0), (52.0, 30.0), (49.0, 36.0)]) {
        await solved.updatePointDrag(target.$1, target.$2);
        expect(dist(ellipse.majorPointId, anchor.id), closeTo(10, 1e-3), reason: 'the dimension drives every frame');
        final c = solved.points[ellipse.centerPointId]!;
        final maj = solved.points[ellipse.majorPointId]!;
        final min = solved.points[ellipse.minorPointId]!;
        final dot = (maj.x - c.x) * (min.x - c.x) + (maj.y - c.y) * (min.y - c.y);
        expect(dot.abs(), lessThan(1e-3), reason: 'the axes stay perpendicular');
      }
      await solved.endPointDrag();
    });

    test('an ellipse arc whose major tip is dimensioned to another point keeps its axes perpendicular and its '
        'end points on the ellipse', () async {
      solved.selectDrawTool(SketchTool.point);
      await solved.handleCanvasTap(50, 20);
      final anchor = solved.points.values.firstWhere((p) => p.x == 50 && p.y == 20);

      solved.selectDrawTool(SketchTool.ellipseArc);
      await solved.handleCanvasTap(20, 20); // centre
      await solved.handleCanvasTap(30, 20); // major tip, radius 10
      await solved.handleCanvasTap(25, 24); // minor radius 4
      await solved.handleCanvasTap(20, 24); // start
      await solved.handleCanvasTap(10, 20); // end
      solved.exitToSelectMode();
      final arc = solved.ellipseArcs.values.single;
      solved.constraints['user-distance'] = DistanceConstraintDto(
        id: 'user-distance',
        pointAId: arc.majorPointId,
        pointBId: anchor.id,
        distance: 20,
      );

      final major = solved.points[arc.majorPointId]!;
      solved.cursorX = major.x;
      solved.cursorY = major.y;
      expect(solved.beginPointDrag(arc.majorPointId), isTrue);
      for (final target in [(31.0, 24.0), (32.0, 30.0), (29.0, 36.0)]) {
        await solved.updatePointDrag(target.$1, target.$2);
        expect(dist(arc.majorPointId, anchor.id), closeTo(20, 1e-3), reason: 'the dimension drives every frame');
        final c = solved.points[arc.centerPointId]!;
        final maj = solved.points[arc.majorPointId]!;
        final min = solved.points[arc.minorPointId]!;
        final dot = (maj.x - c.x) * (min.x - c.x) + (maj.y - c.y) * (min.y - c.y);
        expect(dot.abs(), lessThan(1e-3), reason: 'the axes stay perpendicular');
      }
      await solved.endPointDrag();
      expect(solved.errorMessage, isNull);
    });

    test('a slot whose dragged centre is dimensioned to another point slides around it and keeps its shape', () async {
      solved.selectDrawTool(SketchTool.point);
      await solved.handleCanvasTap(50, 20);
      final anchor = solved.points.values.firstWhere((p) => p.x == 50 && p.y == 20);

      solved.selectDrawTool(SketchTool.slot);
      await solved.handleCanvasTap(10, 20);
      await solved.handleCanvasTap(30, 20);
      await solved.handleCanvasTap(20, 25); // radius 5
      solved.exitToSelectMode();
      final slot = solved.slots.values.single;
      solved.constraints['user-distance'] = DistanceConstraintDto(
        id: 'user-distance',
        pointAId: slot.center2PointId,
        pointBId: anchor.id,
        distance: 20,
      );

      final c2 = solved.points[slot.center2PointId]!;
      solved.cursorX = c2.x;
      solved.cursorY = c2.y;
      expect(solved.beginPointDrag(slot.center2PointId), isTrue);
      for (final target in [(34.0, 22.0), (36.0, 28.0), (32.0, 36.0)]) {
        await solved.updatePointDrag(target.$1, target.$2);
        expect(dist(slot.center2PointId, anchor.id), closeTo(20, 1e-3), reason: 'the dimension drives every frame');
        // The slot is still a slot: every corner sits one radius from its own end's centre.
        expect(dist(slot.center1PointId, slot.aPointId), closeTo(5, 1e-3));
        expect(dist(slot.center1PointId, slot.bPointId), closeTo(5, 1e-3));
        expect(dist(slot.center2PointId, slot.cPointId), closeTo(5, 1e-3));
        expect(dist(slot.center2PointId, slot.dPointId), closeTo(5, 1e-3));
      }
      await solved.endPointDrag();
    });

    test('a rectangle with a corner dimensioned to a point stays rectangular and keeps the dimension', () async {
      solved.selectDrawTool(SketchTool.point);
      await solved.handleCanvasTap(0, 60);
      final anchor = solved.points.values.firstWhere((p) => p.x == 0 && p.y == 60);

      solved.selectDrawTool(SketchTool.rectangle);
      await solved.handleCanvasTap(10, 10);
      await solved.handleCanvasTap(30, 25);
      solved.exitToSelectMode();
      final rectangle = solved.rectangles.values.single;
      final opposite = rectangle.cornerPointIds[2];
      final fixedGap = dist(opposite, anchor.id);
      solved.constraints['user-distance'] = DistanceConstraintDto(
        id: 'user-distance',
        pointAId: opposite,
        pointBId: anchor.id,
        distance: fixedGap,
      );

      final far = solved.points[opposite]!;
      solved.cursorX = far.x;
      solved.cursorY = far.y;
      expect(solved.beginPointDrag(opposite), isTrue);
      for (final target in [(34.0, 30.0), (38.0, 36.0), (44.0, 40.0)]) {
        await solved.updatePointDrag(target.$1, target.$2);
        expect(dist(opposite, anchor.id), closeTo(fixedGap, 1e-3), reason: 'the dimension drives every frame');
        final pts = [for (final id in rectangle.cornerPointIds) solved.points[id]!];
        // Axis-aligned: consecutive corners share an x or a y.
        expect((pts[0].y - pts[1].y).abs() < 1e-3 && (pts[1].x - pts[2].x).abs() < 1e-3, isTrue,
            reason: 'still a rectangle');
      }
      await solved.endPointDrag();
    });

    test('the drop is one request: the points the drag moved ride in the solve, no PATCH per point', () async {
      solved.selectDrawTool(SketchTool.polygon);
      solved.setPolygonSides(6);
      await solved.handleCanvasTap(20, 20);
      await solved.handleCanvasTap(30, 20);
      solved.exitToSelectMode();
      final polygon = solved.polygons.values.single;
      final edge = solved.lines[polygon.lineIds[1]]!;
      solved.constraints['user-horizontal'] = HorizontalConstraintDto(
        id: 'user-horizontal',
        pointAId: edge.startPointId,
        pointBId: edge.endPointId,
        lineId: edge.id,
      );
      final vertexId = polygon.vertexPointIds[0];
      final start = solved.points[vertexId]!;
      solved.cursorX = start.x;
      solved.cursorY = start.y;
      expect(solved.beginPointDrag(vertexId), isTrue);
      for (final target in [(32.0, 20.0), (35.0, 20.0), (38.0, 21.0)]) {
        await solved.updatePointDrag(target.$1, target.$2);
      }
      expect(solvedBackend.requestLog.where((r) => r.startsWith('PATCH')), isEmpty,
          reason: 'no per-frame traffic while the local clamp answers');
      solvedBackend.requestLog.clear();
      await solved.endPointDrag();
      expect(solvedBackend.requestLog.where((r) => r.contains('/points/') && r.startsWith('PATCH')), isEmpty,
          reason: 'the reflowed points are the solve request\'s wish, not separate PATCHes');
      expect(solvedBackend.requestLog.where((r) => r.endsWith('/solve-and-refresh')), hasLength(1));
      expect(solved.errorMessage, isNull);
    });

    test('a circle whose centre is dimensioned to another point slides around it, radius unchanged', () async {
      solved.selectDrawTool(SketchTool.point);
      await solved.handleCanvasTap(60, 20);
      final anchor = solved.points.values.firstWhere((p) => p.x == 60 && p.y == 20);

      solved.selectDrawTool(SketchTool.circle);
      await solved.handleCanvasTap(40, 20); // centre, 20 from the anchor
      await solved.handleCanvasTap(50, 20); // radius 10
      solved.exitToSelectMode();
      final circle = solved.circles.values.single;
      solved.constraints['user-distance'] = DistanceConstraintDto(
        id: 'user-distance',
        pointAId: circle.centerPointId,
        pointBId: anchor.id,
        distance: 20,
      );

      final centre = solved.points[circle.centerPointId]!;
      solved.cursorX = centre.x;
      solved.cursorY = centre.y;
      expect(solved.beginPointDrag(circle.centerPointId), isTrue);
      // Drag the centre well away from where the dimension allows: it must slide along the 20-radius ring.
      for (final target in [(40.0, 26.0), (42.0, 34.0), (46.0, 44.0)]) {
        await solved.updatePointDrag(target.$1, target.$2);
        expect(dist(circle.centerPointId, anchor.id), closeTo(20, 1e-3), reason: 'the dimension drives every frame');
        expect(dist(circle.centerPointId, circle.radiusPointId), closeTo(10, 1e-3), reason: 'the circle keeps its size');
        // Points no constraint ties to the dragged one (the circle's other cardinal points) still follow the proposal.
        for (final id in circle.cardinalPointIds) {
          expect(dist(circle.centerPointId, id), closeTo(10, 0.5), reason: 'cardinal point $id travels with the circle');
        }
      }
      final moved = solved.points[circle.centerPointId]!;
      expect(moved.y, greaterThan(26), reason: 'it did follow the cursor along the permitted path');
      await solved.endPointDrag();
    });
  });
  }

  // The shape-proposal vectors (parity follow-ups F6): written from the drags below, checked from the file alone by
  // test/sketch_shape_vectors_test.dart.
  _shapeProposalVectorsGroup();

  // Feel of the hybrid drag, projector vs SolveSpace, same dense hand path through both engines in lock-step
  // (docs/sketch-drag-projector.md). Prints a table; set DIDSA_SKETCH_BENCH=1 (needs the host library for the reference).
  group('hybrid drag feel (bench)', () {
    final libraryPath = _findHostSlvsLibrary();
    if (Platform.environment['DIDSA_SKETCH_BENCH'] != '1' || libraryPath == null) {
      test('hybrid feel bench (set DIDSA_SKETCH_BENCH=1 and build the host library)', () {}, skip: true);
      return;
    }

    double mj(double t) => t * t * t * (10 - 15 * t + 6 * t * t);

    Future<SketchController> make(bool solveSpace) async {
      final bindings = solveSpace ? SlvsNativeBindings(ffi.DynamicLibrary.open(libraryPath)) : null;
      final fake = _FakeBackend();
      final client = MockClient((request) async => fake.handle(request));
      final c = SketchController(api: SketchApiClient(httpClient: client), dragClampOverride: solveSpaceDragClamp(bindings));
      await c.ensureSketch();
      return c;
    }

    // (dragged point, ring centre, ring radius): the hand sweeps a ring around the centre, beyond what the user dimension
    // allows, so the point has to slide along the permitted path.
    Future<(String, (double, double), double)> hexagon(SketchController c) async {
      c.selectDrawTool(SketchTool.polygon);
      c.setPolygonSides(6);
      await c.handleCanvasTap(20, 20);
      await c.handleCanvasTap(30, 20);
      c.exitToSelectMode();
      final polygon = c.polygons.values.single;
      final edge = c.lines[polygon.lineIds[1]]!;
      c.constraints['user-horizontal'] =
          HorizontalConstraintDto(id: 'user-horizontal', pointAId: edge.startPointId, pointBId: edge.endPointId, lineId: edge.id);
      return (polygon.vertexPointIds[0], (20.0, 20.0), 14.0);
    }

    Future<(String, (double, double), double)> arc(SketchController c) async {
      c.selectDrawTool(SketchTool.point);
      await c.handleCanvasTap(60, 20);
      final anchor = c.points.values.firstWhere((p) => p.x == 60 && p.y == 20);
      c.selectDrawTool(SketchTool.arc);
      await c.handleCanvasTap(40, 20);
      await c.handleCanvasTap(50, 20);
      await c.handleCanvasTap(40, 30);
      c.exitToSelectMode();
      final a = c.arcs.values.single;
      c.constraints['user-distance'] =
          DistanceConstraintDto(id: 'user-distance', pointAId: a.startPointId, pointBId: anchor.id, distance: 10);
      return (a.startPointId, (60.0, 20.0), 18.0);
    }

    Future<(String, (double, double), double)> slot(SketchController c) async {
      c.selectDrawTool(SketchTool.point);
      await c.handleCanvasTap(50, 20);
      final anchor = c.points.values.firstWhere((p) => p.x == 50 && p.y == 20);
      c.selectDrawTool(SketchTool.slot);
      await c.handleCanvasTap(10, 20);
      await c.handleCanvasTap(30, 20);
      await c.handleCanvasTap(20, 25);
      c.exitToSelectMode();
      final sl = c.slots.values.single;
      c.constraints['user-distance'] =
          DistanceConstraintDto(id: 'user-distance', pointAId: sl.center2PointId, pointBId: anchor.id, distance: 20);
      return (sl.center2PointId, (50.0, 20.0), 28.0);
    }

    Future<(String, (double, double), double)> rectangle(SketchController c) async {
      c.selectDrawTool(SketchTool.point);
      await c.handleCanvasTap(0, 60);
      final anchor = c.points.values.firstWhere((p) => p.x == 0 && p.y == 60);
      c.selectDrawTool(SketchTool.rectangle);
      await c.handleCanvasTap(10, 10);
      await c.handleCanvasTap(30, 25);
      c.exitToSelectMode();
      final r = c.rectangles.values.single;
      final opposite = r.cornerPointIds[2];
      final pa = c.points[opposite]!;
      final gap = math.sqrt(math.pow(pa.x - anchor.x, 2) + math.pow(pa.y - anchor.y, 2));
      c.constraints['user-distance'] =
          DistanceConstraintDto(id: 'user-distance', pointAId: opposite, pointBId: anchor.id, distance: gap);
      return (opposite, (0.0, 60.0), gap * 1.3);
    }

    Future<(String, (double, double), double)> circle(SketchController c) async {
      c.selectDrawTool(SketchTool.point);
      await c.handleCanvasTap(60, 20);
      final anchor = c.points.values.firstWhere((p) => p.x == 60 && p.y == 20);
      c.selectDrawTool(SketchTool.circle);
      await c.handleCanvasTap(40, 20);
      await c.handleCanvasTap(50, 20);
      c.exitToSelectMode();
      final ci = c.circles.values.single;
      c.constraints['user-distance'] =
          DistanceConstraintDto(id: 'user-distance', pointAId: ci.centerPointId, pointBId: anchor.id, distance: 20);
      return (ci.centerPointId, (60.0, 20.0), 28.0);
    }

    final scenarios = <String, Future<(String, (double, double), double)> Function(SketchController)>{
      'hexagon, H edge, vertex': hexagon,
      'arc, start dimensioned': arc,
      'slot, centre dimensioned': slot,
      'rectangle, corner dimensioned': rectangle,
      'circle, centre dimensioned': circle,
    };

    test('projector vs SolveSpace on the same dense hand path', () async {
      final out = StringBuffer('\n== hybrid drag feel: projector (PJ) vs SolveSpace (SS), 150 frames, ring sweep ==\n');
      for (final entry in scenarios.entries) {
        final pj = await make(false);
        final ss = await make(true);
        final (idP, centre, ringR) = await entry.value(pj);
        final (idS, _, _) = await entry.value(ss);
        expect(idP, idS, reason: 'both fakes assign the same ids');
        final start = pj.points[idP]!;
        final a0 = math.atan2(start.y - centre.$2, start.x - centre.$1);
        final path = <(double, double)>[];
        const approach = 25, sweep = 100, ret = 25;
        final ringStart = (centre.$1 + ringR * math.cos(a0), centre.$2 + ringR * math.sin(a0));
        for (var f = 1; f <= approach; f++) {
          final k = mj(f / approach);
          path.add((start.x + (ringStart.$1 - start.x) * k, start.y + (ringStart.$2 - start.y) * k));
        }
        for (var f = 1; f <= sweep; f++) {
          final a = a0 + 1.5 * math.pi * mj(f / sweep);
          path.add((centre.$1 + ringR * math.cos(a), centre.$2 + ringR * math.sin(a)));
        }
        final last = path.last;
        for (var f = 1; f <= ret; f++) {
          final k = mj(f / ret);
          path.add((last.$1 + (centre.$1 - last.$1) * 0.5 * k, last.$2 + (centre.$2 - last.$2) * 0.5 * k));
        }
        for (final c in [pj, ss]) {
          c.cursorX = start.x;
          c.cursorY = start.y;
          expect(c.beginPointDrag(idP), isTrue, reason: entry.key);
          c.dragStats.reset();
        }
        var devMax = 0.0, devSum = 0.0, devN = 0;
        final jerkMax = [0.0, 0.0];
        final ratioMax = [0.0, 0.0];
        final prev = [
          {for (final e in pj.points.entries) e.key: (e.value.x, e.value.y)},
          {for (final e in ss.points.entries) e.key: (e.value.x, e.value.y)},
        ];
        final prevStep = <Map<String, double>?>[null, null];
        var prevCursor = (start.x, start.y);
        for (final cursor in path) {
          final controllers = [pj, ss];
          final hand = math.sqrt(math.pow(cursor.$1 - prevCursor.$1, 2) + math.pow(cursor.$2 - prevCursor.$2, 2));
          for (var i = 0; i < 2; i++) {
            await controllers[i].updatePointDrag(cursor.$1, cursor.$2);
            final now = {for (final e in controllers[i].points.entries) e.key: (e.value.x, e.value.y)};
            final step = <String, double>{
              for (final e in now.entries)
                e.key: math.sqrt(math.pow(e.value.$1 - prev[i][e.key]!.$1, 2) + math.pow(e.value.$2 - prev[i][e.key]!.$2, 2)),
            };
            if (hand > 1e-9) ratioMax[i] = math.max(ratioMax[i], step[idP]! / hand);
            final ps = prevStep[i];
            if (ps != null) {
              for (final id in now.keys) {
                if (id == idP) continue;
                jerkMax[i] = math.max(jerkMax[i], (step[id]! - ps[id]!).abs());
              }
            }
            prev[i] = now;
            prevStep[i] = step;
          }
          for (final id in prev[0].keys) {
            final a = prev[0][id]!, b = prev[1][id];
            if (b == null) continue;
            final d = math.sqrt(math.pow(a.$1 - b.$1, 2) + math.pow(a.$2 - b.$2, 2));
            devMax = math.max(devMax, d);
            devSum += d;
            devN++;
          }
          prevCursor = cursor;
          if (Platform.environment['DIDSA_FEEL_TRACE'] == entry.key.split(',').first && path.indexOf(cursor) % 10 == 0) {
            final ids = prev[0].keys.toList();
            final line = StringBuffer('  f${path.indexOf(cursor)} cursor=(${cursor.$1.toStringAsFixed(1)},${cursor.$2.toStringAsFixed(1)})');
            for (final id in ids) {
              final a = prev[0][id]!, b = prev[1][id]!;
              if ((a.$1 - b.$1).abs() + (a.$2 - b.$2).abs() > 0.05) {
                line.write(' $id PJ(${a.$1.toStringAsFixed(1)},${a.$2.toStringAsFixed(1)}) SS(${b.$1.toStringAsFixed(1)},${b.$2.toStringAsFixed(1)})');
              }
            }
            // ignore: avoid_print
            print(line);
          }
        }
        out.writeln('${entry.key}:');
        out.writeln('   PJ ${pj.dragStats} | stepRatio(max)=${ratioMax[0].toStringAsFixed(2)} followerJerk(max)=${jerkMax[0].toStringAsFixed(3)}');
        out.writeln('   SS ${ss.dragStats} | stepRatio(max)=${ratioMax[1].toStringAsFixed(2)} followerJerk(max)=${jerkMax[1].toStringAsFixed(3)}');
        out.writeln('   PJ vs SS per-point deviation: mean=${(devSum / devN).toStringAsFixed(4)} max=${devMax.toStringAsFixed(4)}');
      }
      // ignore: avoid_print
      print(out);
    });
  });

  group('confirmed dimensions drive Slot / Ellipse drags instead of being overwritten', () {
    test('a Slot corner cannot be grabbed once its radius is confirmed', () async {
      controller.selectDrawTool(SketchTool.slot);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(10, 5); // radius 5
      controller.exitToSelectMode();
      final slot = controller.slots.values.single;
      final radius = controller.constraints.values
          .whereType<DistanceConstraintDto>()
          .firstWhere((c) => c.pointAId == slot.center1PointId && c.pointBId == slot.aPointId);

      // Still provisional: the corner resizes the radius, so the grab is allowed.
      final before = controller.points[slot.aPointId]!;
      controller.cursorX = before.x;
      controller.cursorY = before.y;
      expect(controller.beginPointDrag(slot.aPointId), isTrue);
      controller.dropGrabbedEntity();

      controller.selectConstraint(radius.id);
      await controller.updateSelectedConstraintValue(5);
      controller.exitToSelectMode();
      expect(controller.beginPointDrag(slot.aPointId), isFalse);
    });

    test('a Slot end-cap centre is dragged by the Slot\'s own rules, not an ordinary Arc centre\'s '
        '(its first centre sits on the origin, which grounds the sketch, but not this centre)', () async {
      controller.selectDrawTool(SketchTool.slot);
      await controller.handleCanvasTap(0, 0); // first centre on the origin
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(10, 5);
      controller.exitToSelectMode();
      final slot = controller.slots.values.single;
      final radius = controller.constraints.values
          .whereType<DistanceConstraintDto>()
          .firstWhere((c) => c.pointAId == slot.center1PointId && c.pointBId == slot.aPointId);
      controller.selectConstraint(radius.id);
      await controller.updateSelectedConstraintValue(5);
      controller.exitToSelectMode();

      final centre = controller.points[slot.center2PointId]!;
      controller.cursorX = centre.x;
      controller.cursorY = centre.y;
      expect(controller.beginPointDrag(slot.center2PointId), isTrue);
      controller.dropGrabbedEntity();
    });

    test('dragging an Ellipse major tip with a confirmed major radius only turns the axis', () async {
      controller.selectDrawTool(SketchTool.ellipse);
      await controller.handleCanvasTap(0, 0); // centre
      await controller.handleCanvasTap(10, 0); // major radius 10
      await controller.handleCanvasTap(5, 4); // minor radius 4
      controller.exitToSelectMode();
      final ellipse = controller.ellipses.values.single;
      final major = controller.constraints.values
          .whereType<DistanceConstraintDto>()
          .firstWhere((c) => c.pointAId == ellipse.centerPointId && c.pointBId == ellipse.majorPointId);
      controller.selectConstraint(major.id);
      await controller.updateSelectedConstraintValue(10);
      controller.exitToSelectMode();

      final tip = controller.points[ellipse.majorPointId]!;
      controller.cursorX = tip.x;
      controller.cursorY = tip.y;
      expect(controller.beginPointDrag(ellipse.majorPointId), isTrue);
      await controller.updatePointDrag(0, 30); // far past radius 10, straight up
      await controller.endPointDrag();

      final center = controller.points[ellipse.centerPointId]!;
      final moved = controller.points[ellipse.majorPointId]!;
      expect(math.sqrt(math.pow(moved.x - center.x, 2) + math.pow(moved.y - center.y, 2)), closeTo(10, 1e-6));
      expect(moved.y, greaterThan(9.9)); // it did turn toward the target
      final confirmed = controller.constraints.values
          .whereType<DistanceConstraintDto>()
          .firstWhere((c) => c.id == major.id);
      expect(confirmed.distance, closeTo(10, 1e-6));
    });

    test('an Ellipse minor tip cannot be grabbed once the minor radius is confirmed', () async {
      controller.selectDrawTool(SketchTool.ellipse);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      await controller.handleCanvasTap(5, 4);
      controller.exitToSelectMode();
      final ellipse = controller.ellipses.values.single;
      final minor = controller.constraints.values
          .whereType<DistanceConstraintDto>()
          .firstWhere((c) => c.pointAId == ellipse.centerPointId && c.pointBId == ellipse.minorPointId);
      controller.selectConstraint(minor.id);
      await controller.updateSelectedConstraintValue(4);
      controller.exitToSelectMode();
      expect(controller.beginPointDrag(ellipse.minorPointId), isFalse);
    });
  });

  group('Circle closed-form drag (on-device feedback: "when dragging a circle it jumps around '
      'instead of moving smoothly. I think it\'s struggling with the solve" - reproduced directly '
      'against the real solver: a freshly-drawn Circle\'s radius DistanceConstraint is provisional, '
      'so nothing pins it during a general-path drag and the radius can collapse toward zero in a '
      'single step. Closed-form eliminates the solver from this drag entirely, the same fix already '
      'shipped for Polygon/Slot)', () {
    test('dragging the centre translates every cardinal Point by the same delta, radius unchanged, '
        'with zero solver/network calls', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 20); // centre
      await controller.handleCanvasTap(30, 20); // radius 10 (always placed north regardless of tap angle)
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;
      final northBefore = controller.points[circle.cardinalPointIds[0]]!;
      final eastBefore = controller.points[circle.cardinalPointIds[1]]!;

      backend.requestLog.clear();
      // Origin cursor set to the centre's own current position first, so
      // updatePointDrag's (x, y) argument below lands the centre at exactly
      // that absolute sketch-space position.
      final centre0 = controller.points[circle.centerPointId]!;
      controller.cursorX = centre0.x;
      controller.cursorY = centre0.y;
      expect(controller.beginPointDrag(circle.centerPointId), isTrue);
      await controller.updatePointDrag(25, 25); // centre moves (5, 5)

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse,
          reason: 'the closed-form path never needs to solve anything');
      final northAfter = controller.points[circle.cardinalPointIds[0]]!;
      final eastAfter = controller.points[circle.cardinalPointIds[1]]!;
      expect(northAfter.x, closeTo(northBefore.x + 5, 1e-9));
      expect(northAfter.y, closeTo(northBefore.y + 5, 1e-9));
      expect(eastAfter.x, closeTo(eastBefore.x + 5, 1e-9));
      expect(eastAfter.y, closeTo(eastBefore.y + 5, 1e-9));
    });

    test('dragging the radius Point (north) resizes every other cardinal Point too - the exact '
        'scenario that used to collapse toward zero under the general solver path', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 20); // centre
      await controller.handleCanvasTap(30, 20); // radius 10
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;
      expect(circle.radiusPointId, circle.cardinalPointIds.first, reason: 'sanity check: this tool always places the radius point north');

      backend.requestLog.clear();
      // Origin cursor set to north's own current position first, so
      // updatePointDrag's (x, y) argument below lands north at exactly that
      // absolute sketch-space position.
      final north0 = controller.points[circle.radiusPointId]!;
      controller.cursorX = north0.x;
      controller.cursorY = north0.y;
      expect(controller.beginPointDrag(circle.radiusPointId), isTrue);
      await controller.updatePointDrag(20, 45); // north dragged out to radius 25

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
      final north = controller.points[circle.radiusPointId]!;
      expect(north.x, closeTo(20, 1e-6));
      expect(north.y, closeTo(45, 1e-6));
      for (final id in circle.cardinalPointIds.skip(1)) {
        final p = controller.points[id]!;
        final radius = math.sqrt(math.pow(p.x - 20, 2) + math.pow(p.y - 20, 2));
        expect(radius, closeTo(25, 1e-6), reason: 'every cardinal Point must track the new radius exactly, not collapse');
      }
    });

    test('once a cardinal Point is individually deleted (no longer intact), dragging the centre '
        'falls back to the ordinary drag path instead of the closed-form one', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(30, 20);
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;
      final eastId = circle.cardinalPointIds[1];
      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: eastId));
      await controller.deleteSelected();
      final northBefore = controller.points[circle.cardinalPointIds[0]]!;

      expect(controller.beginPointDrag(circle.centerPointId), isTrue);
      await controller.updatePointDrag(25, 25);

      // The closed-form path (which would have translated it instantly, per
      // the test above) didn't run - north never moved.
      final northAfter = controller.points[circle.cardinalPointIds[0]]!;
      expect(northAfter.x, closeTo(northBefore.x, 1e-9));
      expect(northAfter.y, closeTo(northBefore.y, 1e-9));
    });
  });

  group(
      'Circle drag respects a confirmed driving dimension (on-device feedback: "a circle size '
      'can be changed by dragging when it has a dimension that should be driving it - when '
      'dropped, the dimension changes instead of the circle returning to the dimension driven '
      'size" - the Circle group above only ever exercised a still-provisional radius dimension, '
      'which is the one case free-form resizing is actually correct for)', () {
    test(
        'dragging the radius Point with a confirmed dimension and a free centre translates the '
        'whole Circle instead of resizing it, and never touches the dimension\'s own value',
        () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 20); // centre, deliberately off the origin - stays free
      await controller.handleCanvasTap(30, 20); // radius 10
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;
      final radiusConstraintId =
          controller.constraints.values.whereType<DistanceConstraintDto>().single.id;

      controller.enterDimensionMode();
      // On the boundary but off every cardinal axis (see the reference
      // "auto-created radius dimension" test above in this file for why -
      // tapping a cardinal Point's own exact position would select that
      // Point instead of the Circle itself).
      await controller.handleCanvasTap(20 + 10 * math.cos(math.pi / 4), 20 + 10 * math.sin(math.pi / 4));
      await controller.confirmGhostValue('radius', 10.0);
      final confirmed = controller.constraints[radiusConstraintId] as DistanceConstraintDto;
      expect(confirmed.provisional, isFalse);
      controller.exitToSelectMode();

      final centreBefore = controller.points[circle.centerPointId]!;
      final northBefore = controller.points[circle.cardinalPointIds[0]]!;
      final eastBefore = controller.points[circle.cardinalPointIds[1]]!;

      backend.requestLog.clear();
      final rim0 = controller.points[circle.radiusPointId]!;
      controller.cursorX = rim0.x;
      controller.cursorY = rim0.y;
      expect(controller.beginPointDrag(circle.radiusPointId), isTrue);
      await controller.updatePointDrag(rim0.x + 7, rim0.y + 3); // dragged (7, 3), not just outward
      await controller.endPointDrag();

      expect(
        backend.requestLog.any((r) => r.contains('/constraints/$radiusConstraintId')),
        isFalse,
        reason: 'the confirmed dimension must never be PATCHed by a plain drag',
      );
      final centreAfter = controller.points[circle.centerPointId]!;
      final rimAfter = controller.points[circle.radiusPointId]!;
      final northAfter = controller.points[circle.cardinalPointIds[0]]!;
      final eastAfter = controller.points[circle.cardinalPointIds[1]]!;
      expect(centreAfter.x, closeTo(centreBefore.x + 7, 1e-6));
      expect(centreAfter.y, closeTo(centreBefore.y + 3, 1e-6));
      expect(northAfter.x, closeTo(northBefore.x + 7, 1e-6));
      expect(northAfter.y, closeTo(northBefore.y + 3, 1e-6));
      expect(eastAfter.x, closeTo(eastBefore.x + 7, 1e-6));
      expect(eastAfter.y, closeTo(eastBefore.y + 3, 1e-6));
      final radiusAfter =
          math.sqrt(math.pow(rimAfter.x - centreAfter.x, 2) + math.pow(rimAfter.y - centreAfter.y, 2));
      expect(radiusAfter, closeTo(10.0, 1e-6), reason: 'the confirmed radius must be exactly preserved');
      final reloaded = controller.constraints[radiusConstraintId] as DistanceConstraintDto;
      expect(reloaded.distance, closeTo(10.0, 1e-6));
    });

    test(
        'dragging the centre with a confirmed dimension still translates the whole Circle, same as '
        'before confirming', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(30, 20);
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;

      controller.enterDimensionMode();
      await controller.handleCanvasTap(20 + 10 * math.cos(math.pi / 4), 20 + 10 * math.sin(math.pi / 4));
      await controller.confirmGhostValue('radius', 10.0);
      controller.exitToSelectMode();

      final northBefore = controller.points[circle.cardinalPointIds[0]]!;
      final centre0 = controller.points[circle.centerPointId]!;
      controller.cursorX = centre0.x;
      controller.cursorY = centre0.y;
      expect(controller.beginPointDrag(circle.centerPointId), isTrue);
      await controller.updatePointDrag(centre0.x + 4, centre0.y - 6);

      final northAfter = controller.points[circle.cardinalPointIds[0]]!;
      expect(northAfter.x, closeTo(northBefore.x + 4, 1e-6));
      expect(northAfter.y, closeTo(northBefore.y - 6, 1e-6));
    });

    test(
        'dragging the radius Point is refused outright once the confirmed dimension\'s own centre '
        'is fully pinned/grounded - there is nowhere left for the drag to go', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(0, 0); // centre placed exactly on the origin
      await controller.handleCanvasTap(10, 0); // radius 10
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;

      // Ground the centre by tying it Coincident to the origin (same
      // grounding recipe the "fully constrained and grounded Point refuses
      // to be dragged" test above this one uses) - selected directly via
      // [selectEntity] rather than tapping, since the centre was placed
      // exactly on top of the origin and so isn't distinctly tappable.
      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: controller.originPointId!));
      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: circle.centerPointId));
      // The backend's free set after the Coincident: the centre is pinned (the rim can still move).
      backend.pinned = {circle.centerPointId, controller.originPointId!};
      await controller.addCoincidentConstraint();

      controller.enterDimensionMode();
      await controller.handleCanvasTap(10 * math.cos(math.pi / 4), 10 * math.sin(math.pi / 4));
      await controller.confirmGhostValue('radius', 10.0);
      controller.exitToSelectMode();

      final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(radiusConstraint.provisional, isFalse);
      expect(controller.isPointPinned(circle.centerPointId), isTrue);
      expect(controller.beginPointDrag(circle.radiusPointId), isFalse);
    });

    test(
        'dragging the radius Point with a still-provisional dimension keeps resizing (the '
        'pre-existing, still-correct behaviour) even after this fix', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(30, 20); // radius 10, never confirmed
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;
      final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(radiusConstraint.provisional, isTrue);

      final rim0 = controller.points[circle.radiusPointId]!;
      controller.cursorX = rim0.x;
      controller.cursorY = rim0.y;
      expect(controller.beginPointDrag(circle.radiusPointId), isTrue);
      await controller.updatePointDrag(20, 45); // dragged straight out to radius 25

      final rim = controller.points[circle.radiusPointId]!;
      expect(rim.x, closeTo(20, 1e-6));
      expect(rim.y, closeTo(45, 1e-6));
    });
  });

  group('Arc closed-form drag (same on-device bug/fix as Circle - see that group\'s own doc comment - '
      'an Arc\'s own radius DistanceConstraint is provisional too, so the general solver path left it '
      'genuinely free during a drag)', () {
    test('dragging the centre translates start and end by the same delta, radius and sweep unchanged, '
        'with zero solver/network calls', () async {
      controller.selectDrawTool(SketchTool.arc);
      // Off the origin on purpose - the origin itself can never be dragged
      // (see beginPointDrag's own origin guard), and this test drags the
      // centre.
      await controller.handleCanvasTap(20, 20); // center
      await controller.handleCanvasTap(25, 20); // start, radius 5
      await controller.handleCanvasTap(20, 120); // end, lands at (20, 25)
      controller.exitToSelectMode();
      final arc = controller.arcs.values.single;
      final startBefore = controller.points[arc.startPointId]!;
      final endBefore = controller.points[arc.endPointId]!;

      backend.requestLog.clear();
      final center0 = controller.points[arc.centerPointId]!;
      controller.cursorX = center0.x;
      controller.cursorY = center0.y;
      expect(controller.beginPointDrag(arc.centerPointId), isTrue);
      await controller.updatePointDrag(center0.x + 10, center0.y + 10); // centre moves (10, 10)

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse,
          reason: 'the closed-form path never needs to solve anything');
      final startAfter = controller.points[arc.startPointId]!;
      final endAfter = controller.points[arc.endPointId]!;
      expect(startAfter.x, closeTo(startBefore.x + 10, 1e-9));
      expect(startAfter.y, closeTo(startBefore.y + 10, 1e-9));
      expect(endAfter.x, closeTo(endBefore.x + 10, 1e-9));
      expect(endAfter.y, closeTo(endBefore.y + 10, 1e-9));
    });

    test('dragging the start Point resizes the radius and rescales the end Point, preserving the '
        'end Point\'s own angle from centre exactly rather than recomputing it - the exact scenario '
        'that used to collapse toward zero under the general solver path', () async {
      controller.selectDrawTool(SketchTool.arc);
      await controller.handleCanvasTap(0, 0); // center
      await controller.handleCanvasTap(5, 0); // start, radius 5
      await controller.handleCanvasTap(0, 100); // end, lands at (0, 5) - 90 degrees from start
      controller.exitToSelectMode();
      final arc = controller.arcs.values.single;

      backend.requestLog.clear();
      final start0 = controller.points[arc.startPointId]!;
      controller.cursorX = start0.x;
      controller.cursorY = start0.y;
      expect(controller.beginPointDrag(arc.startPointId), isTrue);
      await controller.updatePointDrag(25, 0); // start dragged out to radius 25

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
      final start = controller.points[arc.startPointId]!;
      expect(start.x, closeTo(25, 1e-6));
      expect(start.y, closeTo(0, 1e-6));
      final end = controller.points[arc.endPointId]!;
      final endRadius = math.sqrt(math.pow(end.x, 2) + math.pow(end.y, 2));
      expect(endRadius, closeTo(25, 1e-6), reason: 'end Point must track the new radius exactly, not collapse');
      final endAngle = math.atan2(end.y, end.x);
      expect(endAngle, closeTo(math.pi / 2, 1e-6), reason: 'end Point\'s own angle from centre must be preserved');
    });

    test('once the end Point is deleted (no longer intact), dragging the centre falls back to the '
        'ordinary drag path instead of the closed-form one', () async {
      controller.selectDrawTool(SketchTool.arc);
      // Off the origin on purpose - see the test above's own doc comment.
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(25, 20);
      await controller.handleCanvasTap(20, 120);
      controller.exitToSelectMode();
      final arc = controller.arcs.values.single;
      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: arc.endPointId));
      await controller.deleteSelected();
      final startBefore = controller.points[arc.startPointId]!;

      final center0 = controller.points[arc.centerPointId]!;
      controller.cursorX = center0.x;
      controller.cursorY = center0.y;
      expect(controller.beginPointDrag(arc.centerPointId), isTrue);
      await controller.updatePointDrag(center0.x + 5, center0.y + 5);

      // The closed-form path (which would have translated it instantly, per
      // the test above) didn't run - start never moved.
      final startAfter = controller.points[arc.startPointId]!;
      expect(startAfter.x, closeTo(startBefore.x, 1e-9));
      expect(startAfter.y, closeTo(startBefore.y, 1e-9));
    });
  });

  group(
      'Arc drag respects a confirmed driving dimension (same on-device bug/fix as Circle\'s own '
      'identically-named group above - "Circle drag respects a confirmed driving dimension" - the '
      'Arc group above only ever exercised a still-provisional radius dimension), plus the specific '
      'live on-device regression this closes: on-device feedback ("create an arc in a sketch, give '
      'it a dimension and anchor the centre (coincident to origin) then try drag operations on the '
      'end points and the curve") found the whole Arc, centre included, could be dragged clean off '
      'the origin - the "Coincident" badge left stranded behind it - because a per-cluster DOF count '
      '(the old client analysis) understated a Point whose *own* position is exactly pinned whenever a '
      'radius dimension unions it into the same cluster as a start/end Point that still has its own '
      'sweep-angle freedom. The backend\'s free set is per Point (the centre\'s own displacement is '
      'zero), so it gets this right: the fake backend here answers with the centre pinned and the '
      'start/end free, as the real one does', () {
    test(
        'dragging the start Point is refused outright once the confirmed dimension\'s own centre is '
        'coincident to the origin - there is nowhere left for the drag to go (the exact live-app '
        'regression: previously this returned true, and the drag detached the whole Arc from its '
        'own pinned centre)', () async {
      controller.selectDrawTool(SketchTool.arc);
      // Tapping exactly on the origin for the centre auto-snaps a
      // Coincident constraint against it (same as the live-app repro this
      // test mirrors - no separate addCoincidentConstraint() step needed,
      // and adding one anyway would create a redundant *second* Coincident
      // between the same two Points, which happens to numerically mask
      // this exact bug: two independent Coincident constraints on one pair
      // over-subtract the cluster's DOF by exactly the two endpoints' own
      // remaining sweep-angle freedom, coincidentally making the cluster
      // read as "fully constrained" - confirmed directly while writing
      // this test - so drawing the arc is the *entire* setup here).
      await controller.handleCanvasTap(0, 0); // centre placed exactly on the origin
      await controller.handleCanvasTap(10, 0); // start, radius 10
      await controller.handleCanvasTap(0, 10); // end, 90 degrees from start
      controller.exitToSelectMode();
      final arc = controller.arcs.values.single;
      expect(
        controller.constraints.values.whereType<CoincidentConstraintDto>().length,
        1,
        reason: 'exactly one auto-snapped Coincident constraint, not a redundant second one',
      );

      controller.enterDimensionMode();
      await controller.handleCanvasTap(10 * math.cos(math.pi / 8), 10 * math.sin(math.pi / 8));
      // What the real backend answers here: the sketch's two remaining degrees of freedom (the start and end sweep angles),
      // the start and end Points free, the centre (coincident to the origin) pinned. Per Point, not per cluster.
      backend.pinned = {arc.centerPointId, controller.originPointId!};
      backend.dof = 2;
      await controller.confirmGhostValue('radius', 10.0);
      controller.exitToSelectMode();

      final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(radiusConstraint.provisional, isFalse);
      expect(controller.isPointPinned(arc.centerPointId), isTrue);
      expect(controller.isPointPinned(arc.startPointId), isFalse, reason: 'the start can still sweep');
      expect(controller.isFullyConstrained, isFalse, reason: 'dof 2: not the padlock');
      expect(controller.beginPointDrag(arc.startPointId), isFalse);
      expect(controller.beginPointDrag(arc.endPointId), isFalse);
      expect(controller.beginPointDrag(arc.centerPointId), isFalse);
    });

    test(
        'dragging the start Point with a still-provisional dimension and a coincident-to-origin '
        'centre keeps resizing (the pre-existing, still-correct behaviour) even after this fix - a '
        'provisional dimension never protects the radius, so there is always somewhere to go',
        () async {
      controller.selectDrawTool(SketchTool.arc);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      await controller.handleCanvasTap(0, 10);
      controller.exitToSelectMode();
      final arc = controller.arcs.values.single;

      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: controller.originPointId!));
      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: arc.centerPointId));
      backend.pinned = {arc.centerPointId, controller.originPointId!};
      await controller.addCoincidentConstraint();

      final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(radiusConstraint.provisional, isTrue);
      expect(controller.isPointPinned(arc.centerPointId), isTrue, reason: 'the centre is still pinned');
      expect(controller.beginPointDrag(arc.startPointId), isTrue,
          reason: 'a provisional radius always has somewhere to go, regardless of the centre');
    });
  });

  test(
      'dragging a Slot corner reflows the rest of the shape sanely, even when the Slot was drawn '
      'starting at the sketch origin (on-device feedback: "dragging constrained entities is still '
      'horrible... one of the tangent constraints found the wrong solution" - the local solver pins '
      'both the dragged Point *and* the sketch origin into the fixed group every drag-solve; when '
      'the Slot\'s own first center happens to be the origin Point (this test\'s (0, 0) first tap '
      'snaps onto it, same as any real drag started on the visible crosshair), that\'s two fixed '
      'Points on one redundant Tangent+EqualRadius web instead of one, which a diagnostic probe '
      'reproducing this exact fixture found could converge (resultCode 5) to a wildly wrong root - '
      'a non-anchor Point landing thousands of units away - without the anchor-drift check above '
      'ever seeing it, since the anchors themselves land exactly where pinned)', () async {
    final libraryPath = _findHostSlvsLibrary();
    if (libraryPath == null) {
      markTestSkipped('host didsa_slvs_ffi library not built - see tools/solvespace-reference/CMakeLists.txt');
      return;
    }
    final bindings = SlvsNativeBindings(ffi.DynamicLibrary.open(libraryPath));
    final localBackend = _FakeBackend();
    final localClient = MockClient((request) async => localBackend.handle(request));
    final localController =
        SketchController(api: SketchApiClient(httpClient: localClient), dragClampOverride: solveSpaceDragClamp(bindings));
    await localController.ensureSketch();

    localController.selectDrawTool(SketchTool.slot);
    await localController.handleCanvasTap(0, 0); // snaps onto the sketch origin Point
    await localController.handleCanvasTap(20, 0);
    await localController.handleCanvasTap(10, 5); // radius 5
    localController.exitToSelectMode();

    final arc1 = localController.arcs.values.first; // centered at the origin
    final arc2 = localController.arcs.values.last; // centered at (20, 0)
    expect(localController.points[arc1.centerPointId]!.x, closeTo(0, 1e-9));
    expect(localController.points[arc1.centerPointId]!.y, closeTo(0, 1e-9));
    final aId = arc1.startPointId;

    final grabbed = localController.beginPointDrag(aId);
    expect(grabbed, isTrue);
    // Gentle incremental drag - the same shape the diagnostic probe used to
    // reproduce the blow-up, expressed as raw cursor positions (the drag
    // started with the cursor at (10, 5), 'a' at (0, 5) - see
    // updatePointDrag's own doc comment for the offset math).
    for (final cursor in [(10.0, 6.0), (8.0, 8.0), (6.0, 10.0), (4.0, 12.0), (2.0, 14.0)]) {
      await localController.updatePointDrag(cursor.$1, cursor.$2);
    }

    // The whole point of the fix: no other Point may land somewhere wildly
    // far from the Slot's own actual size (a ~20x10 shape), whether that
    // came from a (correctly-guarded-against) local blow-up or a sane
    // fallback - a difference of thousands of units is never a legitimate
    // reflow of a 5-unit drag.
    for (final id in [arc1.centerPointId, arc1.endPointId, arc2.centerPointId, arc2.startPointId, arc2.endPointId]) {
      final p = localController.points[id]!;
      expect(p.x.abs() < 500 && p.y.abs() < 500, isTrue,
          reason: 'Point $id blew up to (${p.x}, ${p.y})');
    }
  });

  test(
      'dragging a Polygon vertex through many small steps never lets its EqualLength chain drift '
      'out of tolerance (on-device feedback, round 2: a raw, zero-user-dimension hexagon dragged '
      'into a shape with a visibly short sliver edge - a real EqualLength violation the anchor-drift '
      'and blow-up guards above cannot see, since a Polygon drag never moves anything far or flips '
      'an Arc side. Root-caused via a diagnostic probe reusing this exact 6-side EqualLength + '
      'EqualRadius + AngleConstraint fixture: many small incremental re-seeded local solves in a '
      'row - an ordinary long finger-drag, not any single big jump - compound real, geometry-visible '
      'drift in this redundant constraint chain even while every individual step reports converged)',
      () async {
    final libraryPath = _findHostSlvsLibrary();
    if (libraryPath == null) {
      markTestSkipped('host didsa_slvs_ffi library not built - see tools/solvespace-reference/CMakeLists.txt');
      return;
    }
    final bindings = SlvsNativeBindings(ffi.DynamicLibrary.open(libraryPath));
    final localBackend = _FakeBackend();
    final localClient = MockClient((request) async => localBackend.handle(request));
    final localController =
        SketchController(api: SketchApiClient(httpClient: localClient), dragClampOverride: solveSpaceDragClamp(bindings));
    await localController.ensureSketch();

    localController.selectDrawTool(SketchTool.polygon);
    localController.setPolygonSides(6);
    await localController.handleCanvasTap(0, 0); // centre snaps onto the sketch origin Point
    await localController.handleCanvasTap(10, 0); // first vertex - radius 10
    localController.exitToSelectMode();

    final polygon = localController.polygons.values.single;
    final v0Id = polygon.vertexPointIds.first;
    final grabbed = localController.beginPointDrag(v0Id);
    expect(grabbed, isTrue);

    // The same wobbling-circle drag path the diagnostic probe used to
    // reproduce the drift - many tiny re-seeded steps, not one big jump.
    // The drag started with the cursor at (10, 0), v0 also at (10, 0), so
    // updatePointDrag's own origin-offset math (see its doc comment)
    // collapses to "cursor position == target position" here.
    for (var i = 1; i <= 200; i++) {
      final angle = 2 * math.pi * i / 200 * 3; // 3 full loops
      final radius = 10.0 + 3.0 * math.sin(i * 0.37); // wobble the radius too
      await localController.updatePointDrag(radius * math.cos(angle), radius * math.sin(angle));
    }

    double length(String lineId) {
      final line = localController.lines[lineId]!;
      final a = localController.points[line.startPointId]!;
      final b = localController.points[line.endPointId]!;
      return math.sqrt(math.pow(b.x - a.x, 2) + math.pow(b.y - a.y, 2));
    }

    final lengths = polygon.lineIds.map(length).toList();
    final maxLength = lengths.reduce(math.max);
    final minLength = lengths.reduce(math.min);
    expect(maxLength - minLength, lessThan(1e-2), reason: 'EqualLength chain drifted: $lengths');
  });

  group(
      'Polygon centre drag (on-device feedback: "dragging the centre of a polygon completely broke, '
      'collapsed") - bug fix: _intactPolygonForVertex used to delegate entirely to '
      '_polygonForVertex, a vertex-membership-only check that never matches the centre Point id, so '
      'a centre drag always fell through to the general solver path, never the closed-form one '
      'every other shape\'s own centre drag already used. Invisible once the radius dimension was '
      'confirmed, but with it still provisional (the common case right after drawing one) the '
      'solver skips that Constraint entirely, leaving every vertex\'s own distance from the dragged '
      'centre with nothing pinning it at all - free to collapse toward zero', () {
    test('dragging the centre of a still-provisional (freshly drawn, undimensioned) Polygon '
        'translates every vertex by the same delta instead of collapsing them toward the centre',
        () async {
      controller.selectDrawTool(SketchTool.polygon);
      controller.setPolygonSides(5);
      await controller.handleCanvasTap(20, 20); // centre, deliberately off the origin - stays free
      await controller.handleCanvasTap(30, 20); // first vertex - radius 10
      controller.exitToSelectMode();
      final polygon = controller.polygons.values.single;
      final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(radiusConstraint.provisional, isTrue, reason: 'sanity check: never confirmed in this test');

      final verticesBefore = {for (final id in polygon.vertexPointIds) id: controller.points[id]!};

      controller.cursorX = 20;
      controller.cursorY = 20;
      expect(controller.beginPointDrag(polygon.centerPointId), isTrue);
      await controller.updatePointDrag(25, 27); // dragged (5, 7)

      final centreAfter = controller.points[polygon.centerPointId]!;
      expect(centreAfter.x, closeTo(25.0, 1e-6));
      expect(centreAfter.y, closeTo(27.0, 1e-6));
      for (final id in polygon.vertexPointIds) {
        final before = verticesBefore[id]!;
        final after = controller.points[id]!;
        expect(after.x, closeTo(before.x + 5.0, 1e-6), reason: '$id.x did not translate cleanly');
        expect(after.y, closeTo(before.y + 7.0, 1e-6), reason: '$id.y did not translate cleanly');
        final radius = math.sqrt(math.pow(after.x - centreAfter.x, 2) + math.pow(after.y - centreAfter.y, 2));
        expect(radius, closeTo(10.0, 1e-6), reason: '$id collapsed or resized instead of translating');
      }
    });

    test('dragging the centre of a Polygon with a confirmed radius dimension still translates '
        'cleanly, and never touches the dimension\'s own value', () async {
      controller.selectDrawTool(SketchTool.polygon);
      controller.setPolygonSides(5);
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(30, 20); // radius 10
      controller.exitToSelectMode();
      final polygon = controller.polygons.values.single;
      final radiusConstraintId = controller.constraints.values.whereType<DistanceConstraintDto>().single.id;
      final radiusConstraint = controller.constraints[radiusConstraintId] as DistanceConstraintDto;
      controller.constraints[radiusConstraintId] = DistanceConstraintDto(
        id: radiusConstraint.id,
        pointAId: radiusConstraint.pointAId,
        pointBId: radiusConstraint.pointBId,
        distance: radiusConstraint.distance,
        provisional: false,
      );

      backend.requestLog.clear();
      controller.cursorX = 20;
      controller.cursorY = 20;
      expect(controller.beginPointDrag(polygon.centerPointId), isTrue);
      await controller.updatePointDrag(25, 27);
      await controller.endPointDrag();

      expect(
        backend.requestLog.any((r) => r.contains('/constraints/$radiusConstraintId')),
        isFalse,
        reason: 'a pure centre translate must never PATCH the confirmed radius dimension',
      );
      final centreAfter = controller.points[polygon.centerPointId]!;
      for (final id in polygon.vertexPointIds) {
        final after = controller.points[id]!;
        final radius = math.sqrt(math.pow(after.x - centreAfter.x, 2) + math.pow(after.y - centreAfter.y, 2));
        expect(radius, closeTo(10.0, 1e-6));
      }
    });

    test('dragging the centre is refused outright once it is itself fully pinned/grounded - there '
        'is nowhere left for a translate to go', () async {
      controller.selectDrawTool(SketchTool.polygon);
      controller.setPolygonSides(5);
      await controller.handleCanvasTap(0, 0); // centre placed exactly on the origin
      await controller.handleCanvasTap(10, 0); // radius 10
      controller.exitToSelectMode();
      final polygon = controller.polygons.values.single;

      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: controller.originPointId!));
      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: polygon.centerPointId));
      backend.pinned = {polygon.centerPointId, controller.originPointId!};
      await controller.addCoincidentConstraint();

      expect(controller.isPointPinned(polygon.centerPointId), isTrue);
      expect(controller.beginPointDrag(polygon.centerPointId), isFalse);
    });
  });

  group('On-device feedback: deleting a Point/Line that belongs to a Slot/Rectangle no longer leaves '
      'the owning entity behind, still referencing it server-side ("some points are not deleting '
      'because they are part of a slot but the slot has been deleted")', () {
    test('computeDeleteCascade routes a *partial* hit (one Slot corner Point) to collapsedSlots, not '
        'slots, and leaves its own directly-touched Arc/Line in the ordinary arcs/lines cascade '
        'undeduped - only the pieces actually selected/pulled in are slated for deletion, everything '
        'else the Slot owns must survive', () async {
      controller.selectDrawTool(SketchTool.slot);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(10, 5); // radius 5
      controller.exitToSelectMode();
      final slot = controller.slots.values.single;

      final cascade = controller.computeDeleteCascade([SketchSelection(kind: SelectionKind.point, id: slot.aPointId)]);

      expect(cascade.slots, isEmpty);
      expect(cascade.collapsedSlots, {slot.id});
      // aPointId is arc1's own start Point and line2's own end Point - both
      // pulled in and left in the ordinary cascade, not deduped away.
      expect(cascade.arcs, contains(slot.arc1Id));
      expect(cascade.lines, contains(slot.line2Id));
      // Nothing else the Slot owns was touched by this selection - must NOT
      // be swept in too.
      expect(cascade.arcs, isNot(contains(slot.arc2Id)));
      expect(cascade.lines, isNot(contains(slot.centerlineId)));
      expect(cascade.lines, isNot(contains(slot.line1Id)));
    });

    test('deleting a single Slot corner Point succeeds with no error, collapses just the Slot '
        'bookkeeping record, and leaves the rest of the Slot\'s own geometry (its other Arc, other '
        'Lines, other corners) exactly as it was - on-device feedback ("a previous fix went against a '
        'design requirement... cascadeing deletion needs more finesse. if an entity from a rectangle, '
        'slot, polygon is deleted it should collapse into lines and constraints"). Previously this '
        '400ed outright ("Point is still referenced by slot ..."), then a later (now-reverted) fix '
        'cascade-deleted the *whole* Slot instead of just the one Point - both wrong.', () async {
      controller.selectDrawTool(SketchTool.slot);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(10, 5); // radius 5
      controller.exitToSelectMode();
      final slot = controller.slots.values.single;
      final aId = slot.aPointId;

      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: aId));
      await controller.deleteSelected();

      expect(controller.errorMessage, isNull);
      // The wrapper bookkeeping is gone - it no longer means anything once
      // one of its own pieces went away directly.
      expect(controller.slots, isEmpty);
      expect(controller.points.containsKey(aId), isFalse);
      // Only what actually referenced aPointId (arc1, line2) is gone with
      // it - everything else the Slot used to own survives untouched.
      expect(controller.arcs.containsKey(slot.arc1Id), isFalse);
      expect(controller.lines.containsKey(slot.line2Id), isFalse);
      expect(controller.arcs.containsKey(slot.arc2Id), isTrue);
      expect(controller.lines.containsKey(slot.centerlineId), isTrue);
      expect(controller.lines.containsKey(slot.line1Id), isTrue);
      expect(controller.points.containsKey(slot.bPointId), isTrue);
      expect(controller.points.containsKey(slot.cPointId), isTrue);
      expect(controller.points.containsKey(slot.dPointId), isTrue);
    });

    test('deleting a single Polygon edge Line collapses just the Polygon bookkeeping record - the '
        'other N-1 edges and every vertex survive untouched', () async {
      controller.selectDrawTool(SketchTool.polygon);
      controller.setPolygonSides(5);
      await controller.handleCanvasTap(30, 0); // center
      await controller.handleCanvasTap(40, 0); // first vertex
      controller.exitToSelectMode();
      final polygon = controller.polygons.values.single;
      final deletedLineId = polygon.lineIds[0];

      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: deletedLineId));
      await controller.deleteSelected();

      expect(controller.errorMessage, isNull);
      expect(controller.polygons, isEmpty);
      expect(controller.lines.containsKey(deletedLineId), isFalse);
      for (final lineId in polygon.lineIds.skip(1)) {
        expect(controller.lines.containsKey(lineId), isTrue);
      }
      for (final vertexId in polygon.vertexPointIds) {
        expect(controller.points.containsKey(vertexId), isTrue);
      }
      expect(controller.points.containsKey(polygon.centerPointId), isTrue);
    });

    test('deleting a single Rectangle edge Line (the exact on-device repro: "if I create a rectangle '
        'and I delete one line the whole rectangle gets deleted") collapses just the Rectangle '
        'bookkeeping record - the other 3 edges, both diagonals, and all 4 corners survive untouched',
        () async {
      controller.selectDrawTool(SketchTool.rectangle);
      controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(10, 8);
      controller.exitToSelectMode();
      final rectangle = controller.rectangles.values.single;
      final deletedLineId = rectangle.lineIds[0];

      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: deletedLineId));
      await controller.deleteSelected();

      expect(controller.errorMessage, isNull);
      expect(controller.rectangles, isEmpty);
      expect(controller.lines.containsKey(deletedLineId), isFalse);
      for (final lineId in rectangle.lineIds.skip(1)) {
        expect(controller.lines.containsKey(lineId), isTrue);
      }
      final diagonalLineId = rectangle.diagonalLineId;
      if (diagonalLineId != null) expect(controller.lines.containsKey(diagonalLineId), isTrue);
      final diagonal2LineId = rectangle.diagonal2LineId;
      if (diagonal2LineId != null) expect(controller.lines.containsKey(diagonal2LineId), isTrue);
      for (final cornerId in rectangle.cornerPointIds) {
        expect(controller.points.containsKey(cornerId), isTrue);
      }
    });

    test('undoing a single-Line delete that collapsed a Rectangle restores that one Line generically '
        '- the Rectangle wrapper itself is not resurrected (there is no backend primitive to reattach '
        'a wrapper to already-existing geometry), but nothing is lost or duplicated: the same corners '
        'and every other edge/diagonal were never touched in the first place', () async {
      controller.selectDrawTool(SketchTool.rectangle);
      controller.setRectangleConstructionMethod(RectangleConstructionMethod.twoCorner);
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(10, 8);
      controller.exitToSelectMode();
      final rectangle = controller.rectangles.values.single;
      final deletedLineId = rectangle.lineIds[0];
      final startId = controller.lines[deletedLineId]!.startPointId;
      final endId = controller.lines[deletedLineId]!.endPointId;

      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: deletedLineId));
      await controller.deleteSelected();
      expect(controller.rectangles, isEmpty);
      expect(controller.lines.containsKey(deletedLineId), isFalse);

      await controller.undo();

      expect(controller.errorMessage, isNull);
      expect(controller.rectangles, isEmpty); // wrapper stays gone - documented trade-off.
      final restoredLine = controller.lines.values.singleWhere(
        (l) =>
            (l.startPointId == startId && l.endPointId == endId) ||
            (l.startPointId == endId && l.endPointId == startId),
      );
      expect(restoredLine, isNotNull);
      // No duplicate lines were created between these two corners.
      expect(
        controller.lines.values.where(
          (l) =>
              (l.startPointId == startId && l.endPointId == endId) ||
              (l.startPointId == endId && l.endPointId == startId),
        ),
        hasLength(1),
      );
    });

    test('undoing a fully-consumed Slot delete (every one of its own Points selected, e.g. Select '
        'All) still recreates the whole Slot with a new id, its own radius intact - the original, '
        'well-tested add_slot-based undo path, unaffected by the partial-delete/collapse fix above',
        () async {
      controller.selectDrawTool(SketchTool.slot);
      // Off the origin (0,0) deliberately - a tap there would snap/reuse
      // the sketch's own origin Point instead of creating a fresh centre1
      // Point, and the origin is always excluded from a Point selection
      // (see computeDeleteCascade's own selection switch), which would
      // make this selection wrongly look partial (5 of 6 own Points, not
      // 6 of 6) rather than the "every one of its own Points" case this
      // test means to exercise.
      await controller.handleCanvasTap(30, 0);
      await controller.handleCanvasTap(50, 0);
      await controller.handleCanvasTap(40, 5); // radius 5
      controller.exitToSelectMode();
      final slot = controller.slots.values.single;

      for (final id in [
        slot.center1PointId,
        slot.center2PointId,
        slot.aPointId,
        slot.bPointId,
        slot.cPointId,
        slot.dPointId,
      ]) {
        controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: id));
      }
      final cascade = controller.computeDeleteCascade(controller.selectionSet);
      expect(cascade.slots, {slot.id});
      expect(cascade.collapsedSlots, isEmpty);

      await controller.deleteSelected();
      expect(controller.slots, isEmpty);

      await controller.undo();

      expect(controller.errorMessage, isNull);
      expect(controller.slots.length, 1);
      final restored = controller.slots.values.single;
      final center1 = controller.points[restored.center1PointId]!;
      final a = controller.points[restored.aPointId]!;
      final radius = math.sqrt(math.pow(a.x - center1.x, 2) + math.pow(a.y - center1.y, 2));
      expect(radius, closeTo(5, 1e-6));
    });

    test('Select All then Delete on a Slot does not 404 on a corner Point the Slot\'s own cascade '
        'already pruned - on-device feedback: "Server returned 404: Point not found" after Select '
        'All then Delete on a Slot. Root cause: delete_slot prunes its own now-orphaned corner '
        'Points server-side, exactly like every other shape-delete already does, but the Slot/'
        'Rectangle/Polygon loops were the only ones not feeding that back into the "already gone, '
        'do not delete it again" tracking every other shape-delete loop relies on - Select All '
        'always puts every Point directly in the selection too, so the later explicit per-Point '
        'delete retried one the Slot loop had already removed', () async {
      controller.selectDrawTool(SketchTool.slot);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(10, 5); // radius 5
      controller.exitToSelectMode();
      final slot = controller.slots.values.single;

      // Select All: every Point directly in the selection, exactly as
      // sketch_ribbon.dart's own Select All does - not just the one that
      // happens to trigger the Slot's own cascade.
      for (final id in [
        slot.center1PointId,
        slot.center2PointId,
        slot.aPointId,
        slot.bPointId,
        slot.cPointId,
        slot.dPointId,
      ]) {
        controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: id));
      }
      // Mirrors the real backend's delete_slot: its own corner Points are
      // pruned as part of deleting the Slot itself (nothing else
      // references them), reported back the same way delete_line/
      // delete_circle/etc. already do.
      backend.prunedPointIdsOnNextDelete = [
        slot.center1PointId,
        slot.center2PointId,
        slot.aPointId,
        slot.bPointId,
        slot.cPointId,
        slot.dPointId,
      ];

      await controller.deleteSelected();

      expect(controller.errorMessage, isNull);
      expect(controller.slots, isEmpty);
      expect(controller.points.containsKey(slot.aPointId), isFalse);
      backend.prunedPointIdsOnNextDelete = const [];
    });
  });

  // --- Phase 6.2.4: Ellipse tool ------------------------------------------

  test('activeDrawGhost previews a plain circle while only the ellipse center is placed', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(2, 2);
    expect(controller.ellipseInProgress, isTrue);

    controller.cursorX = 6;
    controller.cursorY = 2;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<CircleGhost>());
    final circle = ghost as CircleGhost;
    expect(circle.centerX, 2);
    expect(circle.centerY, 2);
    expect(circle.edgeX, 6);
    expect(circle.edgeY, 2);
  });

  test('activeDrawGhost previews the ellipse outline once centre and major point are both placed',
      () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // major point - major radius 10
    expect(controller.ellipseCenterPointId, isNotNull);
    expect(controller.ellipseMajorPointId, isNotNull);

    // Perpendicular distance from (5, 4) to the y=0 major axis is 4.
    controller.cursorX = 5;
    controller.cursorY = 4;
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<EllipseGhost>());
    final ellipse = ghost as EllipseGhost;
    expect(ellipse.centerX, 0);
    expect(ellipse.centerY, 0);
    expect(ellipse.majorX, 10);
    expect(ellipse.majorY, 0);
    expect(ellipse.minorRadius, closeTo(4, 1e-9));
  });

  test(
      'activeDrawGhost swaps which axis previews as major once the perpendicular (candidate minor) '
      'distance exceeds the placed axis\'s own length, rather than clamping it down (on-device '
      'feedback: "it\'s impossible for the second axis to be larger than the first axis - either '
      'axis should be able to be major or minor")', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // major point - major radius 10

    // Perpendicular distance from (5, 50) to the y=0 major axis is 50,
    // well past the placed axis's own length (10) - the perpendicular
    // axis becomes the new major one instead of clamping to 10.
    controller.cursorX = 5;
    controller.cursorY = 50;
    final ghost = controller.activeDrawGhost as EllipseGhost;
    expect(ghost.centerX, 0);
    expect(ghost.centerY, 0);
    // The new major axis is the *perpendicular projection* of the cursor
    // (matching how the un-swapped minor radius was always a perpendicular
    // projection, not a raw cursor distance) - straight up the Y axis from
    // this cursor position, at length 50.
    expect(ghost.majorX, closeTo(0, 1e-9));
    expect(ghost.majorY, closeTo(50, 1e-9));
    // The originally-placed axis's own length (10) becomes the new minor
    // radius - major >= minor still holds, just via the other axis.
    expect(ghost.minorRadius, closeTo(10, 1e-9));
  });

  test('the ellipse tool places center, major point, then minor radius across three taps, creating '
      'one Ellipse with real major+minor axis Points, construction Lines, and constraints', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // major point - major radius 10
    await controller.handleCanvasTap(5, 4); // minor radius 4 (perpendicular distance)

    expect(controller.errorMessage, isNull);
    expect(controller.ellipseInProgress, isFalse);
    expect(controller.ellipses.length, 1);
    final ellipse = controller.ellipses.values.single;
    expect(ellipse.minorRadius, closeTo(4, 1e-9));
    expect(controller.points[ellipse.majorPointId]!.x, closeTo(10, 1e-9));
    expect(controller.points[ellipse.majorPointId]!.y, closeTo(0, 1e-9));
    // The minor-axis Point is real and placed exactly perpendicular to the
    // major axis (feedback round: no longer a bare stored float).
    expect(controller.points[ellipse.minorPointId]!.x, closeTo(0, 1e-9));
    expect(controller.points[ellipse.minorPointId]!.y, closeTo(4, 1e-9));
    // Two full-diameter construction axis Lines (negative tip to positive
    // tip), not center-to-tip spokes - feedback round.
    final majorAxisLine = controller.lines[ellipse.majorAxisLineId]!;
    final minorAxisLine = controller.lines[ellipse.minorAxisLineId]!;
    expect(majorAxisLine.construction, isTrue);
    expect(minorAxisLine.construction, isTrue);
    expect({majorAxisLine.startPointId, majorAxisLine.endPointId},
        {ellipse.majorPointNegId, ellipse.majorPointId});
    expect({minorAxisLine.startPointId, minorAxisLine.endPointId},
        {ellipse.minorPointNegId, ellipse.minorPointId});
    // Major-axis DistanceConstraint, minor-axis DistanceConstraint, 2
    // AtMidpointConstraints (center pinned to each axis Line's midpoint),
    // the PerpendicularConstraint tying the two axis Lines together, and
    // the CoincidentConstraint tying the new centre Point to the origin
    // (see SketchController._pointIdAt's own doc comment).
    expect(controller.constraints.length, 6);
  });

  test(
      'placing an ellipse whose third tap ends up perpendicular-further from the axis than the '
      'second tap relocates the already-placed major Point to the real (longer) major axis instead '
      'of clamping the minor radius down to match it (on-device feedback: "either axis should be '
      'able to be major or minor")', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(20, 0); // centre, away from the origin
    await controller.handleCanvasTap(30, 0); // major point - major radius 10
    final placedMajorId = controller.ellipseMajorPointId!;
    await controller.handleCanvasTap(25, 50); // perpendicular distance from the axis: 50

    expect(controller.errorMessage, isNull);
    expect(controller.ellipses.length, 1);
    final ellipse = controller.ellipses.values.single;
    expect(ellipse.majorPointId, placedMajorId, reason: 'the same Point relocates, rather than a new one appearing');
    expect(ellipse.minorRadius, closeTo(10, 1e-6), reason: 'the originally-placed axis (10) becomes the new minor radius');
    expect(controller.points[ellipse.majorPointId]!.x, closeTo(20, 1e-6));
    expect(controller.points[ellipse.majorPointId]!.y, closeTo(50, 1e-6));
    final major = controller.points[ellipse.majorPointId]!;
    final center = controller.points[ellipse.centerPointId]!;
    final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
    expect(majorRadius, greaterThan(ellipse.minorRadius), reason: 'major >= minor still holds, via the swapped axis');
  });

  test(
      'the major-axis tap landing on the origin (or any other already-existing Point) falls back to '
      'the old clamped (not swapped) behaviour, rather than relocating a Point something else might '
      'depend on for a purely internal axis-relabeling decision', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(10, 0); // centre, away from the origin
    await controller.handleCanvasTap(0, 0); // major point - snaps near the origin
    // Never literally the origin's own id (see _pointIdAt's own "never
    // reuse the origin's own id" fix) - a fresh Point coincident with it
    // instead - but still correctly flagged as "reused", not fresh, since
    // relocating it would violate that very CoincidentConstraint.
    expect(controller.ellipseMajorPointId, isNot(controller.originPointId));
    await controller.handleCanvasTap(5, 50); // perpendicular distance far exceeds the major radius (10)

    expect(controller.errorMessage, isNull);
    final ellipse = controller.ellipses.values.single;
    expect(controller.points[ellipse.majorPointId]!.x, closeTo(0, 1e-9), reason: 'the reused Point never moved');
    expect(controller.points[ellipse.majorPointId]!.y, closeTo(0, 1e-9));
    expect(ellipse.minorRadius, closeTo(10, 1e-6), reason: 'clamped to the (unmoved) major radius, old behaviour');
  });

  test(
      'the same fallback applies to an ordinary reused Point, not just the origin - tapping the '
      'major axis exactly onto an existing Line\'s own endpoint must never silently drag that Line '
      'along for the ride just because this Ellipse\'s own axes get relabeled', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(30, 0);
    await controller.handleCanvasTap(30, 30); // an unrelated Line, one endpoint at (30, 0)
    controller.finishChain();
    controller.exitToSelectMode();
    final line = controller.lines.values.single;
    final sharedPointId = controller.points[line.startPointId]!.x == 30 && controller.points[line.startPointId]!.y == 0
        ? line.startPointId
        : line.endPointId;

    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(20, 0); // centre
    await controller.handleCanvasTap(30, 0); // major point - lands exactly on the Line's own endpoint
    expect(controller.ellipseMajorPointId, sharedPointId, reason: 'sanity check: the tap really did reuse it');
    await controller.handleCanvasTap(25, 50); // perpendicular distance far exceeds the major radius (10)

    expect(controller.errorMessage, isNull);
    final ellipse = controller.ellipses.values.single;
    expect(ellipse.majorPointId, sharedPointId);
    expect(controller.points[sharedPointId]!.x, closeTo(30, 1e-9), reason: 'the shared Line endpoint never moved');
    expect(controller.points[sharedPointId]!.y, closeTo(0, 1e-9));
    expect(ellipse.minorRadius, closeTo(10, 1e-6), reason: 'clamped, not swapped, to protect the shared Point');
  });

  test('tapping an Ellipse in select mode, away from its defining Points, recognizes SelectionKind.ellipse',
      () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // major point
    await controller.handleCanvasTap(5, 4); // minor radius 4
    controller.exitToSelectMode();

    // On the ellipse's boundary at 45 degrees - away from the centre,
    // major-axis Point, AND minor-axis Point (feedback round: the minor
    // axis is now real, independently-selectable geometry too, so tapping
    // exactly on it would hit SelectionKind.point instead).
    const angle = math.pi / 4;
    final boundaryX = 10 * math.cos(angle);
    final boundaryY = 4 * math.sin(angle);
    controller.cursorX = boundaryX;
    controller.cursorY = boundaryY;
    await controller.handleCanvasTap(boundaryX, boundaryY);

    expect(controller.selectionSet.length, 1);
    expect(controller.selectionSet.first.kind, SelectionKind.ellipse);
  });

  test('selecting an Ellipse in dimension mode builds radius+diameter ghosts for both its major and '
      'minor axes', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    final ellipseId = controller.ellipses.keys.single;
    controller.enterDimensionMode();

    // 45 degrees around the boundary - away from the centre, major-axis
    // Point, AND minor-axis Point (see the select-mode test's own comment).
    const angle = math.pi / 4;
    await controller.handleCanvasTap(10 * math.cos(angle), 4 * math.sin(angle));

    expect(controller.dimensionSelection.single.kind, SelectionKind.ellipse);
    expect(controller.dimensionSelection.single.id, ellipseId);
    expect(controller.pendingDimensionOptions.map((g) => g.kind), containsAll([GhostKind.radius, GhostKind.diameter]));
    expect(controller.pendingDimensionOptions.map((g) => g.key), containsAll(['majorradius', 'majordiameter', 'minorradius', 'minordiameter']));
  });

  test('confirming the minor-axis radius ghost PATCHes its DistanceConstraint, feedback round: the '
      'minor axis is now real solver-tracked geometry, not a bare field', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    final ellipseId = controller.ellipses.keys.single;
    final ellipse = controller.ellipses[ellipseId]!;
    expect(ellipse.minorRadius, closeTo(4, 1e-9));
    controller.enterDimensionMode();
    const angle = math.pi / 4;
    await controller.handleCanvasTap(10 * math.cos(angle), 4 * math.sin(angle));

    await controller.confirmGhostValue('minorradius', 7.0);

    expect(controller.errorMessage, isNull);
    // Feedback round: the minor radius is now PATCHed via its own real
    // DistanceConstraint (this fake backend doesn't re-solve/move Points on
    // a constraint edit, mirroring the equivalent Circle radius test above -
    // the real backend does move the actual Points, exercised end-to-end by
    // the backend's own pytest suite).
    final minorConstraint = controller.constraints.values.firstWhere(
      (c) =>
          c is DistanceConstraintDto &&
          ((c.pointAId == ellipse.centerPointId && c.pointBId == ellipse.minorPointId) ||
              (c.pointAId == ellipse.minorPointId && c.pointBId == ellipse.centerPointId)),
    ) as DistanceConstraintDto;
    expect(minorConstraint.distance, closeTo(7.0, 1e-9));
    // Major-axis DistanceConstraint, minor-axis DistanceConstraint, 2
    // AtMidpointConstraints, the PerpendicularConstraint tying the two axis
    // Lines together, and the CoincidentConstraint tying the new centre
    // Point to the origin (see SketchController._pointIdAt's own doc
    // comment).
    expect(controller.constraints.length, 6);
  });

  test('computeDeleteCascade for a directly-selected Ellipse reports just the Ellipse - its own '
      'major-axis constraint is auto-cascaded server-side, not something the client separately '
      'queues for deletion', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    final ellipseId = controller.ellipses.keys.single;

    final cascade =
        controller.computeDeleteCascade([SketchSelection(kind: SelectionKind.ellipse, id: ellipseId)]);

    expect(cascade.ellipses, {ellipseId});
    expect(cascade.points, isEmpty);
    expect(cascade.constraints, isEmpty);
  });

  test('computeDeleteCascade cascades a deleted Point to the Ellipse that references it', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    final ellipse = controller.ellipses.values.single;

    final cascade = controller.computeDeleteCascade(
      [SketchSelection(kind: SelectionKind.point, id: ellipse.majorPointId)],
    );

    expect(cascade.ellipses, {ellipse.id});
  });

  test('computeDeleteCascade cascades a deleted minor-axis Point to the Ellipse that references it '
      '(bug fix: this used to only check the major-axis Point)', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    final ellipse = controller.ellipses.values.single;

    final cascade = controller.computeDeleteCascade(
      [SketchSelection(kind: SelectionKind.point, id: ellipse.minorPointId)],
    );

    expect(cascade.ellipses, {ellipse.id});
  });

  test('computeDeleteCascade cascades a directly-selected axis Line up to its owning Ellipse, and '
      'drops the Line from its own cascade set - bug fix: deleting the Line first would otherwise '
      'leave delete_ellipse trying to delete an already-gone Line (the on-device 404)', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    final ellipse = controller.ellipses.values.single;

    final cascade = controller.computeDeleteCascade(
      [SketchSelection(kind: SelectionKind.line, id: ellipse.majorAxisLineId)],
    );

    expect(cascade.ellipses, {ellipse.id});
    expect(cascade.lines, isNot(contains(ellipse.majorAxisLineId)));
  });

  test('deleteSelected on a directly-selected axis Line deletes the whole Ellipse cleanly with no '
      'error - end-to-end regression test for the on-device 404', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    final ellipseId = controller.ellipses.keys.single;
    final ellipse = controller.ellipses[ellipseId]!;
    controller.exitToSelectMode();
    // A point 1/4 of the way along the major axis Line (centre (0,0) to
    // major point (10,0)) - avoiding the exact midpoint, which hit-tests
    // as its own materializable midpoint target rather than the Line.
    await controller.handleCanvasTap(2.5, 0);
    expect(controller.selectionSet.single.kind, SelectionKind.line);
    expect(controller.selectionSet.single.id, ellipse.majorAxisLineId);

    await controller.deleteSelected();

    expect(controller.errorMessage, isNull);
    expect(controller.ellipses.containsKey(ellipseId), isFalse);
    expect(controller.lines.containsKey(ellipse.majorAxisLineId), isFalse);
    expect(controller.lines.containsKey(ellipse.minorAxisLineId), isFalse);
  });

  group('deleteSelected auto-pruned Point handling (on-device feedback: "when deleting lines, '
      'curves, trimming I end up with floating, redundant points")', () {
    test('a Point the backend reports as auto-pruned is dropped from local state too', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.exitToSelectMode();
      final line = controller.lines.values.single;
      final endPointId = line.endPointId;
      // Off the exact midpoint (which hit-tests as its own materializable
      // target, not the Line - see the Ellipse regression test's own
      // comment above for the same pitfall).
      await controller.handleCanvasTap(3, 0); // selects the Line
      expect(controller.selectionSet.single.kind, SelectionKind.line);
      // Simulate the real backend's own auto-prune (Sketch.delete_line):
      // this Line's own endpoint isn't referenced by anything else, so the
      // backend reports it pruned in the same response.
      backend.prunedPointIdsOnNextDelete = [endPointId];

      await controller.deleteSelected();

      expect(controller.errorMessage, isNull);
      expect(controller.lines.containsKey(line.id), isFalse);
      expect(controller.points.containsKey(endPointId), isFalse);
      backend.prunedPointIdsOnNextDelete = const [];
    });

    test('undo after an auto-pruned delete recreates both the Line and its pruned Point', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.exitToSelectMode();
      final line = controller.lines.values.single;
      final endPointId = line.endPointId;
      await controller.handleCanvasTap(3, 0);
      backend.prunedPointIdsOnNextDelete = [endPointId];
      await controller.deleteSelected();
      expect(controller.canUndo, isTrue);
      backend.prunedPointIdsOnNextDelete = const [];

      await controller.undo();

      expect(controller.errorMessage, isNull);
      expect(controller.lines, hasLength(1));
      final restored = controller.lines.values.single;
      expect(controller.points.containsKey(restored.startPointId), isTrue);
      expect(controller.points.containsKey(restored.endPointId), isTrue);
      expect(controller.points[restored.endPointId]!.x, 10.0);
      expect(controller.points[restored.endPointId]!.y, 0.0);
    });

    test('a Point both directly selected and reported as auto-pruned is never deleted twice (no 404)',
        () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.exitToSelectMode();
      final line = controller.lines.values.single;
      final endPointId = line.endPointId;
      // Directly select both the Line and its own endpoint Point (e.g. a
      // "select all" style selection) - the endpoint would otherwise get a
      // second, explicit DELETE call after the Line's own delete already
      // auto-pruned it server-side, which would 404 against the real
      // backend.
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: line.id));
      controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: endPointId));
      backend.prunedPointIdsOnNextDelete = [endPointId];

      await controller.deleteSelected();

      expect(controller.errorMessage, isNull);
      expect(controller.points.containsKey(endPointId), isFalse);
      backend.prunedPointIdsOnNextDelete = const [];
    });
  });

  group('Ellipse closed-form drag (same on-device bug/fix as Circle/Arc - both of an Ellipse\'s own '
      'radius DistanceConstraints are provisional too, see the backend Ellipse docstring)', () {
    test('dragging the centre translates every axis Point by the same delta, both radii and the '
        'rotation unchanged, with zero solver/network calls', () async {
      controller.selectDrawTool(SketchTool.ellipse);
      // Off the origin on purpose - the origin itself can never be dragged
      // (see beginPointDrag's own origin guard), and this test drags the
      // centre.
      await controller.handleCanvasTap(20, 20); // center
      await controller.handleCanvasTap(30, 20); // major point - radius 10
      await controller.handleCanvasTap(25, 24); // minor radius 4
      controller.exitToSelectMode();
      final ellipse = controller.ellipses.values.single;
      final majorBefore = controller.points[ellipse.majorPointId]!;
      final majorNegBefore = controller.points[ellipse.majorPointNegId]!;
      final minorBefore = controller.points[ellipse.minorPointId]!;
      final minorNegBefore = controller.points[ellipse.minorPointNegId]!;

      backend.requestLog.clear();
      final center0 = controller.points[ellipse.centerPointId]!;
      controller.cursorX = center0.x;
      controller.cursorY = center0.y;
      expect(controller.beginPointDrag(ellipse.centerPointId), isTrue);
      await controller.updatePointDrag(center0.x + 5, center0.y + 5); // centre moves (5, 5)

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse,
          reason: 'the closed-form path never needs to solve anything');
      final majorAfter = controller.points[ellipse.majorPointId]!;
      final majorNegAfter = controller.points[ellipse.majorPointNegId]!;
      final minorAfter = controller.points[ellipse.minorPointId]!;
      final minorNegAfter = controller.points[ellipse.minorPointNegId]!;
      expect(majorAfter.x, closeTo(majorBefore.x + 5, 1e-9));
      expect(majorAfter.y, closeTo(majorBefore.y + 5, 1e-9));
      expect(majorNegAfter.x, closeTo(majorNegBefore.x + 5, 1e-9));
      expect(majorNegAfter.y, closeTo(majorNegBefore.y + 5, 1e-9));
      expect(minorAfter.x, closeTo(minorBefore.x + 5, 1e-9));
      expect(minorAfter.y, closeTo(minorBefore.y + 5, 1e-9));
      expect(minorNegAfter.x, closeTo(minorNegBefore.x + 5, 1e-9));
      expect(minorNegAfter.y, closeTo(minorNegBefore.y + 5, 1e-9));
    });

    test('dragging the major-axis Point resizes and rotates the whole ellipse, carrying the minor '
        'radius along at its old magnitude rather than recomputing it - the exact scenario that used '
        'to collapse toward zero under the general solver path', () async {
      controller.selectDrawTool(SketchTool.ellipse);
      await controller.handleCanvasTap(0, 0); // center
      await controller.handleCanvasTap(10, 0); // major point, angle 0, radius 10
      await controller.handleCanvasTap(5, 4); // minor radius 4
      controller.exitToSelectMode();
      final ellipse = controller.ellipses.values.single;

      backend.requestLog.clear();
      final major0 = controller.points[ellipse.majorPointId]!;
      controller.cursorX = major0.x;
      controller.cursorY = major0.y;
      expect(controller.beginPointDrag(ellipse.majorPointId), isTrue);
      // Rotate the major axis to 90 degrees and stretch it to radius 20.
      await controller.updatePointDrag(0, 20);

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
      final major = controller.points[ellipse.majorPointId]!;
      expect(major.x, closeTo(0, 1e-6));
      expect(major.y, closeTo(20, 1e-6));
      final majorNeg = controller.points[ellipse.majorPointNegId]!;
      expect(majorNeg.x, closeTo(0, 1e-6));
      expect(majorNeg.y, closeTo(-20, 1e-6));
      // Minor axis rotates to stay perpendicular (now pointing along -X/+X)
      // but keeps its own old radius (4), not the major's new one.
      final minor = controller.points[ellipse.minorPointId]!;
      final minorRadius = math.sqrt(math.pow(minor.x, 2) + math.pow(minor.y, 2));
      expect(minorRadius, closeTo(4, 1e-6), reason: 'minor radius must track its own old value, not collapse');
      expect(minor.y, closeTo(0, 1e-6), reason: 'minor axis must stay perpendicular to the new major axis');
    });

    test('dragging the minor-axis Point rescales only the minor radius, projected onto the '
        'perpendicular axis - the major axis is untouched', () async {
      controller.selectDrawTool(SketchTool.ellipse);
      await controller.handleCanvasTap(0, 0); // center
      await controller.handleCanvasTap(10, 0); // major point, radius 10
      await controller.handleCanvasTap(5, 4); // minor radius 4
      controller.exitToSelectMode();
      final ellipse = controller.ellipses.values.single;

      backend.requestLog.clear();
      final minor0 = controller.points[ellipse.minorPointId]!;
      controller.cursorX = minor0.x;
      controller.cursorY = minor0.y;
      expect(controller.beginPointDrag(ellipse.minorPointId), isTrue);
      await controller.updatePointDrag(0, 9); // minor point dragged out to radius 9

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
      final minor = controller.points[ellipse.minorPointId]!;
      expect(minor.x, closeTo(0, 1e-6));
      expect(minor.y, closeTo(9, 1e-6));
      final major = controller.points[ellipse.majorPointId]!;
      expect(major.x, closeTo(10, 1e-6), reason: 'major axis must be untouched by a minor-axis drag');
      expect(major.y, closeTo(0, 1e-6));
    });

    test('once the minor-axis negative Point is gone (no longer intact), dragging the centre '
        'falls back to the ordinary drag path instead of the closed-form one', () async {
      controller.selectDrawTool(SketchTool.ellipse);
      // Off the origin (unlike every other test in this group) - a
      // grounded centre with real (non-provisional) AtMidpointConstraints
      // still attached to it is a pre-existing rigidity-analysis quirk
      // (unrelated to this change: the *general* path already can't drag
      // such a centre even while the Ellipse is otherwise untouched) that
      // would trip this test's own general-path fallback assertion below
      // for a reason that has nothing to do with what this test verifies.
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(30, 20);
      await controller.handleCanvasTap(25, 24);
      controller.exitToSelectMode();
      final ellipse = controller.ellipses.values.single;
      // Direct local removal rather than deleteSelected(): a real delete
      // cascades the minor axis Line (and, in the fake backend, leaves its
      // now-dangling AtMidpoint/Perpendicular constraints behind) - an
      // unrelated fixture quirk that trips the *general* solver path's own
      // over-constrained gating before this test's actual target
      // ([_intactEllipseForPoint]'s live points-map check) ever gets
      // exercised. Removing the Point directly from the local cache is
      // exactly what that check reads, with no other side effects.
      controller.points.remove(ellipse.minorPointNegId);
      final center0 = controller.points[ellipse.centerPointId]!;
      controller.cursorX = center0.x;
      controller.cursorY = center0.y;
      expect(controller.beginPointDrag(ellipse.centerPointId), isTrue);
      await controller.updatePointDrag(30, 30);

      // The closed-form path (which translates the whole shape and never touches the constraint clamp) didn't run:
      // this frame went through the general clamp instead.
      expect(controller.dragStats.frames, 1);
    });
  });

  group('EllipseArc closed-form drag (same on-device bug/fix as Ellipse - both of an EllipseArc\'s '
      'own radius DistanceConstraints are provisional too - generalized to also carry the '
      'curve-tracking start/end Points along, which a plain Ellipse has none of)', () {
    Future<SketchEllipseArcView> placeArc() async {
      controller.selectDrawTool(SketchTool.ellipseArc);
      await controller.handleCanvasTap(20, 20); // center
      await controller.handleCanvasTap(30, 20); // major point - radius 10
      await controller.handleCanvasTap(25, 24); // minor radius 4
      await controller.handleCanvasTap(20, 24); // start angle: local (0, 4) -> pi/2
      await controller.handleCanvasTap(10, 20); // end angle: local (-10, 0) -> pi
      return controller.ellipseArcs.values.single;
    }

    test('dragging the centre translates every Point (major/minor/start/end) by the same delta, '
        'both radii and the rotation unchanged, with zero solver/network calls', () async {
      final ellipseArc = await placeArc();
      final majorBefore = controller.points[ellipseArc.majorPointId]!;
      final minorBefore = controller.points[ellipseArc.minorPointId]!;
      final startBefore = controller.points[ellipseArc.startPointId]!;
      final endBefore = controller.points[ellipseArc.endPointId]!;

      backend.requestLog.clear();
      final center0 = controller.points[ellipseArc.centerPointId]!;
      controller.cursorX = center0.x;
      controller.cursorY = center0.y;
      expect(controller.beginPointDrag(ellipseArc.centerPointId), isTrue);
      await controller.updatePointDrag(center0.x + 5, center0.y + 5);

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse,
          reason: 'the closed-form path never needs to solve anything');
      final majorAfter = controller.points[ellipseArc.majorPointId]!;
      final minorAfter = controller.points[ellipseArc.minorPointId]!;
      final startAfter = controller.points[ellipseArc.startPointId]!;
      final endAfter = controller.points[ellipseArc.endPointId]!;
      expect(majorAfter.x, closeTo(majorBefore.x + 5, 1e-9));
      expect(majorAfter.y, closeTo(majorBefore.y + 5, 1e-9));
      expect(minorAfter.x, closeTo(minorBefore.x + 5, 1e-9));
      expect(minorAfter.y, closeTo(minorBefore.y + 5, 1e-9));
      expect(startAfter.x, closeTo(startBefore.x + 5, 1e-9));
      expect(startAfter.y, closeTo(startBefore.y + 5, 1e-9));
      expect(endAfter.x, closeTo(endBefore.x + 5, 1e-9));
      expect(endAfter.y, closeTo(endBefore.y + 5, 1e-9));
    });

    test('dragging the major-axis Point resizes and rotates the ellipse, carries the minor radius '
        'along at its old magnitude, and re-projects start/end onto the new curve at their own '
        'unchanged parametric angle rather than leaving them off-curve', () async {
      final ellipseArc = await placeArc();
      final center = controller.points[ellipseArc.centerPointId]!;

      backend.requestLog.clear();
      final major0 = controller.points[ellipseArc.majorPointId]!;
      controller.cursorX = major0.x;
      controller.cursorY = major0.y;
      expect(controller.beginPointDrag(ellipseArc.majorPointId), isTrue);
      // Rotate the major axis to 90 degrees and stretch it to radius 20.
      await controller.updatePointDrag(center.x, center.y + 20);

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
      final major = controller.points[ellipseArc.majorPointId]!;
      expect(major.x, closeTo(center.x, 1e-6));
      expect(major.y, closeTo(center.y + 20, 1e-6));
      final minor = controller.points[ellipseArc.minorPointId]!;
      final minorRadius = math.sqrt(math.pow(minor.x - center.x, 2) + math.pow(minor.y - center.y, 2));
      expect(minorRadius, closeTo(4, 1e-6), reason: 'minor radius must track its own old value, not collapse');
      // Neither start nor end sits at a nameable world position after a
      // 90-degree rotation + non-uniform stretch (their own local (u, v) is
      // fixed, but the transform from local to world isn't a plain rotation
      // once the two radii differ) - checked against the new curve's own
      // implicit equation instead, in the new rotated frame (rotation is
      // now pi/2, so world (x, y) -> local (u, v) is a -pi/2 rotation).
      double localAngle(SketchPointView p) {
        final localX = (p.x - center.x) * math.cos(-math.pi / 2) - (p.y - center.y) * math.sin(-math.pi / 2);
        final localY = (p.x - center.x) * math.sin(-math.pi / 2) + (p.y - center.y) * math.cos(-math.pi / 2);
        return math.atan2(localY / minorRadius, localX / 20);
      }

      expect(localAngle(controller.points[ellipseArc.startPointId]!), closeTo(math.pi / 2, 1e-6),
          reason: 'start must keep its own pi/2 parametric angle, re-anchored onto the new curve');
      // atan2's own branch cut: +pi and -pi are the same angle here, so
      // compare the magnitude rather than the signed value.
      expect(localAngle(controller.points[ellipseArc.endPointId]!).abs(), closeTo(math.pi, 1e-6),
          reason: 'end must keep its own pi parametric angle, re-anchored onto the new curve');
    });

    test('dragging the minor-axis Point within the major radius rescales only the minor radius, '
        'projected onto the perpendicular axis - the major axis is untouched', () async {
      final ellipseArc = await placeArc();
      final center = controller.points[ellipseArc.centerPointId]!;

      backend.requestLog.clear();
      final minor0 = controller.points[ellipseArc.minorPointId]!;
      controller.cursorX = minor0.x;
      controller.cursorY = minor0.y;
      expect(controller.beginPointDrag(ellipseArc.minorPointId), isTrue);
      await controller.updatePointDrag(center.x, center.y + 9); // minor radius 9, still under major (10)

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
      final minor = controller.points[ellipseArc.minorPointId]!;
      expect(minor.x, closeTo(center.x, 1e-6));
      expect(minor.y, closeTo(center.y + 9, 1e-6));
      final major = controller.points[ellipseArc.majorPointId]!;
      expect(major.x, closeTo(30, 1e-6), reason: 'major axis must be untouched by a minor-axis drag');
      expect(major.y, closeTo(20, 1e-6));
    });

    test('dragging the minor-axis Point past the major radius is clamped, not swapped - unlike a '
        'plain Ellipse, an EllipseArc cannot let its axes exchange roles mid-drag', () async {
      final ellipseArc = await placeArc();
      final center = controller.points[ellipseArc.centerPointId]!;

      final minor0 = controller.points[ellipseArc.minorPointId]!;
      controller.cursorX = minor0.x;
      controller.cursorY = minor0.y;
      expect(controller.beginPointDrag(ellipseArc.minorPointId), isTrue);
      await controller.updatePointDrag(center.x, center.y + 25); // far past the major radius (10)

      final minor = controller.points[ellipseArc.minorPointId]!;
      final minorRadius = math.sqrt(math.pow(minor.x - center.x, 2) + math.pow(minor.y - center.y, 2));
      expect(minorRadius, closeTo(10, 1e-6), reason: 'clamped at the major radius, not left to exceed it');
      final major = controller.points[ellipseArc.majorPointId]!;
      expect(major.x, closeTo(30, 1e-6), reason: 'major must stay exactly where it was - never swapped');
      expect(major.y, closeTo(20, 1e-6));
    });

    test('dragging the major-axis Point shorter than the current minor radius is clamped at the '
        'minor radius, the symmetric case of the minor-past-major clamp above', () async {
      final ellipseArc = await placeArc();
      final center = controller.points[ellipseArc.centerPointId]!;

      final major0 = controller.points[ellipseArc.majorPointId]!;
      controller.cursorX = major0.x;
      controller.cursorY = major0.y;
      expect(controller.beginPointDrag(ellipseArc.majorPointId), isTrue);
      await controller.updatePointDrag(center.x + 1, center.y); // far shorter than the minor radius (4)

      final major = controller.points[ellipseArc.majorPointId]!;
      final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
      expect(majorRadius, closeTo(4, 1e-6), reason: 'clamped at the minor radius, not left to go below it');
    });

    test('dragging the start Point re-projects it onto the curve at the drag target\'s own '
        'parametric angle, leaving centre/major/minor/end untouched', () async {
      final ellipseArc = await placeArc();
      final center = controller.points[ellipseArc.centerPointId]!;
      final majorBefore = controller.points[ellipseArc.majorPointId]!;
      final minorBefore = controller.points[ellipseArc.minorPointId]!;
      final endBefore = controller.points[ellipseArc.endPointId]!;

      backend.requestLog.clear();
      final start0 = controller.points[ellipseArc.startPointId]!;
      controller.cursorX = start0.x;
      controller.cursorY = start0.y;
      expect(controller.beginPointDrag(ellipseArc.startPointId), isTrue);
      // Dragged toward local angle 0 (straight along the major axis).
      await controller.updatePointDrag(center.x + 30, center.y);

      expect(backend.requestLog.any((r) => r.contains('/solve')), isFalse);
      final start = controller.points[ellipseArc.startPointId]!;
      expect(start.x, closeTo(center.x + 10, 1e-4), reason: 'projected onto the curve, not the raw drag target');
      expect(start.y, closeTo(center.y, 1e-4));
      final major = controller.points[ellipseArc.majorPointId]!;
      final minor = controller.points[ellipseArc.minorPointId]!;
      final end = controller.points[ellipseArc.endPointId]!;
      expect(major.x, closeTo(majorBefore.x, 1e-9));
      expect(major.y, closeTo(majorBefore.y, 1e-9));
      expect(minor.x, closeTo(minorBefore.x, 1e-9));
      expect(minor.y, closeTo(minorBefore.y, 1e-9));
      expect(end.x, closeTo(endBefore.x, 1e-9));
      expect(end.y, closeTo(endBefore.y, 1e-9));
    });

    test('a confirmed minor dimension drives: the minor tip cannot be grabbed, so no drag can overwrite '
        'the dimension (it used to be re-PATCHed with the clamped dragged value)', () async {
      final ellipseArc = await placeArc();
      final center = controller.points[ellipseArc.centerPointId]!;
      final minorConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().firstWhere((c) =>
          (c.pointAId == ellipseArc.centerPointId && c.pointBId == ellipseArc.minorPointId) ||
          (c.pointAId == ellipseArc.minorPointId && c.pointBId == ellipseArc.centerPointId));
      controller.constraints[minorConstraint.id] = DistanceConstraintDto(
        id: minorConstraint.id,
        pointAId: minorConstraint.pointAId,
        pointBId: minorConstraint.pointBId,
        distance: minorConstraint.distance,
        provisional: false,
      );

      final minor0 = controller.points[ellipseArc.minorPointId]!;
      controller.cursorX = minor0.x;
      controller.cursorY = minor0.y;
      expect(controller.beginPointDrag(ellipseArc.minorPointId), isFalse);

      final unchanged = controller.constraints[minorConstraint.id] as DistanceConstraintDto;
      expect(unchanged.distance, closeTo(minorConstraint.distance, 1e-9));
      expect(center, isNotNull);
    });

    test('once a defining Point is gone (no longer intact), dragging the major Point falls back to '
        'the ordinary drag path instead of the closed-form one', () async {
      final ellipseArc = await placeArc();
      controller.points.remove(ellipseArc.startPointId);
      final major0 = controller.points[ellipseArc.majorPointId]!;
      controller.cursorX = major0.x;
      controller.cursorY = major0.y;
      expect(controller.beginPointDrag(ellipseArc.majorPointId), isTrue);
      await controller.updatePointDrag(major0.x, major0.y + 20);

      // The closed-form path (which rotates the whole shape and never touches the constraint clamp) didn't run:
      // this frame went through the general clamp instead.
      expect(controller.dragStats.frames, 1);
    });
  });

  // --- Partial-ellipse (EllipseArc) tool -------------------------------------

  test('activeDrawGhost previews a plain circle while only the ellipse-arc center is placed', () async {
    controller.selectDrawTool(SketchTool.ellipseArc);
    await controller.handleCanvasTap(2, 2);
    expect(controller.ellipseArcInProgress, isTrue);
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<CircleGhost>());
  });

  test(
      'activeDrawGhost previews the ellipse outline (clamped minor radius) once center and major '
      'point are placed, then the swept EllipseArcGhost once the minor radius is fixed too', () async {
    controller.selectDrawTool(SketchTool.ellipseArc);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // major point - major radius 10
    controller.cursorX = 5;
    controller.cursorY = 4;
    final ellipseGhost = controller.activeDrawGhost;
    expect(ellipseGhost, isA<EllipseGhost>());

    await controller.handleCanvasTap(5, 4); // minor radius 4 (perpendicular distance)
    expect(controller.ellipseArcMinorRadius, closeTo(4, 1e-9));
    controller.cursorX = 0;
    controller.cursorY = 4;
    final arcGhost = controller.activeDrawGhost;
    expect(arcGhost, isA<EllipseArcGhost>());
  });

  test(
      'the ellipse-arc tool places center, major point, minor radius, start angle, then end angle '
      'across five taps, creating one EllipseArc with real major/minor/start/end Points, '
      'construction axis Lines, and the full Distance+Perpendicular+PointOnEllipse constraint set '
      'app.sketch.models.add_ellipse_arc builds server-side', () async {
    controller.selectDrawTool(SketchTool.ellipseArc);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // major point - major radius 10, rotation 0
    await controller.handleCanvasTap(5, 4); // minor radius 4 (perpendicular distance)
    await controller.handleCanvasTap(0, 4); // start angle: local (0, 4) -> pi/2
    await controller.handleCanvasTap(-10, 0); // end angle: local (-10, 0) -> pi

    expect(controller.errorMessage, isNull);
    expect(controller.ellipseArcInProgress, isFalse);
    expect(controller.ellipseArcs.length, 1);
    final ellipseArc = controller.ellipseArcs.values.single;
    expect(ellipseArc.minorRadius, closeTo(4, 1e-9));
    expect(controller.points[ellipseArc.majorPointId]!.x, closeTo(10, 1e-9));
    expect(controller.points[ellipseArc.majorPointId]!.y, closeTo(0, 1e-9));
    expect(controller.points[ellipseArc.minorPointId]!.x, closeTo(0, 1e-9));
    expect(controller.points[ellipseArc.minorPointId]!.y, closeTo(4, 1e-9));
    // Start/end Points placed exactly on the curve at the tapped angles -
    // pi/2 (major axis frame) is (0, minorRadius) = (0, 4); pi is
    // (-majorRadius, 0) = (-10, 0), both already axis-aligned since rotation
    // is 0 here.
    expect(controller.points[ellipseArc.startPointId]!.x, closeTo(0, 1e-6));
    expect(controller.points[ellipseArc.startPointId]!.y, closeTo(4, 1e-6));
    expect(controller.points[ellipseArc.endPointId]!.x, closeTo(-10, 1e-6));
    expect(controller.points[ellipseArc.endPointId]!.y, closeTo(0, 1e-6));
    // No negative/opposite axis tips (unlike Ellipse) - center-to-tip spoke
    // Lines only, see EllipseArc's own docstring.
    final majorAxisLine = controller.lines[ellipseArc.majorAxisLineId]!;
    final minorAxisLine = controller.lines[ellipseArc.minorAxisLineId]!;
    expect(majorAxisLine.construction, isTrue);
    expect(minorAxisLine.construction, isTrue);
    expect({majorAxisLine.startPointId, majorAxisLine.endPointId},
        {ellipseArc.centerPointId, ellipseArc.majorPointId});
    expect({minorAxisLine.startPointId, minorAxisLine.endPointId},
        {ellipseArc.centerPointId, ellipseArc.minorPointId});
    // Major-axis DistanceConstraint, minor-axis DistanceConstraint, the
    // PerpendicularConstraint, 2 PointOnEllipseConstraints (start/end), and
    // the CoincidentConstraint tying the new centre Point to the origin
    // (see SketchController._pointIdAt's own doc comment).
    expect(controller.constraints.length, 6);
  });

  test('tapping an EllipseArc in select mode recognizes SelectionKind.ellipseArc', () async {
    controller.selectDrawTool(SketchTool.ellipseArc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    await controller.handleCanvasTap(0, 4);
    await controller.handleCanvasTap(-10, 0);
    controller.exitToSelectMode();

    // Exactly on the swept quarter-arc at local angle 3*pi/4 (midway between
    // the pi/2 start and pi end): (10*cos(3pi/4), 4*sin(3pi/4)).
    await controller.handleCanvasTap(-7.0710678, 2.8284271);

    expect(controller.selectionSet.length, 1);
    expect(controller.selectionSet.single.kind, SelectionKind.ellipseArc);
  });

  test(
      'computeDeleteCascade cascades a directly-selected axis Line up to its owning EllipseArc, and '
      'drops the Line from its own cascade set - mirrors the analogous Ellipse fix', () async {
    controller.selectDrawTool(SketchTool.ellipseArc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    await controller.handleCanvasTap(0, 4);
    await controller.handleCanvasTap(-10, 0);
    final ellipseArc = controller.ellipseArcs.values.single;

    final cascade = controller.computeDeleteCascade(
      [SketchSelection(kind: SelectionKind.line, id: ellipseArc.majorAxisLineId)],
    );

    expect(cascade.ellipseArcs, {ellipseArc.id});
    expect(cascade.lines, isNot(contains(ellipseArc.majorAxisLineId)));
  });

  test('deleting an EllipseArc removes its axis Lines, prunes orphaned Points, and undo restores it',
      () async {
    controller.selectDrawTool(SketchTool.ellipseArc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);
    await controller.handleCanvasTap(0, 4);
    await controller.handleCanvasTap(-10, 0);
    final ellipseArc = controller.ellipseArcs.values.single;

    controller.exitToSelectMode();
    controller.selectEntity(SketchSelection(kind: SelectionKind.ellipseArc, id: ellipseArc.id));
    // Mirrors the real backend's delete_ellipse_arc: centre/major/minor/
    // start/end are all pruned as part of deleting the EllipseArc itself
    // (nothing else references them) - the tap at (0, 0) created a new
    // Point coincident-constrained to the sketch's own origin (see
    // SketchController._pointIdAt's own doc comment), not a literal reuse
    // of the origin Point's own id, so centre is a real, prunable Point
    // here too.
    backend.prunedPointIdsOnNextDelete = [
      ellipseArc.centerPointId,
      ellipseArc.majorPointId,
      ellipseArc.minorPointId,
      ellipseArc.startPointId,
      ellipseArc.endPointId,
    ];

    await controller.deleteSelected();

    expect(controller.ellipseArcs, isEmpty);
    expect(controller.lines, isEmpty);
    expect(controller.points.length, 1);
    expect(controller.points.keys.single, controller.originPointId);

    await controller.undo();

    expect(controller.ellipseArcs.length, 1);
    final restored = controller.ellipseArcs.values.single;
    expect(restored.minorRadius, closeTo(4, 1e-9));
  });

  // --- Phase 6.2.5: Spline tool ---------------------------------------------

  test('activeDrawGhost previews nothing while no through-point has been placed yet', () async {
    controller.selectDrawTool(SketchTool.spline);

    expect(controller.splineInProgress, isFalse);
    expect(controller.activeDrawGhost, isNull);
  });

  test('activeDrawGhost previews the straight-segment polyline through every placed through-point '
      'plus the cursor, while the spline is in progress', () async {
    controller.selectDrawTool(SketchTool.spline);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    controller.cursorX = 10;
    controller.cursorY = 0;

    expect(controller.splineInProgress, isTrue);
    final ghost = controller.activeDrawGhost;
    expect(ghost, isA<SplineGhost>());
    final spline = ghost as SplineGhost;
    expect(spline.throughPoints, [(0.0, 0.0), (5.0, 5.0)]);
    expect(spline.cursor, (10.0, 0.0));
  });

  test('the spline tool accumulates through-points across taps with no entity created until Finish, '
      'then commits exactly one Spline spanning every placed through-point', () async {
    controller.selectDrawTool(SketchTool.spline);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    expect(controller.splines, isEmpty);

    await controller.handleCanvasTap(10, 0);
    await controller.finishSpline();

    expect(controller.splineInProgress, isFalse);
    expect(controller.splines.length, 1);
    final spline = controller.splines.values.single;
    expect(spline.throughPointIds.length, 3);
    expect(controller.points[spline.throughPointIds[0]]!.x, closeTo(0, 1e-9));
    expect(controller.points[spline.throughPointIds[1]]!.x, closeTo(5, 1e-9));
    expect(controller.points[spline.throughPointIds[2]]!.x, closeTo(10, 1e-9));
    // 2 segments (3 through-points) * 2 control points each.
    expect(spline.controlPointIds.length, 4);
  });

  test('finishSpline with fewer than 2 through-points clears the in-progress state without creating '
      'a Spline', () async {
    controller.selectDrawTool(SketchTool.spline);
    await controller.handleCanvasTap(0, 0);

    await controller.finishSpline();

    expect(controller.splines, isEmpty);
    expect(controller.splineInProgress, isFalse);
  });

  test('tapping a Spline in select mode, away from its through-points, recognizes SelectionKind.spline',
      () async {
    controller.selectDrawTool(SketchTool.spline);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.finishSpline();
    controller.exitToSelectMode();

    // Midway along the (degenerate, colinear-control-point) 2-through-point
    // spline - away from both through-points.
    await controller.handleCanvasTap(5, 0);

    expect(controller.selectionSet.length, 1);
    expect(controller.selectionSet.first.kind, SelectionKind.spline);
  });

  test('computeDeleteCascade for a directly-selected Spline reports just the Spline', () async {
    controller.selectDrawTool(SketchTool.spline);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.finishSpline();
    final splineId = controller.splines.keys.single;

    final cascade =
        controller.computeDeleteCascade([SketchSelection(kind: SelectionKind.spline, id: splineId)]);

    expect(cascade.splines, {splineId});
    expect(cascade.points, isEmpty);
  });

  test('computeDeleteCascade cascades a deleted through-point to the Spline that references it',
      () async {
    controller.selectDrawTool(SketchTool.spline);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.finishSpline();
    final spline = controller.splines.values.single;

    // .last, not .first: the first tap at (0, 0) snaps onto the sketch
    // origin, which computeDeleteCascade deliberately never cascades from
    // (the origin can't be deleted - see its own `pointIds.add` guard) -
    // .last is the second tap's own real, non-origin Point.
    final cascade = controller.computeDeleteCascade(
      [SketchSelection(kind: SelectionKind.point, id: spline.throughPointIds.last)],
    );

    expect(cascade.splines, {spline.id});
  });

  test('deleteSelected removes a Spline entirely from local state', () async {
    controller.selectDrawTool(SketchTool.spline);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.finishSpline();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(5, 0);
    expect(controller.selection?.kind, SelectionKind.spline);

    await controller.deleteSelected();

    expect(controller.splines, isEmpty);
  });

  // --- Phase 6.2.6: Text tool -------------------------------------------

  test('activeDrawGhost is always null for the text tool, a single self-terminating tap like the '
      'point tool', () {
    controller.selectDrawTool(SketchTool.text);

    expect(controller.activeDrawGhost, isNull);
  });

  test('the text tool places one Text entity per tap, with default content at the backend\'s '
      'default font/size/rotation', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);

    expect(controller.texts.length, 1);
    final text = controller.texts.values.single;
    expect(text.content, 'Text');
    expect(text.font, 'Open Sans');
    expect(text.size, 10.0);
    expect(text.rotationDegrees, 0.0);
    expect(text.construction, isFalse);
    expect(controller.points[text.anchorPointId]!.x, closeTo(5, 1e-9));
    expect(controller.points[text.anchorPointId]!.y, closeTo(5, 1e-9));
  });

  test('on-device feedback ("after placing the locating point, user should be sent straight to '
      'the text edit tool"): placing a Text exits to Select mode, selects it, and opens '
      'TextValueBar - in both the 2D canvas and the 3D-embedded viewport, since both funnel '
      'through the same handleCanvasTap', () async {
    controller.selectDrawTool(SketchTool.text);

    await controller.handleCanvasTap(5, 5);

    final textId = controller.texts.keys.single;
    expect(controller.mode, SketchMode.select);
    expect(controller.selectionSet, hasLength(1));
    expect(controller.selection?.kind, SelectionKind.text);
    expect(controller.selection?.id, textId);
    expect(controller.textBarTextId, textId);
    // Not the ribbon too - see _clickTextTool's own doc comment on why
    // showing both would be redundant.
    expect(controller.ribbonVisible, isFalse);
    // The bounding box/handles this unlocks are gated on being the
    // current selection (SketchController.textBox's own doc comment) -
    // confirming they're actually reachable now, not just the selection
    // bookkeeping.
    expect(controller.textBox(controller.texts[textId]!), isNotNull);
  });

  test('creating a Text entity fetches and caches its preview outline', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);
    final text = controller.texts.values.single;

    final contours = controller.textAbsoluteContours(text);

    expect(contours, isNotNull);
    expect(contours!.length, 1);
    expect(contours.first.outer.length, 4);
    // Default content 'Text' (4 chars) * size 10 * 0.6 = 24 width (see the
    // fake backend's own textPreview).
    expect(contours.first.outer[1].$1 - contours.first.outer[0].$1, closeTo(24, 1e-6));
  });

  test('moving a Text entity\'s anchor Point repositions its cached preview contours with no '
      're-fetch - see SketchTextContourOffsets\'s own doc comment for why', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);
    final text = controller.texts.values.single;
    final before = controller.textAbsoluteContours(text)!.first.outer[0];
    final requestCountBefore = backend.requestLog.length;

    controller.points[text.anchorPointId] = SketchPointView(id: text.anchorPointId, x: 25, y: 25);

    final after = controller.textAbsoluteContours(controller.texts[text.id]!)!.first.outer[0];
    expect(after.$1 - before.$1, closeTo(20, 1e-9));
    expect(after.$2 - before.$2, closeTo(20, 1e-9));
    expect(backend.requestLog.length, requestCountBefore);
  });

  test('tapping inside a Text entity\'s filled shape, in select mode, recognizes '
      'SelectionKind.text', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(0, 0); // anchor snaps to the origin
    controller.exitToSelectMode();

    // Default 'Text' content -> a 24x10 rectangle from (0, 0) to (24, 10)
    // (see the fake backend's own textPreview) - well inside it,
    // but deliberately off both the center (12, 5) and corner (24, 10)
    // handles (§2.3's own dimension-usable construction-snap targets -
    // see SketchController._nearestTextHandleAt's own doc comment), which
    // now win over a plain fill hit the same way a Line's own midpoint
    // already does.
    await controller.handleCanvasTap(6, 3);

    expect(controller.selectionSet.length, 1);
    expect(controller.selectionSet.first.kind, SelectionKind.text);
  });

  test('computeDeleteCascade for a directly-selected Text reports just the Text', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);
    final textId = controller.texts.keys.single;

    final cascade =
        controller.computeDeleteCascade([SketchSelection(kind: SelectionKind.text, id: textId)]);

    expect(cascade.texts, {textId});
    expect(cascade.points, isEmpty);
  });

  test('computeDeleteCascade cascades a deleted anchor Point to the Text that references it',
      () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);
    final text = controller.texts.values.single;

    final cascade = controller.computeDeleteCascade(
      [SketchSelection(kind: SelectionKind.point, id: text.anchorPointId)],
    );

    expect(cascade.texts, {text.id});
  });

  test('deleteSelected removes a Text entirely from local state', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(0, 0);
    controller.exitToSelectMode();
    await controller.handleCanvasTap(6, 3); // off-center - see the sibling test's own doc comment
    expect(controller.selection?.kind, SelectionKind.text);

    await controller.deleteSelected();

    expect(controller.texts, isEmpty);
  });

  test('toggleSelectedConstruction flips a Text entity\'s construction flag', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(0, 0);
    controller.exitToSelectMode();
    await controller.handleCanvasTap(6, 3); // off-center - see the sibling test's own doc comment
    expect(controller.selectedIsConstruction, isFalse);

    await controller.toggleSelectedConstruction();

    expect(controller.texts.values.single.construction, isTrue);
  });

  group('multi-selection Make Construction/Make Solid (on-device feedback)', () {
    Future<void> placeTwoLines() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(5, 5);
      await controller.handleCanvasTap(15, 5);
      controller.finishChain();
      await controller.handleCanvasTap(5, 50);
      await controller.handleCanvasTap(15, 50);
      controller.finishChain();
      controller.exitToSelectMode();
    }

    test('offers only Make Const. when every selected Line is solid', () async {
      await placeTwoLines();
      controller.selectInRect(const Rect.fromLTRB(0, 0, 20, 60));
      expect(controller.selectionSet.length, greaterThanOrEqualTo(2));

      final toggles = controller.availableConstructionToggles;

      expect(toggles.showMakeConstruction, isTrue);
      expect(toggles.showMakeSolid, isFalse);
    });

    test('setSelectedConstruction(true) marks every selected Line construction at once', () async {
      await placeTwoLines();
      controller.selectInRect(const Rect.fromLTRB(0, 0, 20, 60));

      await controller.setSelectedConstruction(true);

      expect(controller.lines.values.every((line) => line.construction), isTrue);
    });

    test('offers both Make Const. and Make Solid once the selection mixes construction and solid '
        'entities', () async {
      await placeTwoLines();
      final firstLineId = controller.lines.keys.first;
      controller.selectInRect(const Rect.fromLTRB(4, 4, 16, 6)); // just the first Line + endpoints
      expect(controller.selectionSet.any((s) => s.kind == SelectionKind.line && s.id == firstLineId),
          isTrue);
      await controller.setSelectedConstruction(true);
      expect(controller.lines[firstLineId]!.construction, isTrue);

      controller.selectInRect(const Rect.fromLTRB(0, 0, 20, 60)); // both Lines now
      final toggles = controller.availableConstructionToggles;

      expect(toggles.showMakeConstruction, isTrue); // the still-solid second Line
      expect(toggles.showMakeSolid, isTrue); // the now-construction first Line
    });

    test('setSelectedConstruction(false) only touches entities that need to change', () async {
      await placeTwoLines();
      final firstLineId = controller.lines.keys.first;
      controller.selectInRect(const Rect.fromLTRB(4, 4, 16, 6));
      await controller.setSelectedConstruction(true); // first Line -> construction
      controller.selectInRect(const Rect.fromLTRB(0, 0, 20, 60)); // both Lines, mixed state
      backend.requestLog.clear();

      await controller.setSelectedConstruction(false); // Make Solid

      expect(controller.lines.values.every((line) => !line.construction), isTrue);
      // Only the one Line that actually needed to change was PATCHed - the
      // already-solid second Line was skipped, not redundantly re-sent.
      expect(backend.requestLog.where((r) => r.contains('/lines/$firstLineId')), hasLength(1));
    });
  });

  test('setTextFields PATCHes content/size/rotation and refreshes the cached preview',
      () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);
    final textId = controller.texts.keys.single;

    await controller.setTextFields(textId, {'content': 'Hi', 'size': 20.0, 'rotation_degrees': 90.0});

    final updated = controller.texts[textId]!;
    expect(updated.content, 'Hi');
    expect(updated.size, 20.0);
    expect(updated.rotationDegrees, 90.0);
    // 'Hi' (2 chars) * 20 * 0.6 = 24 width, confirming the preview was
    // re-fetched against the *new* content/size, not stale - checked via
    // the Euclidean distance between the first two corners (rotation-
    // invariant), since a 90-degree rotation puts that 24-unit edge along
    // y, not x (cos(90 deg) approx 0), not along x the way it would be
    // at the default rotation=0 every other test above uses.
    final contours = controller.textAbsoluteContours(updated);
    expect(contours!.first.outer.length, 4);
    final corner0 = contours.first.outer[0];
    final corner1 = contours.first.outer[1];
    final edgeLength = math.sqrt(
      math.pow(corner1.$1 - corner0.$1, 2) + math.pow(corner1.$2 - corner0.$2, 2),
    );
    expect(edgeLength, closeTo(24, 1e-6));
  });

  test('setTextFields PATCHes font and undoing restores the previous font (feedback round: font '
      'is now user-editable, not fixed at the backend default)', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);
    final textId = controller.texts.keys.single;
    expect(controller.texts[textId]!.font, 'Open Sans');

    await controller.setTextFields(textId, {'font': 'IBM Plex Mono'});

    expect(controller.texts[textId]!.font, 'IBM Plex Mono');

    await controller.undo();

    expect(controller.texts[textId]!.font, 'Open Sans');
  });

  test('undoing the deletion of a Text brings it back in its own font', () async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);
    await controller.setTextFields(controller.texts.keys.single, {'font': 'IBM Plex Mono'});

    await controller.deleteSelected();
    expect(controller.texts, isEmpty);
    await controller.undo();

    expect(controller.texts.values.single.font, 'IBM Plex Mono');
  });

  // Every field away from its default.
  const everyField = <String, Object>{
    'content': 'Ab\nc',
    'font': 'Aldrich',
    'bold': true,
    'italic': true,
    'size': 7.5,
    'align': 'center',
    'vertical_align': 'middle',
    'letter_spacing': 12.0,
    'line_spacing': 1.4,
    'mirrored': true,
    'rotation_degrees': 30.0,
    'path_entity_ids': <String>['gone'],
    'path_reversed': true,
    'path_spread': true,
  };

  Future<String> placeText() async {
    controller.selectDrawTool(SketchTool.text);
    await controller.handleCanvasTap(5, 5);
    return controller.texts.keys.single;
  }

  test('one save of every field is one PATCH and one undo step', () async {
    final textId = await placeText();
    final before = controller.texts[textId]!.fields;
    final depth = controller.undoDepth;
    backend.requestLog.clear();

    expect(await controller.setTextFields(textId, everyField), isTrue);

    expect(backend.requestLog.where((r) => r.startsWith('PATCH')), hasLength(1));
    expect(controller.texts[textId]!.fields.toJson(), everyField);
    expect(controller.undoDepth, depth + 1);

    await controller.undo();

    expect(controller.texts[textId]!.fields, before);
  });

  test('undoing the deletion of a Text brings back every field', () async {
    final textId = await placeText();
    await controller.setTextFields(textId, everyField);
    await controller.setSelectedConstruction(true);
    expect(controller.texts[textId]!.construction, isTrue);

    await controller.deleteSelected();
    expect(controller.texts, isEmpty);
    await controller.undo();

    final restored = controller.texts.values.single;
    expect(restored.fields.toJson(), everyField);
    expect(restored.construction, isTrue);
    expect(controller.textBox(restored), isNotNull);
  });

  test('the fonts are asked of the server once', () async {
    await controller.ensureSketch();
    backend.requestLog.clear();

    await Future.wait([controller.loadTextFonts(), controller.loadTextFonts()]);
    await controller.loadTextFonts();

    expect(controller.textFonts.map((font) => font.name), ['Open Sans', 'Aldrich']);
    expect(backend.requestLog, ['GET /sketch/text-fonts']);
  });

  group('a Text that follows a curve', () {
    const radius = 1.0;

    /// Where the letters are drawn: the corner the fake server puts at the place on the curve.
    Offset drawnAt(String textId) {
      final (x, y) = controller.textAbsoluteContours(controller.texts[textId]!)!.single.outer.first;
      return Offset(x, y);
    }

    Offset anchorOf(String textId) {
      final anchor = controller.points[controller.texts[textId]!.anchorPointId]!;
      return Offset(anchor.x, anchor.y);
    }

    Iterable<PointOnCircleConstraintDto> pinsOf(String textId) => controller.constraints.values
        .whereType<PointOnCircleConstraintDto>()
        .where((pin) => pin.pointId == controller.texts[textId]!.anchorPointId);

    Future<String> placeTextAt(double x, double y) async {
      controller.selectDrawTool(SketchTool.text);
      await controller.handleCanvasTap(x, y);
      return controller.texts.keys.last;
    }

    /// A circle of radius 50 round (100, 100).
    Future<String> drawCircle() async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(100, 100);
      await controller.handleCanvasTap(150, 100);
      controller.exitToSelectMode();
      return controller.circles.keys.last;
    }

    /// Lines end to end through [places].
    Future<List<String>> drawLines(List<Offset> places) async {
      final before = controller.lines.keys.toSet();
      controller.selectDrawTool(SketchTool.line);
      for (final place in places) {
        await controller.handleCanvasTap(place.dx, place.dy);
      }
      controller.exitToSelectMode();
      return [
        for (final id in controller.lines.keys)
          if (!before.contains(id)) id,
      ];
    }

    test('choosing a circle puts the anchor on it and pins it there, and one undo takes it all back', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      final depth = controller.undoDepth;

      expect(await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]}), isTrue);

      expect(anchorOf(textId), offsetMoreOrLessEquals(const Offset(100, 150)));
      expect(drawnAt(textId), offsetMoreOrLessEquals(const Offset(100, 150)));
      expect(pinsOf(textId).single.circleOrArcId, circle);
      expect(controller.textBox(controller.texts[textId]!), isNull);
      expect(controller.undoDepth, depth + 1);

      await controller.undo();

      expect(anchorOf(textId), const Offset(100, 170));
      expect(drawnAt(textId), const Offset(100, 170));
      expect(pinsOf(textId), isEmpty);
      expect(controller.texts[textId]!.fields.pathEntityIds, isEmpty);
      expect(backend.texts[textId]!['path_entity_ids'], isEmpty);
    });

    test('taking the curve off takes the pin off, and undo brings both back', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});

      await controller.setTextFields(textId, {'path_entity_ids': <String>[]});

      expect(pinsOf(textId), isEmpty);
      expect(controller.textBox(controller.texts[textId]!), isNotNull);

      await controller.undo();

      expect(pinsOf(textId), hasLength(1));
      expect(controller.texts[textId]!.fields.pathEntityIds, [circle]);
    });

    test('an anchor that something else uses stays where it is', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      final anchorId = controller.texts[textId]!.anchorPointId;
      await drawLines(const [Offset(100, 170), Offset(200, 200)]);
      expect(controller.lines.values.last.startPointId, anchorId);

      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});

      expect(anchorOf(textId), const Offset(100, 170));
      expect(pinsOf(textId), isEmpty);
      expect(drawnAt(textId), offsetMoreOrLessEquals(const Offset(100, 150)));
    });

    test('sliding the anchor, and changing the curve, move the letters after the drop', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});
      final anchorId = controller.texts[textId]!.anchorPointId;

      expect(controller.beginPointDrag(anchorId, originX: 100, originY: 150), isTrue);
      await controller.updatePointDrag(150, 100);
      expect(drawnAt(textId), offsetMoreOrLessEquals(const Offset(100, 150))); // not off its curve with the cursor
      await controller.endPointDrag();

      expect(drawnAt(textId), offsetMoreOrLessEquals(anchorOf(textId), epsilon: 1e-3));
      expect(drawnAt(textId), offsetMoreOrLessEquals(const Offset(150, 100), epsilon: 1));

      final view = controller.circles[circle]!;
      backend.points[view.radiusPointId]!.addAll({'x': 180.0, 'y': 100.0});
      await controller.resolve();
      expect((drawnAt(textId) - const Offset(100, 100)).distance, moreOrLessEquals(80));
    });

    test('a solve that moves neither the curve nor the anchor asks for nothing', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});
      backend.requestLog.clear();

      await controller.resolve();

      expect(backend.requestLog.where((request) => request.contains('/preview')), isEmpty);
    });

    test('deleting the curve leaves the text straight, and undo puts it back on the new one', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});

      controller.selectEntity(SketchSelection(kind: SelectionKind.circle, id: circle));
      await controller.deleteSelected();

      expect(controller.textBox(controller.texts[textId]!), isNotNull);
      expect(pinsOf(textId), isEmpty, reason: 'nothing holds the anchor on a circle that is gone');

      await controller.undo();

      final restored = controller.circles.keys.single;
      expect(restored, isNot(circle));
      expect(controller.texts[textId]!.fields.pathEntityIds, [restored]);
      expect(pinsOf(textId).single.circleOrArcId, restored);
      expect(backend.texts[textId]!['path_entity_ids'], [restored]);
      expect(controller.textBox(controller.texts[textId]!), isNull);
    });

    test('deleting the text takes what held its anchor along', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});
      expect(pinsOf(textId), isNotEmpty);

      controller.selectEntity(SketchSelection(kind: SelectionKind.text, id: textId));
      await controller.deleteSelected();
      expect(controller.constraints.values.whereType<PointOnCircleConstraintDto>(), isEmpty);

      await controller.undo();
      expect(pinsOf(controller.texts.keys.single).single.circleOrArcId, circle);
    });

    test('undoing the deletion of a text and its curve brings both back joined', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle], 'path_spread': true});

      controller.selectClick = SelectClick.toggle;
      controller.closeRibbon();
      controller.selectEntity(SketchSelection(kind: SelectionKind.circle, id: circle));
      controller.selectEntity(SketchSelection(kind: SelectionKind.text, id: textId));
      await controller.deleteSelected();
      expect(controller.texts, isEmpty);
      await controller.undo();

      expect(controller.texts.values.single.fields.pathEntityIds, [controller.circles.keys.single]);
      expect(controller.texts.values.single.fields.pathSpread, isTrue);
    });

    test('an anchor that something else holds stays where it is', () async {
      final circle = await drawCircle();
      final [line] = await drawLines(const [Offset(0, 170), Offset(200, 170)]);
      final textId = await placeTextAt(60, 170); // on the line, which holds it
      final before = controller.constraints.values.whereType<PointOnLineConstraintDto>().single;
      expect(before.lineId, line);

      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});

      expect(anchorOf(textId), const Offset(60, 170));
      expect(pinsOf(textId), isEmpty);
      expect(controller.constraints.values.whereType<PointOnLineConstraintDto>().single.id, before.id);
    });

    test('following a curve can still be undone once the curve was deleted and restored', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});
      controller.selectEntity(SketchSelection(kind: SelectionKind.circle, id: circle));
      await controller.deleteSelected();
      await controller.undo();

      await controller.undo();

      expect(controller.errorMessage, isNull);
      expect(controller.texts[textId]!.fields.pathEntityIds, isEmpty);
      expect(backend.texts[textId]!['path_entity_ids'], isEmpty);
      expect(pinsOf(textId), isEmpty);
      expect(anchorOf(textId), const Offset(100, 170));
    });

    test('undoing a change of curve goes back to the first one, deleted and restored meanwhile', () async {
      final first = await drawCircle();
      final [line] = await drawLines(const [Offset(300, 0), Offset(300, 200)]);
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[first]});
      await controller.setTextFields(textId, {'path_entity_ids': <String>[line]});
      controller.selectEntity(SketchSelection(kind: SelectionKind.circle, id: first));
      await controller.deleteSelected();
      await controller.undo();

      await controller.undo();

      final restored = controller.circles.keys.single;
      expect(controller.errorMessage, isNull);
      expect(controller.texts[textId]!.fields.pathEntityIds, [restored]);
      expect(pinsOf(textId).single.circleOrArcId, restored);
    });

    test('a trimmed circle keeps its text, and so does the undo', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});
      backend.curveTrimTargetPoint = (100.0, 150.0);
      controller.enterTrimMode();
      await controller.handleCanvasTap(135.4, 64.6);

      final arc = controller.arcs.keys.single;
      expect(controller.errorMessage, isNull);
      expect(backend.texts[textId]!['path_entity_ids'], [arc]);
      expect(pinsOf(textId).single.circleOrArcId, arc);

      await controller.undo();

      final restored = controller.circles.keys.single;
      expect(backend.texts[textId]!['path_entity_ids'], [restored]);
      expect(controller.texts[textId]!.fields.pathEntityIds, [restored]);
      expect(pinsOf(textId).single.circleOrArcId, restored);
      await controller.undo(); // and the choosing can still be undone
      expect(backend.texts[textId]!['path_entity_ids'], isEmpty);
      expect(pinsOf(textId), isEmpty);
    });

    test('a line trimmed in two keeps each text on its own half', () async {
      final [line] = await drawLines(const [Offset(0, 0), Offset(100, 0)]);
      final texts = [await placeTextAt(10, 40), await placeTextAt(90, 40)];
      for (final textId in texts) {
        await controller.setTextFields(textId, {'path_entity_ids': <String>[line]});
      }
      backend.splitTrimTargets = ((30.0, 0.0), (70.0, 0.0));
      controller.enterTrimMode();
      await controller.handleCanvasTap(50, 0);

      final [first, second] = controller.lines.keys.toList();
      expect([for (final id in texts) backend.texts[id]!['path_entity_ids']], [
        [first],
        [second],
      ]);
      expect({for (final pin in controller.constraints.values.whereType<PointOnLineConstraintDto>()) pin.lineId}, {first, second});

      await controller.undo();

      final restored = controller.lines.keys.single;
      expect([for (final id in texts) backend.texts[id]!['path_entity_ids']], [
        [restored],
        [restored],
      ]);
      expect(controller.constraints.values.whereType<PointOnLineConstraintDto>().map((pin) => pin.lineId), [restored, restored]);
    });

    test('a line trimmed in two leaves the half that is joined to the other curves of a path', () async {
      // Text on the first line, whose place along the second is past the cut: its half further out is joined to nothing.
      final [first, second] = await drawLines(const [Offset(95, 30), Offset(0, 0), Offset(100, 0)]);
      final textId = await placeTextAt(90, 40);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[first, second]});
      backend.splitTrimTargets = ((30.0, 0.0), (70.0, 0.0));
      controller.enterTrimMode();
      await controller.handleCanvasTap(40, 0);

      final half = controller.lines.values.singleWhere((line) => line.id != first && line.startPointId == controller.lines[first]!.endPointId);
      expect(backend.texts[textId]!['path_entity_ids'], [first, half.id]);

      await controller.undo();

      expect(controller.lines, hasLength(2));
      expect(backend.texts[textId]!['path_entity_ids'], [first, controller.lines.keys.singleWhere((id) => id != first)]);
    });

    test('undoing a trim makes the circle before the arc goes, on a Point the trim left unused', () async {
      final circle = await drawCircle();
      final radiusPointId = controller.circles[circle]!.radiusPointId;
      final was = controller.points[radiusPointId]!;
      backend
        ..curveTrimTargetPoint = (100.0, 150.0)
        ..prunedPointIdsOnNextDelete = [radiusPointId];
      controller.enterTrimMode();
      await controller.handleCanvasTap(135.4, 64.6);
      expect(controller.points, isNot(contains(radiusPointId)));
      backend.requestLog.clear();

      await controller.undo();

      final restored = controller.circles.values.single;
      final radiusPoint = controller.points[restored.radiusPointId]!;
      expect((radiusPoint.x, radiusPoint.y), (was.x, was.y));
      final made = backend.requestLog.indexWhere((request) => request.startsWith('POST') && request.endsWith('/circles'));
      final deleted = backend.requestLog.indexWhere((request) => request.startsWith('DELETE') && request.contains('/arcs/'));
      expect(made, inInclusiveRange(0, deleted));
    });

    test('undoing the deletion of a whole rectangle makes its constraints once, and its text follows it again', () async {
      controller.selectDrawTool(SketchTool.rectangle);
      await controller.handleCanvasTap(200, 200);
      await controller.handleCanvasTap(300, 260);
      controller.exitToSelectMode();
      final shape = controller.rectangles.values.single;
      final textId = await placeTextAt(230, 300);
      await controller.setTextFields(textId, {
        'path_entity_ids': <String>[shape.lineIds.first],
      });
      Map<String, int> kinds() {
        final counts = <String, int>{};
        for (final constraint in backend.constraints.values) {
          counts.update(constraint['type'] as String, (count) => count + 1, ifAbsent: () => 1);
        }
        return counts;
      }

      final before = kinds();
      final places = backend.points.length;
      controller.selectClick = SelectClick.toggle;
      controller.closeRibbon();
      for (final id in [...shape.cornerPointIds, shape.centerPointId!]) {
        controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: id));
      }
      for (final id in [...shape.lineIds, shape.diagonalLineId!, shape.diagonal2LineId!]) {
        controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: id));
      }
      await controller.deleteSelected();
      expect(controller.rectangles, isEmpty);

      await controller.undo();

      expect(controller.errorMessage, isNull);
      expect(kinds(), before);
      expect(backend.points, hasLength(places), reason: 'no second centre');
      expect(backend.texts[textId]!['path_entity_ids'], [controller.rectangles.values.single.lineIds.first]);
    });

    test('while curves are chosen, the middle of a line picked in 3D is the line', () async {
      final [line] = await drawLines(const [Offset(0, 0), Offset(100, 0)]);
      final textId = await placeTextAt(10, 40);
      final picked = <List<String>>[];
      controller.beginTextPathPick(const [], picked.add);
      final (places, steps) = (controller.points.length, controller.undoDepth);

      await controller.selectLineMidpoint(line);

      expect(picked, [
        [line],
      ]);
      expect((controller.points.length, controller.undoDepth), (places, steps));
      expect(controller.texts, contains(textId));
    });

    test('an axis can be followed, but not spread over', () async {
      final fresh = _FakeBackend()
        ..seedSketch('sketch-axes', 'origin-axes')
        ..seedWorldAxes('sketch-axes', 'origin-axes');
      final onAxes = SketchController(api: SketchApiClient(httpClient: MockClient((request) async => fresh.handle(request))));
      await onAxes.adoptSketch('sketch-axes');

      expect(onAxes.hasTextPath(['x-axis-line']), isTrue);
      expect(onAxes.canSpreadTextOver(['x-axis-line']), isFalse);
      final [line] = await drawLines(const [Offset(0, 0), Offset(100, 0)]);
      expect(controller.canSpreadTextOver([line]), isTrue);
      expect(controller.canSpreadTextOver(const []), isFalse);
    });

    test('taps put joined curves on and take them off, and select nothing', () async {
      final lines = await drawLines(const [Offset(200, 0), Offset(240, 10), Offset(280, 0), Offset(320, 30)]);
      final [first, second, third] = lines;
      final textId = await placeTextAt(200, 60);
      final picked = <List<String>>[];
      controller.beginTextPathPick(const [], picked.add);

      Future<void> tap(double x, double y) => controller.handleCanvasTap(x, y, 2 * radius);
      await tap(220, 5);
      await tap(300, 15); // not joined to the first
      expect(controller.errorMessage, contains('not joined'));
      expect(picked, [
        [first],
      ]);
      await tap(260, 5);
      await tap(300, 15);
      expect(picked.last, [first, second, third]);
      expect(controller.selectionSet.map((s) => s.id), [first, second, third]);

      await tap(260, 5); // the middle one: what is left would not be joined
      expect(controller.errorMessage, contains('from an end'));
      await tap(220, 5);
      expect(picked.last, [second, third]);
      await tap(400, 400); // nothing there
      await tap(220, 5); // put on in front this time
      expect(picked.last, [first, second, third]);
      expect(picked, hasLength(5));

      controller.closeTextBar();
      expect(controller.selection?.id, textId);
      expect(controller.isPickingTextPath, isFalse);
      await tap(252, 7);
      expect(controller.selection!.id, second);
    });

    test('a curve under a Point is still the curve', () async {
      final circle = await drawCircle();
      final textId = await placeTextAt(100, 170);
      await controller.setTextFields(textId, {'path_entity_ids': <String>[circle]});
      final picked = <List<String>>[];
      controller.beginTextPathPick([circle], picked.add);

      await controller.handleCanvasTap(100, 150, 2); // on the anchor

      expect(picked, [<String>[]]);
    });
  });

  group('Text resize/position handles (docs/text-tool-3d-viewport-scope.md §2.3)', () {
    // Default 'Text' content (4 chars) * size 10 * 0.6 = 24 width, 10
    // height (see the fake backend's own textPreview) - anchored
    // at the origin gives a bounding box of exactly (0, 0) to (24, 10),
    // center (12, 5), corner handle (24, 10) - the fixture every test
    // below builds on.
    Future<String> placeDefaultTextAtOrigin() async {
      controller.selectDrawTool(SketchTool.text);
      await controller.handleCanvasTap(0, 0);
      controller.exitToSelectMode();
      return controller.texts.keys.single;
    }

    test('textBox/textCenterHandle/textResizeHandle report the server\'s box', () async {
      final textId = await placeDefaultTextAtOrigin();
      final text = controller.texts[textId]!;

      final box = controller.textBox(text)!;
      expect(box, [(0.0, 0.0), (24.0, 0.0), (24.0, 10.0), (0.0, 10.0)]);

      final center = controller.textCenterHandle(text)!;
      expect(center.x, closeTo(12, 1e-9));
      expect(center.y, closeTo(5, 1e-9));

      final corner = controller.textResizeHandle(text)!;
      expect(corner.x, closeTo(24, 1e-9));
      expect(corner.y, closeTo(10, 1e-9));
    });

    test('the box and the handles turn with the text', () async {
      final textId = await placeDefaultTextAtOrigin();

      await controller.setTextFields(textId, {'rotation_degrees': 90.0});

      final corner = controller.textResizeHandle(controller.texts[textId]!)!;
      expect(corner.x, closeTo(-10, 1e-9));
      expect(corner.y, closeTo(24, 1e-9));
    });

    test('textResizeHandleGrabTargetAt only resolves for the currently selected Text, and only '
        'near its own handle', () async {
      final textId = await placeDefaultTextAtOrigin();

      // Nothing selected yet - even tapping exactly on the handle misses.
      expect(controller.textResizeHandleGrabTargetAt(24, 10, 1), isNull);

      // Off-center (12, 5)/(24, 10) themselves are now their own
      // dimension-usable construction-snap targets - see
      // SketchController._nearestTextHandleAt's own doc comment - so a
      // plain "select the whole Text" tap needs to land elsewhere in the
      // fill, same fix as the sibling tests above this group.
      await controller.handleCanvasTap(6, 3); // selects the Text (inside its filled shape)
      expect(controller.selection?.kind, SelectionKind.text);
      expect(controller.selection?.id, textId);

      // Selected, but far from the handle itself.
      expect(controller.textResizeHandleGrabTargetAt(0, 0, 1), isNull);
      // Selected, right on the handle.
      expect(controller.textResizeHandleGrabTargetAt(24, 10, 1), textId);
    });

    test('a resize drag live-previews with no PATCH, then commits the size with the anchor where it was', () async {
      final textId = await placeDefaultTextAtOrigin();
      await controller.handleCanvasTap(6, 3); // select it (off-center - see sibling test's own doc comment)
      final text = controller.texts[textId]!;
      final anchorId = text.anchorPointId;

      expect(controller.beginTextResizeDrag(textId, 24, 10), isTrue);
      expect(controller.isEntityGrabbed, isTrue);

      final requestCountAfterGrab = backend.requestLog.length;
      controller.updateTextResizeDrag(48, 20); // doubles the distance from the anchor at (0, 0)
      expect(controller.textResizeLiveScale, closeTo(2.0, 1e-9));
      expect(controller.textResizeHandle(text)!.x, closeTo(48, 1e-9));
      expect(controller.textResizeHandle(text)!.y, closeTo(20, 1e-9));
      expect(controller.textAbsoluteContours(text)!.single.outer[2], (48.0, 20.0));
      expect(backend.requestLog.length, requestCountAfterGrab);

      await controller.dropGrabbedEntity();

      expect(controller.isEntityGrabbed, isFalse);
      expect(controller.texts[textId]!.size, closeTo(20.0, 1e-9));
      expect(backend.requestLog.where((r) => r.startsWith('PATCH') && r.contains('/points/')), isEmpty);
      expect(controller.points[anchorId]!.x, closeTo(0, 1e-9));
      expect(controller.points[anchorId]!.y, closeTo(0, 1e-9));
      expect(controller.textResizeHandle(controller.texts[textId]!)!.x, closeTo(48, 1e-9));

      await controller.undo();

      expect(controller.texts[textId]!.size, closeTo(10.0, 1e-9));
    });

    test('a handle that is on the anchor still resizes, by how far it is dragged outwards', () async {
      final textId = await placeDefaultTextAtOrigin();
      await controller.setTextFields(textId, {'align': 'right', 'vertical_align': 'top'});
      final corner = controller.textResizeHandle(controller.texts[textId]!)!;
      expect((corner.x, corner.y), (0.0, 0.0));

      expect(controller.beginTextResizeDrag(textId, 0, 0), isTrue);
      controller.updateTextResizeDrag(24, 10); // one more diagonal outwards
      expect(controller.textResizeLiveScale, closeTo(2.0, 1e-9));
      controller.updateTextResizeDrag(-12, -5); // half a diagonal inwards
      expect(controller.textResizeLiveScale, closeTo(0.5, 1e-9));
      await controller.dropGrabbedEntity();

      expect(controller.texts[textId]!.size, closeTo(5.0, 1e-9));
    });

    test('a right aligned text shrinks when its handle, above the anchor, is dragged inwards', () async {
      final textId = await placeDefaultTextAtOrigin();
      await controller.setTextFields(textId, {'align': 'right'});
      final corner = controller.textResizeHandle(controller.texts[textId]!)!;
      expect((corner.x, corner.y), (0.0, 10.0));

      expect(controller.beginTextResizeDrag(textId, 0, 10), isTrue);
      controller.updateTextResizeDrag(-12, 5); // towards the middle of the box
      expect(controller.textResizeLiveScale, closeTo(0.5, 1e-9));
      controller.updateTextResizeDrag(-12, 10); // sideways along the top edge
      expect(controller.textResizeLiveScale, closeTo(1.0, 1e-9));
      await controller.dropGrabbedEntity();

      // Grabbed well off to one side of the handle: only the movement from there counts.
      expect(controller.beginTextResizeDrag(textId, 8, 0.5), isTrue);
      controller.updateTextResizeDrag(8, 5.5);
      expect(controller.textResizeLiveScale, closeTo(1.5, 1e-9));
    });

    test('the move handle of the selected Text can be grabbed between letters', () async {
      backend.dof = 2; // something is still free to move, so a drag is offered
      controller.selectDrawTool(SketchTool.text);
      await controller.handleCanvasTap(100, 100);
      controller.exitToSelectMode();
      final textId = controller.texts.keys.single;
      final anchorId = controller.texts[textId]!.anchorPointId;
      // Two "letters" at the ends of the box, nothing in its middle.
      SketchTextContourOffsets letter(double left) =>
          SketchTextContourOffsets(outer: [(left, 0), (left + 6, 0), (left + 6, 10), (left, 10)]);
      controller.texts[textId] = controller.texts[textId]!.copyWith(
        outline: SketchTextOutline(contours: [letter(0), letter(18)], box: const [(0, 0), (24, 0), (24, 10), (0, 10)]),
      );

      // Not selected: no handle is drawn there, and there is nothing to grab.
      expect(controller.dragGrabTargetAt(112, 105, 1), isNull);

      await controller.handleCanvasTap(102, 103); // selects it, on its left letter
      expect(controller.selection?.id, textId);

      final target = controller.dragGrabTargetAt(112, 105, 1)!;
      expect(target.kind, SelectionKind.point);
      expect(target.id, anchorId);
      expect(controller.dragGrabTargetAt(112, 115, 1), isNull); // away from the handle
    });

    test('a negligible resize drag (dropped back where it started) is a no-op - no PATCH, no undo '
        'entry', () async {
      final textId = await placeDefaultTextAtOrigin();
      await controller.handleCanvasTap(6, 3); // select it (off-center - see sibling test's own doc comment)
      final requestCountBefore = backend.requestLog.length;

      controller.beginTextResizeDrag(textId, 24, 10);
      controller.updateTextResizeDrag(24, 10); // same distance from the anchor - scale stays 1.0
      await controller.dropGrabbedEntity();

      expect(controller.texts[textId]!.size, closeTo(10.0, 1e-9));
      expect(backend.requestLog.length, requestCountBefore);
    });

    test('openTextBar/closeTextBar toggle textBarTextId', () async {
      final textId = await placeDefaultTextAtOrigin();
      expect(controller.textBarTextId, isNull);

      controller.openTextBar(textId);
      expect(controller.textBarTextId, textId);

      controller.closeTextBar();
      expect(controller.textBarTextId, isNull);
    });

    test('on-device feedback ("bounding box and center lines are only visible when text is '
        'selected. user should be able to use them for dimensioning"): the corner and center '
        'handles are hover-indicated and materialize into a real, dimension-usable Point on tap, '
        'regardless of whether the Text is currently selected', () async {
      final textId = await placeDefaultTextAtOrigin();
      expect(controller.selection, isNull); // deliberately not selected for this test

      // Hover indicator (the same mechanism a Line's own midpoint or a
      // Slot's own Arc apex already gets - see hoveredLineMidpoint's own
      // doc comment) lights up over the corner handle (24, 10) with
      // nothing selected.
      controller.moveCursorToSketchPoint(24, 10);
      final hovered = controller.hoveredLineMidpoint;
      expect(hovered?.$1, closeTo(24, 1e-9));
      expect(hovered?.$2, closeTo(10, 1e-9));

      final pointCountBefore = controller.points.length;
      await controller.handleCanvasTap(24, 10);

      expect(controller.selection?.kind, SelectionKind.point);
      final materializedId = controller.selection!.id;
      expect(controller.points[materializedId]?.x, closeTo(24, 1e-9));
      expect(controller.points[materializedId]?.y, closeTo(10, 1e-9));
      expect(controller.points.length, pointCountBefore + 1);

      // Re-tapping the same corner reuses the already-materialized Point,
      // not a second one - same "materialize once/reuse on repick"
      // contract every other construction-snap target already has.
      controller.exitToSelectMode();
      await controller.handleCanvasTap(24, 10);
      expect(controller.selection?.id, materializedId);
      expect(controller.points.length, pointCountBefore + 1);

      // The center handle (12, 5) is an independent, separately
      // materializable target.
      controller.exitToSelectMode();
      await controller.handleCanvasTap(12, 5);
      expect(controller.selection?.kind, SelectionKind.point);
      expect(controller.selection?.id, isNot(materializedId));
      expect(controller.points[controller.selection!.id]?.x, closeTo(12, 1e-9));
      expect(controller.points[controller.selection!.id]?.y, closeTo(5, 1e-9));

      // Still just the Text and the two materialized reference Points -
      // nothing was fabricated for the untouched Text id itself.
      expect(controller.texts.keys, contains(textId));
    });
  });

  // --- Stage 6: hover, selection, ribbon, delete ----------------------------

  test('hoveredEntity is null while a chain is in progress, even right on top of an entity', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // starts a chain at the origin

    expect(controller.chainInProgress, isTrue);
    expect(controller.hoveredEntity(), isNull);
  });

  test('hoveredEntity is null in draw mode even when idle', () {
    controller.selectDrawTool(SketchTool.line);
    controller.cursorX = 0.1;
    controller.cursorY = 0.1;

    expect(controller.hoveredEntity(), isNull);
  });

  test('hoveredEntity detects a nearby Point while idle in select mode', () {
    controller.cursorX = 0.1;
    controller.cursorY = 0.1;

    final hovered = controller.hoveredEntity();
    expect(hovered, isNotNull);
    expect(hovered!.kind, SelectionKind.point);
    expect(hovered.id, controller.originPointId);
  });

  test('hoveredEntity detects a nearby Line while idle in select mode', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // chain start, snaps to the origin
    await controller.handleCanvasTap(5, 0); // creates the line
    controller.finishChain();
    controller.exitToSelectMode();
    final lineId = controller.lines.keys.first;

    // Midpoint of the line, just off-axis - not within snap radius of
    // either endpoint Point.
    controller.cursorX = 2.5;
    controller.cursorY = 0.1;

    final hovered = controller.hoveredEntity();
    expect(hovered, isNotNull);
    expect(hovered!.kind, SelectionKind.line);
    expect(hovered.id, lineId);
  });

  test('hoveredEntity detects a nearby Circle edge while idle in select mode', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0); // center snaps to the origin
    await controller.handleCanvasTap(5, 0); // radius point, creates the circle
    controller.exitToSelectMode();
    final circleId = controller.circles.keys.first;

    // On the circle's edge (radius 5, centered on the origin) but off every
    // cardinal axis - every Circle gets all four North/East/South/West
    // Points (see Sketch._add_cardinal_points), so a diagonal spot is the
    // only genuinely empty-space point on the boundary.
    controller.cursorX = 5 * math.cos(math.pi / 4);
    controller.cursorY = 5 * math.sin(math.pi / 4);

    final hovered = controller.hoveredEntity();
    expect(hovered, isNotNull);
    expect(hovered!.kind, SelectionKind.circle);
    expect(hovered.id, circleId);
  });

  test('bug-fix round 3: hoveredEntity(pixelsPerUnit) uses the exact same zoom-scaled radius as '
      'tap-to-select, instead of always the flat snapRadius', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(20, 0);
    controller.finishChain();
    controller.exitToSelectMode();
    final lineId = controller.lines.keys.first;

    // Zoomed out enough that minTapHitRadiusPixels/pixelsPerUnit exceeds
    // snapRadius - far enough from the line that the old flat-snapRadius
    // hover would miss it, but still within the zoom-scaled tap radius
    // (matching what handleCanvasTap would actually select here). The cursor
    // sits at the line's midpoint, far from either endpoint, so this
    // exercises the line branch rather than pointHitRadiusMultiplier's
    // larger endpoint radius snapping to a Point instead.
    const pixelsPerUnit = 5.0; // 14px / 5 = 2.8 sketch units
    controller.cursorX = 10;
    controller.cursorY = 2.0; // 2.0 sketch units off the line - past snapRadius (0.5)

    expect(controller.hoveredEntity(), isNull); // old flat-snapRadius behaviour
    final hovered = controller.hoveredEntity(pixelsPerUnit);
    expect(hovered, isNotNull);
    expect(hovered!.kind, SelectionKind.line);
    expect(hovered.id, lineId);
    expect(
      controller.hitRadiusForPixelsPerUnit(pixelsPerUnit),
      closeTo(SketchController.minTapHitRadiusPixels / pixelsPerUnit, 1e-9),
    );
  });

  test('handleCanvasTap selects the hovered entity and opens the ribbon while idle', () async {
    await controller.handleCanvasTap(0.1, 0.1);

    expect(controller.selection, isNotNull);
    expect(controller.selection!.kind, SelectionKind.point);
    expect(controller.selection!.id, controller.originPointId);
    expect(controller.ribbonVisible, isTrue);
  });

  test('handleCanvasTap on blank space is a no-op when the ribbon was already closed', () async {
    // Stage 23d: tapping blank canvas no longer surfaces the idle ribbon
    // (which used to offer only "Exit Sketch") - that action moved to the
    // hamburger menu.
    expect(controller.ribbonVisible, isFalse);

    await controller.handleCanvasTap(50, 50);

    expect(controller.selection, isNull);
    expect(controller.ribbonVisible, isFalse);
  });

  test('handleCanvasTap on blank space dismisses the ribbon when it is already open', () async {
    await controller.handleCanvasTap(0.1, 0.1);
    expect(controller.selection, isNotNull);
    expect(controller.ribbonVisible, isTrue);

    await controller.handleCanvasTap(50, 50);

    expect(controller.selection, isNull);
    expect(controller.ribbonVisible, isFalse);
  });

  test('a second tap on a different entity while the ribbon is open adds to the selection set', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    controller.finishChain();
    controller.exitToSelectMode();
    final lineId = controller.lines.keys.first;

    await controller.handleCanvasTap(0, 0); // selects the origin point
    expect(controller.selectionSet.length, 1);

    // Away from the line's midpoint (2.5, 0) - a tap there now snaps to/
    // materializes the midpoint Point instead of selecting the Line itself.
    await controller.handleCanvasTap(4, 0.1); // adds the line
    expect(controller.selectionSet.length, 2);
    expect(
      controller.selectionSet.any((s) => s.kind == SelectionKind.line && s.id == lineId),
      isTrue,
    );
  });

  test('closeRibbon clears the selection and hides the ribbon', () async {
    await controller.handleCanvasTap(0.1, 0.1);
    expect(controller.selection, isNotNull);
    expect(controller.ribbonVisible, isTrue);

    controller.closeRibbon();

    expect(controller.selection, isNull);
    expect(controller.ribbonVisible, isFalse);
  });

  test('selecting a draw tool hides the ribbon, clears any selection, and the next tap starts a chain', () async {
    await controller.handleCanvasTap(0.1, 0.1);
    expect(controller.selection, isNotNull);
    expect(controller.ribbonVisible, isTrue);

    controller.selectDrawTool(SketchTool.line);
    expect(controller.selection, isNull);
    expect(controller.ribbonVisible, isFalse);

    await controller.handleCanvasTap(0, 0);

    expect(controller.chainInProgress, isTrue);
    expect(controller.selection, isNull);
    expect(controller.ribbonVisible, isFalse);
  });

  test('selectedPointDeleteBlockedReason flags the origin point', () async {
    await controller.handleCanvasTap(0, 0);

    expect(controller.selection!.id, controller.originPointId);
    expect(controller.selectedPointDeleteBlockedReason, isNotNull);
  });

  test(
      'selectedPointDeleteBlockedReason no longer flags a point referenced by a line - '
      'deleting it now cascades to the line instead of being disallowed', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(10, 10);
    final startId = controller.chainFirstPointId;
    await controller.handleCanvasTap(15, 10);
    controller.finishChain();
    controller.exitToSelectMode();
    final lineId = controller.lines.keys.first;

    await controller.handleCanvasTap(10, 10);

    expect(controller.selection!.id, startId);
    expect(controller.selectedPointDeleteBlockedReason, isNull);

    await controller.deleteSelected();

    expect(controller.points.containsKey(startId), isFalse);
    expect(controller.lines.containsKey(lineId), isFalse);
    expect(controller.errorMessage, isNull);
  });

  test(
      'selectedPointDeleteBlockedReason no longer flags a point referenced by a circle - '
      'deleting it now cascades to the circle instead of being disallowed', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(10, 10);
    final centerId = controller.circleCenterPointId;
    await controller.handleCanvasTap(15, 10);
    controller.exitToSelectMode();
    final circleId = controller.circles.keys.first;

    await controller.handleCanvasTap(10, 10);

    expect(controller.selection!.id, centerId);
    expect(controller.selectedPointDeleteBlockedReason, isNull);

    await controller.deleteSelected();

    expect(controller.points.containsKey(centerId), isFalse);
    expect(controller.circles.containsKey(circleId), isFalse);
    expect(controller.errorMessage, isNull);
  });

  test('selectedPointDeleteBlockedReason is null for a genuinely unreferenced point', () async {
    controller.selectDrawTool(SketchTool.point); // (an abandoned Line chain start is taken back now)
    await controller.handleCanvasTap(20, 20);
    controller.exitToSelectMode();

    await controller.handleCanvasTap(20, 20);

    expect(controller.selection, isNotNull);
    expect(controller.selectedPointDeleteBlockedReason, isNull);
  });

  test('deleteSelected removes a selected line and clears the selection', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    controller.finishChain();
    controller.exitToSelectMode();
    final lineId = controller.lines.keys.first;

    // Away from the line's midpoint (2.5, 0) - see the selection-set test
    // above for why.
    await controller.handleCanvasTap(4, 0.1);
    expect(controller.selection!.id, lineId);

    await controller.deleteSelected();

    expect(controller.lines.containsKey(lineId), isFalse);
    expect(controller.selection, isNull);
    expect(controller.errorMessage, isNull);
  });

  test('deleteSelected removes a genuinely unreferenced point and clears the selection', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(20, 20);
    controller.exitToSelectMode();
    final pointId = controller.points.keys.last;

    await controller.handleCanvasTap(20, 20);
    expect(controller.selection!.id, pointId);

    await controller.deleteSelected();

    expect(controller.points.containsKey(pointId), isFalse);
    expect(controller.selection, isNull);
    expect(controller.errorMessage, isNull);
  });

  test('deleteSelected surfaces a backend rejection reason and keeps the selection', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(20, 20);
    controller.exitToSelectMode();
    final pointId = controller.points.keys.last;
    backend.blockedPointIds.add(pointId);

    await controller.handleCanvasTap(20, 20);
    expect(controller.selection!.id, pointId);
    expect(controller.selectedPointDeleteBlockedReason, isNull); // not locally tracked

    await controller.deleteSelected();

    expect(controller.points.containsKey(pointId), isTrue);
    expect(controller.selection, isNotNull);
    expect(controller.selection!.id, pointId);
    expect(controller.errorMessage, contains('constraint'));
  });

  test('adoptSketch loads an existing Sketch instead of creating a new one', () async {
    // A fresh controller, not the shared one from setUp - that one has
    // already called ensureSketch(), and adoptSketch() is a no-op once a
    // Sketch is already adopted.
    final freshBackend = _FakeBackend();
    freshBackend.seedSketch('sketch-99', 'origin-99');
    final mockClient = MockClient((request) async => freshBackend.handle(request));
    final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));

    await freshController.adoptSketch('sketch-99');

    expect(freshController.points.keys, ['origin-99']);
    expect(freshController.points['origin-99']!.x, 0);
    expect(freshController.points['origin-99']!.y, 0);
    expect(freshController.errorMessage, isNull);
  });

  group('world axis lines (O2, docs/origin-scope.md section 5)', () {
    late _FakeBackend axisBackend;
    late SketchController axisController;

    setUp(() async {
      axisBackend = _FakeBackend();
      axisBackend.seedSketch('sketch-99', 'origin-99');
      axisBackend.seedWorldAxes('sketch-99', 'origin-99');
      final mockClient = MockClient((request) async => axisBackend.handle(request));
      axisController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await axisController.adoptSketch('sketch-99');
    });

    test('adoptSketch reads world_axis_lines; the tips are origin geometry, the axis lines are not points', () {
      expect(axisController.worldAxisLines, {'x': 'x-axis-line', 'y': 'y-axis-line'});
      expect(axisController.isWorldAxisLine('x-axis-line'), isTrue);
      expect(axisController.worldAxisOf('y-axis-line'), 'y');
      expect(axisController.isAxisTip('x-axis-tip'), isTrue);
      expect(axisController.isAxisTip('origin-99'), isFalse);
      expect(axisController.originGeometryPointIds, {'origin-99', 'x-axis-tip', 'y-axis-tip'});
    });

    test('a missing world_axis_lines key reads as no axes', () {
      final dto = SketchDto.fromJson({'id': 's', 'plane': 'XY', 'origin_point_id': 'o'});
      expect(dto.worldAxisLines, isEmpty);
    });

    test('the X axis is hit far beyond its tip, and on its tip the line wins, never the tip', () {
      axisController.moveCursorToSketchPoint(60, 0.05);
      final far = axisController.hoveredEntity(20);
      expect(far?.kind, SelectionKind.line);
      expect(far?.id, 'x-axis-line');

      axisController.moveCursorToSketchPoint(-45, 0.02);
      expect(axisController.hoveredEntity(20)?.id, 'x-axis-line');

      axisController.moveCursorToSketchPoint(10, 0);
      final onTip = axisController.hoveredEntity(20);
      expect(onTip?.kind, SelectionKind.line);
      expect(onTip?.id, 'x-axis-line');
    });

    test('a user Line drawn on the X axis wins the tie over the axis; past its ends the axis is hit', () async {
      axisController.selectDrawTool(SketchTool.line);
      axisController.moveCursorToSketchPoint(20, 0);
      await axisController.handleCanvasTap(20, 0);
      axisController.moveCursorToSketchPoint(40, 0);
      await axisController.handleCanvasTap(40, 0);
      axisController.finishChain();
      axisController.exitToSelectMode();
      final userLineId = axisController.lines.keys.firstWhere((id) => !axisController.isWorldAxisLine(id));

      axisController.moveCursorToSketchPoint(30, 0);
      expect(axisController.hoveredEntity(20)?.id, userLineId);
      for (final (x, y) in [(30.0, 0.01), (23.3, 0.07), (37.77, -0.013)]) {
        axisController.moveCursorToSketchPoint(x, y);
        expect(axisController.hoveredEntity(20)?.id, userLineId, reason: 'at ($x, $y)');
      }

      axisController.moveCursorToSketchPoint(70, 0);
      expect(axisController.hoveredEntity(20)?.id, 'x-axis-line');
    });

    test('a Point dropped on the X axis beyond its tip gets Point on Line, not a tie to the tip', () async {
      axisController.selectDrawTool(SketchTool.point);
      axisController.moveCursorToSketchPoint(25, 0);
      await axisController.handleCanvasTap(25, 0);
      final onLine = axisController.constraints.values.whereType<PointOnLineConstraintDto>().single;
      expect(onLine.lineId, 'x-axis-line');

      axisController.moveCursorToSketchPoint(0, 10);
      await axisController.handleCanvasTap(0, 10);
      final ties = axisController.constraints.values.whereType<CoincidentConstraintDto>();
      expect(ties.any((c) => c.pointAId == 'y-axis-tip' || c.pointBId == 'y-axis-tip'), isFalse);
      final onY = axisController.constraints.values.whereType<PointOnLineConstraintDto>();
      expect(onY.map((c) => c.lineId), contains('y-axis-line'));
    });

    test('an axis line cannot be deleted, given Equal, or picked by Select All', () async {
      axisController.moveCursorToSketchPoint(30, 0);
      await axisController.handleCanvasTap(30, 0);
      expect(axisController.selection?.id, 'x-axis-line');
      expect(axisController.selectedPointDeleteBlockedReason, contains('X axis'));
      // Both of its Points are pinned: nothing is offered for it alone.
      expect(axisController.availableConstraintOptions, isEmpty);

      axisController.selectAll();
      expect(axisController.selectionSet.where((s) => axisController.isWorldAxisLine(s.id)), isEmpty);
      expect(axisController.selectionSet.where((s) => axisController.isAxisTip(s.id)), isEmpty);
    });

    test('with a free Line, an axis line is offered Parallel but never Equal', () async {
      axisController.selectDrawTool(SketchTool.line);
      await axisController.handleCanvasTap(3, 4);
      await axisController.handleCanvasTap(8, 7);
      axisController.finishChain();
      axisController.exitToSelectMode();
      final freeLineId = axisController.lines.keys.firstWhere((id) => !axisController.isWorldAxisLine(id));

      axisController.selectClick = SelectClick.toggle;
      axisController.selectEntity(const SketchSelection(kind: SelectionKind.line, id: 'x-axis-line'));
      axisController.selectEntity(SketchSelection(kind: SelectionKind.line, id: freeLineId));
      final types = axisController.availableConstraintOptions.map((o) => o.type).toSet();
      expect(types, contains(ConstraintOptionType.parallel));
      expect(types, isNot(contains(ConstraintOptionType.equalLength)));
    });

    test('Trim refuses an axis line and sends nothing', () async {
      axisController.enterTrimMode();
      axisBackend.requestLog.clear();
      await axisController.handleCanvasTap(30, 0);
      expect(axisController.errorMessage, contains("X axis is part of the sketch's origin"));
      expect(axisBackend.requestLog.where((r) => r.startsWith('POST')), isEmpty);
      expect(axisController.lines['x-axis-line'], isNotNull);
    });
  });

  group('pickReferenceGhostVertex (Sketcher-roadmap Phase 4.3 v1)', () {
    Future<(SketchController, _FakeBackend)> adoptedController() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99', partId: 'part-1', sketchFeatureId: 'sketch-feat-1');
      return (freshController, freshBackend);
    }

    test('materializes a real Point and adds it to the dimension pick', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();

      await freshController.pickReferenceGhostVertex('body-1', 3);

      expect(freshBackend.convertVertexRequestCount, 1);
      expect(freshController.dimensionSelection, hasLength(1));
      expect(freshController.dimensionSelection.single.kind, SelectionKind.point);
      final pointId = freshController.dimensionSelection.single.id;
      expect(freshController.points.containsKey(pointId), isTrue);
      expect(freshController.errorMessage, isNull);
    });

    test('re-picking the same body vertex reuses the already-materialized Point', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();
      await freshController.pickReferenceGhostVertex('body-1', 3);
      final firstPointId = freshController.dimensionSelection.single.id;
      // Toggling the same pick off (mirrors _applyDimensionHit's own
      // "tapping an already-picked entity again removes it" rule).
      await freshController.pickReferenceGhostVertex('body-1', 3);
      expect(freshController.dimensionSelection, isEmpty);

      await freshController.pickReferenceGhostVertex('body-1', 3);

      expect(freshBackend.convertVertexRequestCount, 1); // still just the one network call (the cache; the route is idempotent anyway)
      expect(freshController.dimensionSelection.single.id, firstPointId);
    });

    test('picking two different body vertices materializes two distinct Points - and offers reference dimensions between two pinned things',
        () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();

      await freshController.pickReferenceGhostVertex('body-1', 0);
      await freshController.pickReferenceGhostVertex('body-1', 1);

      expect(freshBackend.convertVertexRequestCount, 2);
      expect(freshController.dimensionSelection, hasLength(2));
      // Both are pinned to the part (the design table's rule): a driving dimension between them could only over-constrain the sketch, so the
      // previews are reference dimensions (the catalogue's `pinned` block, scope decision 4).
      expect({for (final g in freshController.pendingDimensionOptions) g.key: g.referenceKind}, {'linear': 'distance', 'h': 'horizontal', 'v': 'vertical'});
      expect(freshController.pendingDimensionOptions.every((g) => g.displayLabel.startsWith('Reference ')), isTrue);
      expect(freshController.dimensionOptionsAreReferences, isTrue);
    });

    test('a reference preview between two pinned things: the drop keeps it as a reference dimension, with no value and no constraint', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();
      await freshController.pickReferenceGhostVertex('body-1', 0);
      await freshController.pickReferenceGhostVertex('body-1', 1);
      expect(freshController.selectPendingDimensionKind('h'), isTrue);

      expect(freshController.dropPendingDimension(), isTrue);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      expect(freshController.activeGhostKey, isNull); // no value editor
      expect(freshBackend.referenceDimensions, hasLength(1));
      expect(freshController.referenceDimensions.single.kind, 'horizontal');
      expect(freshController.constraints, isEmpty); // nothing reached the solver
      expect(freshController.ghosts, isEmpty);
      expect(freshController.dimensionSelection, isEmpty);
    });

    test('a reference preview tapped, or confirmed through the editor path, is kept the same way', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();
      await freshController.pickReferenceGhostVertex('body-1', 0);
      await freshController.pickReferenceGhostVertex('body-1', 1);
      await freshController.confirmGhostValue('linear', 123);
      expect(freshBackend.referenceDimensions, hasLength(1));
      expect(freshController.referenceDimensions.single.kind, 'distance');
      expect(freshController.constraints, isEmpty);

      await freshController.pickReferenceGhostVertex('body-1', 0);
      await freshController.pickReferenceGhostVertex('body-1', 2);
      freshController.tapGhost('v');
      expect(freshController.activeGhostKey, isNull);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(freshBackend.referenceDimensions, hasLength(2));
    });

    test('a body vertex and a free sketch point still offer the distance ghosts', () async {
      final (freshController, _) = await adoptedController();
      freshController.enterDimensionMode();
      // A free Point, away from the (soon pinned) reference corner at (6, 0).
      freshController.points['free-1'] = const SketchPointView(id: 'free-1', x: 20, y: 20);

      await freshController.pickReferenceGhostVertex('body-1', 0);
      await freshController.handleCanvasTap(20, 20);

      expect(freshController.dimensionSelection, hasLength(2));
      expect(freshController.pendingDimensionOptions.map((g) => g.key).toSet(), {'v', 'h', 'linear'});
    });

    test('is a no-op without a documentPartId/sketchFeatureId (e.g. a bare, non-Part sketch)', () async {
      // The shared `controller` from setUp() called ensureSketch(), which
      // never sets these - the same as any Sketch reached outside PartScreen.
      controller.enterDimensionMode();

      await controller.pickReferenceGhostVertex('body-1', 0);

      expect(controller.dimensionSelection, isEmpty);
    });
  });

  group('pickReferenceGhostEdge (Sketcher-roadmap Phase 4.3 v2)', () {
    Future<(SketchController, _FakeBackend)> adoptedController() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99', partId: 'part-1', sketchFeatureId: 'sketch-feat-1');
      return (freshController, freshBackend);
    }

    test('materializes a real Line (and its two endpoint Points) and adds it to the dimension pick',
        () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();

      await freshController.pickReferenceGhostEdge('body-1', 0);

      expect(freshBackend.convertEdgeRequestCount, 1);
      expect(freshController.dimensionSelection, hasLength(1));
      expect(freshController.dimensionSelection.single.kind, SelectionKind.line);
      final lineId = freshController.dimensionSelection.single.id;
      final line = freshController.lines[lineId];
      expect(line, isNotNull);
      expect(freshController.points.containsKey(line!.startPointId), isTrue);
      expect(freshController.points.containsKey(line.endPointId), isTrue);
      // A body edge is pinned to the part (both its Points are), so its own length is not offered as a driving dimension: reference ones instead.
      expect({for (final g in freshController.pendingDimensionOptions) g.key: g.referenceKind},
          {'length': 'distance', 'h': 'horizontal', 'v': 'vertical', 'horizontalAngle': 'horizontal_angle'});
      expect(freshController.errorMessage, isNull);
      // On-device feedback (bug fix): a materialized Body edge is a
      // reference to dimension against, not new solid geometry the user
      // drew - it must come back construction (see create_external_edge_
      // reference's own construction=True).
      expect(line.construction, isTrue);
    });

    test('re-picking the same body edge reuses the already-materialized Line', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();
      await freshController.pickReferenceGhostEdge('body-1', 0);
      final firstLineId = freshController.dimensionSelection.single.id;
      // Toggling the same pick off (mirrors _applyDimensionHit's own
      // "tapping an already-picked entity again removes it" rule).
      await freshController.pickReferenceGhostEdge('body-1', 0);
      expect(freshController.dimensionSelection, isEmpty);

      await freshController.pickReferenceGhostEdge('body-1', 0);

      expect(freshBackend.convertEdgeRequestCount, 1); // still just the one network call
      expect(freshController.dimensionSelection.single.id, firstLineId);
    });

    test('picking two different (parallel) body edges makes both references - and offers only a reference distance between them', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();

      await freshController.pickReferenceGhostEdge('body-1', 0);
      await freshController.pickReferenceGhostEdge('body-1', 1);

      expect(freshBackend.convertEdgeRequestCount, 2);
      expect(freshController.dimensionSelection, hasLength(2));
      expect({for (final g in freshController.pendingDimensionOptions) g.key: g.referenceKind}, {'lineDistance': 'distance'});
    });

    test('a body edge and a free parallel line still offer the lineDistance ghost', () async {
      final (freshController, _) = await adoptedController();
      // A free line parallel to the reference edge the fake derives for ('body-1', 0): (6, 0)-(16, 0).
      freshController.selectDrawTool(SketchTool.line);
      await freshController.handleCanvasTap(6, 20);
      await freshController.handleCanvasTap(16, 20);
      freshController.finishChain();
      freshController.enterDimensionMode();

      await freshController.pickReferenceGhostEdge('body-1', 0);
      await freshController.handleCanvasTap(8, 20); // on the free line, away from its midpoint

      expect(freshController.dimensionSelection, hasLength(2));
      expect(freshController.ghosts.map((g) => g.key).toSet(), {'lineDistance'});
    });

    test('is a no-op without a documentPartId/sketchFeatureId (e.g. a bare, non-Part sketch)', () async {
      controller.enterDimensionMode();

      await controller.pickReferenceGhostEdge('body-1', 0);

      expect(controller.dimensionSelection, isEmpty);
    });
  });

  group('implicit references and reference health (reference-identity overhaul)', () {
    Future<(SketchController, _FakeBackend)> adoptedController({
      List<Map<String, dynamic>> statuses = const [],
      bool reuseEdgeEndpoints = false,
      _FakeBackend? existing,
    }) async {
      final freshBackend = existing ?? _FakeBackend();
      if (existing == null) freshBackend.seedSketch('sketch-99', 'origin-99');
      freshBackend.referenceStatuses = [...statuses];
      freshBackend.reuseConvertedEdgeEndpoints = reuseEdgeEndpoints;
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99', partId: 'part-1', sketchFeatureId: 'sketch-feat-1');
      return (freshController, freshBackend);
    }

    test('ensureReferencePoint makes the pinned Point once, with no Convert mode and no undo entry', () async {
      final (freshController, freshBackend) = await adoptedController();

      final first = await freshController.ensureReferencePoint('body-1', 3);
      final second = await freshController.ensureReferencePoint('body-1', 3);

      expect(first, isNotNull);
      expect(second, first);
      expect(freshBackend.convertVertexRequestCount, 1);
      expect(freshController.points.containsKey(first), isTrue);
      expect(freshController.mode, isNot(SketchMode.convert));
      expect(freshController.canUndo, isFalse); // a reference is not something the user drew
    });

    test('a reference the sketch makes silently is a helper: flagged, not offered for selection, drawn by the canvas quietly', () async {
      final (freshController, _) = await adoptedController();

      final pointId = await freshController.ensureReferencePoint('body-1', 3);
      final edge = await freshController.ensureReferenceEdge('body-1', 0);

      expect(freshController.isReferenceHelper(pointId!), isTrue);
      expect(freshController.isReferenceHelper(edge!.id), isTrue);
      final point = freshController.points[pointId]!;
      // a helper corner is still the part's own corner, and is picked the way a ghost corner is (aimed at, then tapped exactly on it); it is never deletable
      freshController.exitToSelectMode();
      await freshController.handleCanvasTap(point.x, point.y);
      expect(freshController.selectionSet.map((s) => s.id), [pointId]);
      expect(freshController.selectedPointDeleteBlockedReason, isNotNull);
      final line = freshController.lines[edge.id]!;
      final start = freshController.points[line.startPointId]!;
      final end = freshController.points[line.endPointId]!;
      expect(freshController.hasEntityNear((start.x + end.x) / 2, (start.y + end.y) / 2, 0.5), isFalse);
    });

    test('an ordinary Convert Entities pick is real geometry, not a helper', () async {
      final (freshController, _) = await adoptedController();
      freshController.enterConvertEntitiesMode();

      await freshController.pickConvertEntityEdge('body-1', 0);

      expect(freshController.lines, hasLength(1));
      expect(freshController.isReferenceHelper(freshController.lines.keys.single), isFalse);
      expect(freshController.lines.values.single.construction, isFalse); // real geometry, not construction
    });

    test('ensureReferenceFace: a flat face square to the sketch is a pinned line, a round face a live centre, both helpers, asked once', () async {
      final (freshController, freshBackend) = await adoptedController();

      final flat = await freshController.ensureReferenceFace('body-1', 0);
      final flatAgain = await freshController.ensureReferenceFace('body-1', 0);
      final round = await freshController.ensureReferenceFace('body-1', 1);

      expect(flat!.kind, SelectionKind.line);
      expect(freshController.isReferenceHelper(flat.id), isTrue);
      expect(flatAgain!.id, flat.id); // the real route is idempotent; the controller does not stack a second view of it
      expect(freshController.lines, hasLength(1));
      expect(round!.kind, SelectionKind.point);
      expect(freshController.isReferenceHelper(round.id), isTrue);
      expect(freshController.canUndo, isFalse);
      expect(freshBackend.convertFaceRequestCount, 3);
    });

    test('a face the backend refuses leaves nothing behind and says why', () async {
      final (freshController, _) = await adoptedController();
      final pointsBefore = freshController.points.length;

      final refused = await freshController.ensureReferenceFace('body-1', 7);

      expect(refused, isNull);
      expect(freshController.points.length, pointsBefore);
      expect(freshController.lines, isEmpty);
      expect(freshController.errorMessage, isNotNull);
    });

    test('a reference dimension of two picked corners: offered, made, shown in brackets, survives a solve, removable, and a helper it holds stays', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();
      final first = await freshController.ensureReferencePoint('body-1', 0);
      final second = await freshController.ensureReferencePoint('body-1', 3);
      // what a tap on each ghost corner does in Dimension mode: ensure the pinned point, then tap exactly on it
      for (final id in [first!, second!]) {
        final p = freshController.points[id]!;
        await freshController.handleCanvasTap(p.x, p.y);
      }
      expect(freshController.dimensionSelection, hasLength(2));
      expect(freshController.referenceDimensionKinds, ['distance', 'horizontal', 'vertical']);

      expect(await freshController.addReferenceDimension('distance'), isTrue);

      expect(freshController.referenceDimensions, hasLength(1));
      expect(freshController.dimensionSelection, isEmpty);
      final a = freshController.points[first]!;
      final b = freshController.points[second]!;
      final expected = math.sqrt(math.pow(b.x - a.x, 2) + math.pow(b.y - a.y, 2));
      expect(freshController.referenceDimensions.single.value, closeTo(expected, 1e-9));
      final label = freshController.referenceDimensionLabels.single;
      expect(label.text, startsWith('('));
      expect(label.text, endsWith(')'));
      expect({label.anchorA, label.anchorB}, {(a.x, a.y), (b.x, b.y)});
      expect(freshController.constraintOverlayItems().whereType<ReferenceDimensionItem>(), hasLength(1)); // the 3D overlay gets it too
      expect(freshController.constraints, isEmpty); // nothing reached the solver
      expect(freshBackend.referenceDimensions, hasLength(1));
      // the same dimension again is the same one
      freshController.enterDimensionMode();
      for (final id in [first, second]) {
        final p = freshController.points[id]!;
        await freshController.handleCanvasTap(p.x, p.y);
      }
      await freshController.addReferenceDimension('distance');
      expect(freshController.referenceDimensions, hasLength(1));

      await freshController.deleteReferenceDimension(freshController.referenceDimensions.single.id);

      expect(freshController.referenceDimensions, isEmpty);
      expect(freshBackend.referenceDimensions, isEmpty);
      expect(freshController.referenceDimensionLabels, isEmpty);
    });

    test('a bare sketch cannot make a reference dimension, and a pick that makes no dimension offers none', () async {
      expect(await controller.addReferenceDimension('distance'), isFalse);
      final (freshController, _) = await adoptedController();
      freshController.enterDimensionMode();
      expect(freshController.referenceDimensionKinds, isEmpty);
      final only = await freshController.ensureReferencePoint('body-1', 0);
      final p = freshController.points[only!]!;
      await freshController.handleCanvasTap(p.x, p.y);
      expect(freshController.dimensionSelection, hasLength(1));
      expect(freshController.referenceDimensionKinds, isEmpty); // one corner alone is nothing to measure
    });

    test('ensureReferencePoint is a no-op for a bare, non-Part sketch', () async {
      expect(await controller.ensureReferencePoint('body-1', 0), isNull);
      expect(backend.convertVertexRequestCount, 0);
    });

    test('a draw tool aimed at two body corners draws between the two reference Points (snap, no new Points)', () async {
      final (freshController, _) = await adoptedController();
      freshController.selectDrawTool(SketchTool.line);

      // What SketchCanvas._tapOnReferenceVertex does for a tap on a ghost corner: ensure the Point, then tap exactly on it.
      for (final vertex in [0, 1]) {
        final pointId = await freshController.ensureReferencePoint('body-1', vertex);
        final point = freshController.points[pointId]!;
        await freshController.handleCanvasTap(point.x, point.y);
      }

      expect(freshController.lines, hasLength(1));
      final line = freshController.lines.values.single;
      final referenceIds = {
        for (final entry in freshController.points.entries)
          if (entry.key != 'origin-99') entry.key,
      };
      expect(referenceIds, hasLength(2)); // nothing but the two reference Points exists
      expect({line.startPointId, line.endPointId}, referenceIds);
    });

    test('select mode picks the reference Point it was aimed at (selectEntity on the ensured Point)', () async {
      final (freshController, _) = await adoptedController();
      freshController.exitToSelectMode();
      final pointId = await freshController.ensureReferencePoint('body-1', 2);
      final point = freshController.points[pointId]!;

      await freshController.handleCanvasTap(point.x, point.y);

      expect(freshController.selectionSet.map((s) => s.id), [pointId]);
    });

    test('ensureReferenceEdge makes a construction Line once and reuses it, leaving no undo entry', () async {
      final (freshController, freshBackend) = await adoptedController();

      final first = await freshController.ensureReferenceEdge('body-1', 0);
      final second = await freshController.ensureReferenceEdge('body-1', 0);

      expect(first, isNotNull);
      expect(first!.kind, SelectionKind.line);
      expect(second!.id, first.id);
      expect(freshBackend.convertEdgeRequestCount, 1);
      expect(freshController.lines[first.id]!.construction, isTrue);
      expect(freshController.canUndo, isFalse);
    });

    test('an edge already joined by a line is reused when the sketch is reopened (the duplicate the backend makes is dropped)', () async {
      final (firstSession, freshBackend) = await adoptedController(reuseEdgeEndpoints: true);
      final original = await firstSession.ensureReferenceEdge('body-1', 0);
      expect(freshBackend.lines, hasLength(1));

      // A new session over the same backend state: the per-session cache is empty and the backend hands back a second Line on the same two Points.
      final (secondSession, _) = await adoptedController(existing: freshBackend, reuseEdgeEndpoints: true);
      final again = await secondSession.ensureReferenceEdge('body-1', 0);

      expect(again!.id, original!.id);
      expect(secondSession.lines, hasLength(1));
      expect(freshBackend.lines, hasLength(1)); // the new duplicate was deleted on the backend too
    });

    test('a circular edge gives a reference circle, not a chord', () async {
      final (freshController, _) = await adoptedController();

      final selection = await freshController.ensureReferenceEdge('body-1', 100);

      expect(selection!.kind, SelectionKind.circle);
      expect(freshController.circles[selection.id]!.construction, isTrue);
    });

    test('dimension mode aimed at a corner still adds the (now idempotently made) Point to the pick', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterDimensionMode();

      await freshController.pickReferenceGhostVertex('body-1', 4);

      expect(freshBackend.convertVertexRequestCount, 1);
      expect(freshController.dimensionSelection.single.kind, SelectionKind.point);
    });

    Map<String, dynamic> status(String pointId, String state, {String reason = '', List<int> candidates = const []}) => {
          'point_id': pointId,
          'body_id': 'body-1',
          'vertex_index': 3,
          'status': state,
          'reason': reason,
          'method': 'signature',
          'candidates': candidates,
        };

    test('flagged references load when the sketch opens and are told apart as lost / potentially moved', () async {
      final backendWithPoints = _FakeBackend()..seedSketch('sketch-99', 'origin-99');
      backendWithPoints.points['p-lost'] = {'id': 'p-lost', 'x': 1.0, 'y': 1.0, 'is_locked': true};
      backendWithPoints.points['p-moved'] = {'id': 'p-moved', 'x': 2.0, 'y': 2.0, 'is_locked': true};
      final (freshController, _) = await adoptedController(
        existing: backendWithPoints,
        statuses: [
          status('p-lost', 'lost', reason: 'consumed_by_fillet-1'),
          status('p-moved', 'potentially_moved', reason: 'nearest_of_identical_vertices'),
        ],
      );

      expect(freshController.hasFlaggedReferences, isTrue);
      expect(freshController.lostReferencePointIds, {'p-lost'});
      expect(freshController.movedReferencePointIds, {'p-moved'});
      expect(freshController.describeReferenceProblem('p-lost'), contains('removed by an earlier feature'));
      expect(freshController.describeReferenceProblem('p-moved'), contains('nearest of several identical'));
    });

    test('healthy and merely re-followed references are not flagged', () async {
      final backendWithPoints = _FakeBackend()..seedSketch('sketch-99', 'origin-99');
      backendWithPoints.points['p-ok'] = {'id': 'p-ok', 'x': 1.0, 'y': 1.0, 'is_locked': true};
      final (freshController, _) = await adoptedController(
        existing: backendWithPoints,
        statuses: [status('p-ok', 'followed')],
      );

      expect(freshController.hasFlaggedReferences, isFalse);
    });

    test('re-attaching: pick the replacement corner and the same Point follows it, then the flag is gone', () async {
      final backendWithPoints = _FakeBackend()..seedSketch('sketch-99', 'origin-99');
      backendWithPoints.points['p-lost'] = {'id': 'p-lost', 'x': 1.0, 'y': 1.0, 'is_locked': true};
      final (freshController, freshBackend) = await adoptedController(
        existing: backendWithPoints,
        statuses: [status('p-lost', 'lost', reason: 'ambiguous', candidates: [5, 6])],
      );
      expect(freshController.reattachCandidates, isEmpty); // not reattaching yet

      freshController.beginReattach('p-lost');
      expect(freshController.isReattaching, isTrue);
      expect(freshController.reattachCandidates, {('body-1', 5), ('body-1', 6)});
      await freshController.reattachTo('body-1', 6);

      expect(freshBackend.reattachRequests, ['p-lost:body-1:vertex:6']);
      expect(freshController.isReattaching, isFalse);
      expect(freshController.hasFlaggedReferences, isFalse);
      expect(freshController.points['p-lost']!.y, 6); // same Point id, moved to the replacement corner
    });

    test('a circle centre is re-attached by picking a circular EDGE, and says so', () async {
      final backendWithPoints = _FakeBackend()..seedSketch('sketch-99', 'origin-99');
      backendWithPoints.points['p-centre'] = {'id': 'p-centre', 'x': 1.0, 'y': 1.0, 'is_locked': true};
      final (freshController, freshBackend) = await adoptedController(
        existing: backendWithPoints,
        statuses: [{...status('p-centre', 'lost', reason: 'not_coplanar'), 'kind': 'circle_centre'}],
      );
      expect(freshController.referenceStatusOf('p-centre')!.isCircleCentre, isTrue);
      expect(freshController.describeReferenceProblem('p-centre'), contains('no longer lies in this sketch'));

      freshController.beginReattach('p-centre');
      expect(freshController.reattachWantsEdge, isTrue);
      await freshController.reattachTo('body-1', 7);

      expect(freshBackend.reattachRequests, ['p-centre:body-1:edge:7']);
      expect(freshController.hasFlaggedReferences, isFalse);
    });

    test('a vertex reference does not want an edge', () async {
      final backendWithPoints = _FakeBackend()..seedSketch('sketch-99', 'origin-99');
      backendWithPoints.points['p-lost'] = {'id': 'p-lost', 'x': 1.0, 'y': 1.0, 'is_locked': true};
      final (freshController, _) = await adoptedController(existing: backendWithPoints, statuses: [status('p-lost', 'lost')]);
      freshController.beginReattach('p-lost');
      expect(freshController.reattachWantsEdge, isFalse);
    });

    test('cancelReattach leaves the reference flagged and sends nothing', () async {
      final backendWithPoints = _FakeBackend()..seedSketch('sketch-99', 'origin-99');
      backendWithPoints.points['p-lost'] = {'id': 'p-lost', 'x': 1.0, 'y': 1.0, 'is_locked': true};
      final (freshController, freshBackend) = await adoptedController(
        existing: backendWithPoints,
        statuses: [status('p-lost', 'lost')],
      );
      freshController.beginReattach('p-lost');

      freshController.cancelReattach();

      expect(freshController.isReattaching, isFalse);
      expect(freshController.lostReferencePointIds, {'p-lost'});
      expect(freshBackend.reattachRequests, isEmpty);
    });

    test('confirmReference clears a potentially-moved flag', () async {
      final backendWithPoints = _FakeBackend()..seedSketch('sketch-99', 'origin-99');
      backendWithPoints.points['p-moved'] = {'id': 'p-moved', 'x': 2.0, 'y': 2.0, 'is_locked': true};
      final (freshController, freshBackend) = await adoptedController(
        existing: backendWithPoints,
        statuses: [status('p-moved', 'potentially_moved', reason: 'unique_fingerprint_far')],
      );

      await freshController.confirmReference('p-moved');

      expect(freshBackend.confirmRequests, ['p-moved']);
      expect(freshController.hasFlaggedReferences, isFalse);
    });

    test('the flagged Points of a selected Line are offered to the ribbon, lost ones first', () async {
      final backendWithPoints = _FakeBackend()..seedSketch('sketch-99', 'origin-99');
      backendWithPoints.points['a'] = {'id': 'a', 'x': 0.0, 'y': 0.0, 'is_locked': true};
      backendWithPoints.points['b'] = {'id': 'b', 'x': 5.0, 'y': 0.0, 'is_locked': true};
      backendWithPoints.lines['l'] = {'id': 'l', 'start_point_id': 'a', 'end_point_id': 'b', 'length': 5.0, 'construction': true};
      final (freshController, _) = await adoptedController(
        existing: backendWithPoints,
        statuses: [status('a', 'potentially_moved'), status('b', 'lost')],
      );

      freshController.selectEntity(SketchSelection(kind: SelectionKind.line, id: 'l'));

      expect(freshController.flaggedReferencePointsInSelection, ['b', 'a']);
    });
  });

  group('pickConvertEntityVertex (P48, Sketcher-roadmap Phase 9 v1: Convert Entities)', () {
    Future<(SketchController, _FakeBackend)> adoptedController() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99', partId: 'part-1', sketchFeatureId: 'sketch-feat-1');
      return (freshController, freshBackend);
    }

    test('materializes a real, non-construction Point (not a dimension pick)', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterConvertEntitiesMode();

      await freshController.pickConvertEntityVertex('body-1', 3);

      expect(freshBackend.convertVertexRequestCount, 1);
      // Unlike pickReferenceGhostVertex, this never touches dimensionSelection
      // - Convert Entities just drops real geometry into the sketch.
      expect(freshController.dimensionSelection, isEmpty);
      expect(freshController.points, hasLength(2)); // origin + the converted point
      expect(freshController.errorMessage, isNull);
    });

    test('undo deletes the Point this call created', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterConvertEntitiesMode();
      await freshController.pickConvertEntityVertex('body-1', 3);
      final pointId = freshController.points.keys.firstWhere((id) => id != 'origin-99');
      expect(freshController.canUndo, isTrue);

      await freshController.undo();

      expect(freshController.points.containsKey(pointId), isFalse);
      expect(freshBackend.points.containsKey(pointId), isFalse);
    });

    test('re-picking the same body vertex (backend reuses the existing Point) pushes no extra undo entry',
        () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterConvertEntitiesMode();
      await freshController.pickConvertEntityVertex('body-1', 3);

      await freshController.pickConvertEntityVertex('body-1', 3);

      expect(freshBackend.convertVertexRequestCount, 2); // still hits the network each tap...
      expect(freshController.points, hasLength(2)); // ...but the backend reused the same Point id
      // One undo should remove the Point entirely, proving the second pick
      // never pushed its own delete entry on top of the first's.
      await freshController.undo();
      expect(freshController.points, hasLength(1));
      expect(freshController.canUndo, isFalse);
    });

    test('is a no-op without a documentPartId/sketchFeatureId (e.g. a bare, non-Part sketch)', () async {
      controller.enterConvertEntitiesMode();
      final pointCountBefore = controller.points.length;

      await controller.pickConvertEntityVertex('body-1', 0);

      expect(controller.points, hasLength(pointCountBefore));
    });

    test(
        'on-device feedback ("all the converted lines are completely mobile... should be locked at '
        'that projection point"): the converted Point refuses to start a drag', () async {
      final (freshController, _) = await adoptedController();
      freshController.enterConvertEntitiesMode();
      await freshController.pickConvertEntityVertex('body-1', 3);
      final pointId = freshController.points.keys.firstWhere((id) => id != 'origin-99');
      freshController.exitToSelectMode();

      final started = freshController.beginPointDrag(pointId);

      expect(started, isFalse);
      expect(freshController.draggingPointId, isNull);
    });
  });

  group('pickConvertEntityEdge (P48, Sketcher-roadmap Phase 9 v1: Convert Entities)', () {
    Future<(SketchController, _FakeBackend)> adoptedController() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99', partId: 'part-1', sketchFeatureId: 'sketch-feat-1');
      return (freshController, freshBackend);
    }

    test('materializes a real, non-construction Line and its two endpoint Points', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterConvertEntitiesMode();

      await freshController.pickConvertEntityEdge('body-1', 0);

      expect(freshBackend.convertEdgeRequestCount, 1);
      expect(freshController.dimensionSelection, isEmpty);
      expect(freshController.lines, hasLength(1));
      final line = freshController.lines.values.single;
      expect(line.construction, isFalse);
      expect(freshController.points.containsKey(line.startPointId), isTrue);
      expect(freshController.points.containsKey(line.endPointId), isTrue);
      expect(freshController.errorMessage, isNull);
    });

    test('undo deletes the Line and both Points this call created, lines before points', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterConvertEntitiesMode();
      await freshController.pickConvertEntityEdge('body-1', 0);
      final line = freshController.lines.values.single;
      final lineId = line.id;
      final startId = line.startPointId;
      final endId = line.endPointId;

      await freshController.undo();

      expect(freshController.lines.containsKey(lineId), isFalse);
      expect(freshController.points.containsKey(startId), isFalse);
      expect(freshController.points.containsKey(endId), isFalse);
      expect(freshBackend.lines.containsKey(lineId), isFalse);
    });

    test('is a no-op without a documentPartId/sketchFeatureId (e.g. a bare, non-Part sketch)', () async {
      controller.enterConvertEntitiesMode();
      final lineCountBefore = controller.lines.length;

      await controller.pickConvertEntityEdge('body-1', 0);

      expect(controller.lines, hasLength(lineCountBefore));
    });

    test(
        'on-device feedback ("all the converted lines are completely mobile... should be locked at '
        'that projection point"): neither of the converted Line\'s two endpoints can start a drag, '
        'nor can the Line itself be grabbed as a rigid body', () async {
      final (freshController, _) = await adoptedController();
      freshController.enterConvertEntitiesMode();
      await freshController.pickConvertEntityEdge('body-1', 0);
      final line = freshController.lines.values.single;
      freshController.exitToSelectMode();

      expect(freshController.beginPointDrag(line.startPointId), isFalse);
      expect(freshController.beginPointDrag(line.endPointId), isFalse);
      expect(freshController.beginLineDrag(line.id), isFalse);
      expect(freshController.draggingPointId, isNull);
      expect(freshController.draggingLineId, isNull);
    });

    test(
        'on-device feedback ("there is a visible radius dimension... any constraining constraints '
        'should not be visible to the user" / "should be locked at that projection point"): '
        'converting a circular edge into an Arc locks its centre Point too, with no auto-created '
        'visible dimension Constraint', () async {
      final (freshController, _) = await adoptedController();
      freshController.enterConvertEntitiesMode();
      // edgeIndex 99 is the fake backend's own sentinel for "resolves as a
      // coplanar circular edge" - see its own handler doc comment.
      await freshController.pickConvertEntityEdge('body-1', 99);
      final arc = freshController.arcs.values.single;
      freshController.exitToSelectMode();

      expect(freshController.beginPointDrag(arc.centerPointId), isFalse);
      expect(freshController.beginPointDrag(arc.startPointId), isFalse);
      expect(freshController.beginPointDrag(arc.endPointId), isFalse);
      // The whole point of pinning every defining Point directly is that no
      // visible Constraint is needed to hold the shape rigid - a first
      // attempt instead confirmed the Arc's own provisional radius
      // DistanceConstraint, which surfaced as an unwanted user-facing
      // dimension (reverted - see this method's own doc comment).
      expect(freshController.constraints.values.whereType<DistanceConstraintDto>(), isEmpty);
    });

    test(
        'bug report 2026-11-18 part C1: an answer with no line (a projected point here; also an ellipse, an elliptical arc or a spline) is read '
        'back from the server instead of failing', () async {
      final (freshController, _) = await adoptedController();
      freshController.enterConvertEntitiesMode();
      // edgeIndex 101 is the fake backend's sentinel for "a straight edge along the normal": one Point, no line.
      await freshController.pickConvertEntityEdge('body-1', 101);
      expect(freshController.errorMessage, isNull);
      expect(freshController.lines, isEmpty);
      final converted = freshController.points.values.where((p) => p.x == 'body-1'.length.toDouble() && p.y == 101.0);
      expect(converted, hasLength(1));
      freshController.exitToSelectMode();
      expect(freshController.beginPointDrag(converted.single.id), isFalse);
    });

    test(
        'converting a full circular edge into a Circle locks its centre AND all four cardinal '
        'Points too', () async {
      final (freshController, _) = await adoptedController();
      freshController.enterConvertEntitiesMode();
      // edgeIndex 100 is the fake backend's own sentinel for "resolves as a
      // coplanar *full* circular edge" - see its own handler doc comment.
      await freshController.pickConvertEntityEdge('body-1', 100);
      final circle = freshController.circles.values.single;
      freshController.exitToSelectMode();

      expect(freshController.beginPointDrag(circle.centerPointId), isFalse);
      for (final cardinalId in circle.cardinalPointIds) {
        expect(freshController.beginPointDrag(cardinalId), isFalse);
      }
      expect(freshController.constraints.values.whereType<DistanceConstraintDto>(), isEmpty);
    });
  });

  group('Convert Entities from another sketch, every shape drawn, one-step undo (bug report 2026-11-18 plan part C3)', () {
    Future<(SketchController, _FakeBackend)> adoptedController({Set<String>? sources = const {'src-1', 'src-2'}}) async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99', partId: 'part-1', sketchFeatureId: 'sketch-feat-1');
      freshController.convertSourceSketchFeatureIds = sources;
      freshController.enterConvertEntitiesMode();
      return (freshController, freshBackend);
    }

    /// Everything the fake holds other than the sketch's origin, as one count (entities and points).
    int serverCount(_FakeBackend b) =>
        b.lines.length + b.arcs.length + b.circles.length + b.ellipses.length + b.ellipseArcs.length + b.splines.length + b.points.length;

    test('a sketch picked in the tree is staged whole, and a second pick un-stages it', () async {
      final (c, _) = await adoptedController();
      expect(c.stageConvertSketch('src-1'), isTrue);
      expect(c.pendingConvertSketches, ['src-1']);
      expect(c.hasPendingConvertSelection, isTrue);
      expect(c.pendingConvertCount, 1);
      expect(c.stageConvertSketch('src-1'), isTrue);
      expect(c.pendingConvertSketches, isEmpty);
      expect(c.hasPendingConvertSelection, isFalse);
    });

    test("another sketch's entities are staged by their ids (pattern copies by their expanded id), a second pick un-stages, Exit discards", () async {
      final (c, _) = await adoptedController();
      expect(c.stageConvertSketchEntity('src-1', 'line-a'), isTrue);
      expect(c.stageConvertSketchEntity('src-1', 'inst-1#2#line-a'), isTrue);
      expect(c.stageConvertSketchEntity('src-2', 'point-x'), isTrue);
      expect(c.pendingConvertSketchEntities, [('src-1', 'line-a'), ('src-1', 'inst-1#2#line-a'), ('src-2', 'point-x')]);
      c.stageConvertSketchEntity('src-1', 'line-a');
      expect(c.pendingConvertSketchEntities, hasLength(2));
      c.discardPendingConvertSelection();
      expect(c.hasPendingConvertSelection, isFalse);
    });

    test('staging a whole sketch takes over that sketch\'s staged entities, and entity picks of a staged sketch are ignored', () async {
      final (c, _) = await adoptedController();
      c.stageConvertSketchEntity('src-1', 'line-a');
      c.stageConvertSketchEntity('src-2', 'line-b');
      c.stageConvertSketch('src-1');
      expect(c.pendingConvertSketchEntities, [('src-2', 'line-b')]);
      expect(c.stageConvertSketchEntity('src-1', 'line-c'), isTrue);
      expect(c.pendingConvertSketchEntities, [('src-2', 'line-b')]);
    });

    test('a sketch LATER in the tree (or this one) is refused with a message and nothing is staged', () async {
      final (c, _) = await adoptedController();
      expect(c.stageConvertSketch('later-1'), isFalse);
      expect(c.errorMessage, SketchController.convertSourceAfterSketchMessage);
      expect(c.stageConvertSketchEntity('later-1', 'line-a'), isFalse);
      expect(c.stageConvertSketch('sketch-feat-1'), isFalse);
      expect(c.hasPendingConvertSelection, isFalse);
      // A staged earlier sketch clears the message again.
      expect(c.stageConvertSketch('src-1'), isTrue);
      expect(c.errorMessage, isNull);
    });

    test('with no list of earlier sketches known, nothing is refused here (the backend decides)', () async {
      final (c, _) = await adoptedController(sources: null);
      expect(c.stageConvertSketch('anything'), isTrue);
    });

    test("a reference to another sketch's Point is made by id, leaves no undo step and is this sketch's own Point", () async {
      final (c, b) = await adoptedController();
      c.exitToSelectMode();
      final made = await c.ensureReferenceSketchEntity('src-1', 'point');
      expect(made!.kind, SelectionKind.point);
      expect(c.points.containsKey(made.id), isTrue);
      expect(c.isReferenceHelper(made.id), isTrue);
      expect(c.canUndo, isFalse);
      expect(b.convertSketchRequests.single, {
        'source_sketch_feature_id': 'src-1',
        'entity_ids': ['point'],
        'construction': true,
        'reference': true,
      });
    });

    test('a midpoint of another sketch, and a sketch later in the tree, are refused in words and nothing is asked', () async {
      final (c, b) = await adoptedController();
      expect(await c.ensureReferenceSketchEntity('src-1', 'mid:line-a'), isNull);
      expect(c.errorMessage, SketchController.otherSketchMidpointMessage);
      expect(await c.ensureReferenceSketchEntity('later-1', 'point'), isNull);
      expect(c.errorMessage, SketchController.convertSourceAfterSketchMessage);
      expect(b.convertSketchRequests, isEmpty);
    });

    test('a Tick of picks that are all left out draws nothing, says why, and does not stop the next source', () async {
      final (c, b) = await adoptedController();
      c.stageConvertSketchEntity('src-1', 'gone');
      c.stageConvertSketchEntity('src-2', 'point');
      await c.confirmConvertSelection();
      expect(b.convertSketchRequests, hasLength(2));
      expect(c.errorMessage, isNotNull);
    });

    test('a line the server leaves out (square to the sketch) is nothing to use, and its words are shown', () async {
      final (c, _) = await adoptedController();
      expect(await c.ensureReferenceSketchEntity('src-1', 'gone'), isNull);
      expect(c.errorMessage, 'No such entity or point in the source sketch.');
    });

    testWidgets("Select: a tap on another sketch's point (2D and 3D), then Coincident, sends ids of this sketch", (tester) async {
      SharedPreferences.setMockInitialValues({});
      final (c, b) = await adoptedController(sources: {'flat-1', 'space-1'});
      c.exitToSelectMode();
      await tester.pumpWidget(MaterialApp(home: SketchScreen(controller: c)));
      for (var i = 0; i < 50 && find.byType(PartViewport).evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      // The server answers 404 to an id that is not in this sketch, so a tie has to name this sketch's reference.
      for (final (i, source) in const ['flat-1', 'space-1'].indexed) {
        final own = 'own-$i';
        b.points[own] = {'id': own, 'x': 1.0 + i, 'y': 2.0};
        c.points[own] = SketchPointView(id: own, x: 1.0 + i, y: 2.0);
        c.exitToSelectMode();
        c.selectEntity(SketchSelection(kind: SelectionKind.point, id: own));
        tester.widget<PartViewport>(find.byType(PartViewport)).onSelectionToggle!(
              SelectionEntityRef(kind: SelectionEntityKind.sketchPoint, sketchFeatureId: source, sketchEntityId: 'point'),
            );
        for (var pumps = 0; pumps < 5; pumps++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        final selected = c.selectionSet.map((s) => s.id).toList();
        expect(selected, hasLength(2));
        expect(selected.every(b.points.containsKey), isTrue);
        await c.addCoincidentConstraint();
        final sent = b.constraints.values.lastWhere((k) => k['type'] == 'coincident');
        expect([sent['point_a_id'], sent['point_b_id']], unorderedEquals(selected));
      }
      expect(b.convertSketchRequests.map((r) => r['source_sketch_feature_id']), ['flat-1', 'space-1']);
      // A dimension tool and a draw tool take the same reference through the tap's own path.
      c.enterDimensionMode();
      await tester.pump();
      tester.widget<PartViewport>(find.byType(PartViewport)).onSketchEntityTap!(
            const SelectionEntityRef(kind: SelectionEntityKind.sketchPoint, sketchFeatureId: 'flat-1', sketchEntityId: 'point'),
          );
      await tester.pump(const Duration(milliseconds: 100));
      expect(b.convertSketchRequests, hasLength(3));
      await tester.pumpWidget(const SizedBox());
    });

    test('the Tick converts a staged whole sketch through convertSketchEntities (entity_ids absent) and draws every shape', () async {
      final (c, b) = await adoptedController();
      c.stageConvertSketch('src-1');
      await c.confirmConvertSelection();

      expect(b.convertSketchRequests, hasLength(1));
      expect(b.convertSketchRequests.single['source_sketch_feature_id'], 'src-1');
      expect(b.convertSketchRequests.single.containsKey('entity_ids'), isFalse);
      expect(c.hasPendingConvertSelection, isFalse);
      expect(c.lines.values.where((l) => !l.construction), hasLength(1)); // the line (the axis lines of the two ellipses are construction)
      expect(c.arcs, hasLength(1));
      expect(c.circles, hasLength(1));
      expect(c.ellipses, hasLength(1));
      expect(c.ellipseArcs, hasLength(1));
      expect(c.splines, hasLength(1));
      // Every Point any new shape stands on is in the local picture (the answer carried only start / end / centre; the rest was read back).
      for (final id in [
        ...c.circles.values.single.cardinalPointIds,
        c.ellipses.values.single.majorPointNegId,
        c.ellipses.values.single.minorPointNegId,
        c.ellipseArcs.values.single.startPointId,
        ...c.splines.values.single.throughPointIds,
        ...c.splines.values.single.controlPointIds,
      ]) {
        expect(c.points.containsKey(id), isTrue, reason: id);
      }
      // The ellipses' axis Lines too, so the picture matches a reloaded sketch.
      expect(c.lines.containsKey(c.ellipses.values.single.majorAxisLineId), isTrue);
      expect(c.lines.containsKey(c.ellipseArcs.values.single.minorAxisLineId), isTrue);
    });

    test('staged entities of one source go in ONE call, in the order picked; a second source is a second call', () async {
      final (c, b) = await adoptedController();
      c.stageConvertSketchEntity('src-1', 'spline');
      c.stageConvertSketchEntity('src-2', 'circle');
      c.stageConvertSketchEntity('src-1', 'ellipse');
      await c.confirmConvertSelection();

      expect(b.convertSketchRequests.map((r) => '${r['source_sketch_feature_id']}: ${(r['entity_ids'] as List).join(', ')}'), [
        'src-1: spline, ellipse',
        'src-2: circle',
      ]);
      expect(c.splines, hasLength(1));
      expect(c.ellipses, hasLength(1));
      expect(c.circles, hasLength(1));
    });

    test('a lone Point, a line, an arc and the two ellipse shapes are each drawn into the local picture', () async {
      final (c, _) = await adoptedController();
      for (final kind in ['point', 'line', 'arc', 'ellipse_arc']) {
        c.stageConvertSketchEntity('src-1', kind);
      }
      await c.confirmConvertSelection();
      expect(c.arcs, hasLength(1));
      expect(c.ellipseArcs, hasLength(1));
      expect(c.lines.values.where((l) => !l.construction), hasLength(1));
      final arc = c.arcs.values.single;
      expect([arc.centerPointId, arc.startPointId, arc.endPointId].every(c.points.containsKey), isTrue);
      final ellipseArc = c.ellipseArcs.values.single;
      expect([ellipseArc.centerPointId, ellipseArc.majorPointId, ellipseArc.minorPointId, ellipseArc.endPointId].every(c.points.containsKey), isTrue);
    });

    test('what the backend skipped (Text, an id that is gone) is reported in one short message', () async {
      final (c, _) = await adoptedController();
      c.stageConvertSketchEntity('src-1', 'line');
      c.stageConvertSketchEntity('src-1', 'text');
      c.stageConvertSketchEntity('src-1', 'gone');
      await c.confirmConvertSelection();
      expect(c.lines.values.where((l) => !l.construction), hasLength(1));
      expect(c.errorMessage, contains('Text is not converted'));
      expect(c.errorMessage, contains('no longer in the source sketch'));
    });

    test('a refusal from the backend (a later sketch) draws nothing, says why and leaves no undo step', () async {
      final (c, b) = await adoptedController();
      b.convertSketchFailStatus = 422;
      c.stageConvertSketch('src-1');
      await c.confirmConvertSelection();
      expect(c.errorMessage, isNotNull);
      expect(c.lines, isEmpty);
      expect(c.canUndo, isFalse);
    });

    test('one Tick is ONE undo step that deletes every entity it made, then the Points that were new', () async {
      final (c, b) = await adoptedController();
      final before = serverCount(b);
      c.stageConvertSketch('src-1');
      await c.confirmConvertSelection();
      expect(serverCount(b), greaterThan(before + 10));
      b.requestLog.clear();

      await c.undo();

      expect(c.canUndo, isFalse); // one step took it all
      expect(serverCount(b), before);
      expect(c.lines, isEmpty);
      expect(c.arcs, isEmpty);
      expect(c.circles, isEmpty);
      expect(c.ellipses, isEmpty);
      expect(c.ellipseArcs, isEmpty);
      expect(c.splines, isEmpty);
      expect(c.points.keys, ['origin-99']);
      final deletes = b.requestLog.where((r) => r.startsWith('DELETE')).toList();
      final lastEntity = deletes.lastIndexWhere((r) => !r.contains('/points/'));
      final firstPoint = deletes.indexWhere((r) => r.contains('/points/'));
      expect(lastEntity, lessThan(firstPoint), reason: 'every entity before any Point: $deletes');
    });

    test('a Tick of body picks and a sketch together is still ONE undo step', () async {
      final (c, b) = await adoptedController();
      final before = serverCount(b);
      c.stageConvertVertex('body-1', 3);
      c.stageConvertEdge('body-1', 0);
      c.stageConvertSketchEntity('src-1', 'circle');
      c.stageConvertSketchEntity('src-1', 'spline');
      await c.confirmConvertSelection();
      expect(c.lines, hasLength(1));
      expect(c.circles, hasLength(1));

      await c.undo();

      expect(c.canUndo, isFalse);
      expect(serverCount(b), before);
      expect(c.lines, isEmpty);
      expect(c.circles, isEmpty);
      expect(c.splines, isEmpty);
      expect(c.points.keys, ['origin-99']);
    });

    test('an edge whose answer carries `more` (a closed free-form edge) draws every piece and ONE undo removes them all', () async {
      final (c, b) = await adoptedController();
      final before = serverCount(b);
      await c.pickConvertEntityEdge('body-1', 105);
      expect(c.splines, hasLength(2));
      expect(c.errorMessage, isNull);

      await c.undo();

      expect(c.splines, isEmpty);
      expect(c.canUndo, isFalse);
      expect(serverCount(b), before);
      expect(c.points.keys, ['origin-99']);
    });

    test('an angled edge answers with an ellipse, an elliptical arc or a spline: each is drawn (no reload) and undone in one step', () async {
      for (final (edge, check) in <(int, bool Function(SketchController))>[
        (102, (c) => c.ellipses.length == 1),
        (103, (c) => c.ellipseArcs.length == 1),
        (104, (c) => c.splines.length == 1),
        (106, (c) => c.ellipseArcs.length == 1 && c.splines.length == 1),
      ]) {
        final (c, b) = await adoptedController();
        final before = serverCount(b);
        b.requestLog.clear();
        await c.pickConvertEntityEdge('body-1', edge);
        expect(check(c), isTrue, reason: 'edge $edge');
        // Drawn from the answer plus one read of the Points (and axis Lines), not a reload of the whole sketch.
        expect(b.requestLog.where((r) => r.endsWith('/ellipses') || r.endsWith('/splines') || r.endsWith('/circles')), isEmpty, reason: 'edge $edge');
        await c.undo();
        expect(c.canUndo, isFalse, reason: 'edge $edge');
        expect(serverCount(b), before, reason: 'edge $edge');
        expect(c.points.keys, ['origin-99'], reason: 'edge $edge');
      }
    });

    test('a straight edge along the normal (one Point) is one undo step that deletes the Point', () async {
      final (c, b) = await adoptedController();
      await c.pickConvertEntityEdge('body-1', 101);
      expect(c.points.length, 2);
      await c.undo();
      expect(c.points.keys, ['origin-99']);
      expect(b.points.length, 1);
    });

    test('an implicit reference of an angled edge is flagged as a reference helper and leaves no undo entry', () async {
      final (c, _) = await adoptedController();
      final selection = await c.ensureReferenceEdge('body-1', 102);
      expect(selection?.kind, SelectionKind.ellipse);
      expect(c.isReferenceHelper(selection!.id), isTrue);
      expect(c.canUndo, isFalse);
    });

    test('a spline, ellipse or elliptical arc flagged as a reference helper stays marked when the sketch is read back', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      final ids = <String>[
        for (final kind in ['spline', 'ellipse', 'ellipse_arc'])
          ((freshBackend.convertShapeItem(kind, reference: true)[kind] as Map<String, dynamic>)['id'] as String),
      ];
      final c = SketchController(api: SketchApiClient(httpClient: MockClient((request) async => freshBackend.handle(request))));
      await c.adoptSketch('sketch-99', partId: 'part-1', sketchFeatureId: 'sketch-feat-1');
      for (final id in ids) {
        expect(c.isReferenceHelper(id), isTrue, reason: id);
      }
    });
  });

  group('pickBodyEdgeForOffset (on-device feedback: "in the offset tool, I should be able to select '
      'edges from other bodies to create sketch geometry offset from the body edges")', () {
    Future<(SketchController, _FakeBackend)> adoptedController() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99', partId: 'part-1', sketchFeatureId: 'sketch-feat-1');
      return (freshController, freshBackend);
    }

    test(
        'converts the Body edge, then accumulates it into the pick set (bug fix: "when I select the '
        'first edge, it sends me to the text box... then I can\'t add more lines or curves")', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterOffsetMode();

      await freshController.pickBodyEdgeForOffset('body-1', 0);

      expect(freshBackend.convertEdgeRequestCount, 1);
      expect(freshController.lines, hasLength(1));
      final line = freshController.lines.values.single;
      // On-device feedback ("when offsetting an edge, a line or curve is
      // created on the edge - these lines should be construction"):
      // unlike Convert Entities' own real, extrude-participating copy,
      // Offset's seed is only ever a reference to measure the offset
      // distance from.
      expect(line.construction, isTrue);
      // Not yet in offsetPreviewTargets - only Finish opens the value bar,
      // same as a Sketch-entity Line/Arc pick.
      expect(freshController.offsetPreviewTargets, isNull);
      expect(freshController.selectionSet, hasLength(1));
      expect(freshController.selectionSet.single.kind, SelectionKind.line);
      expect(freshController.selectionSet.single.id, line.id);

      // A second Body-edge tap keeps accumulating rather than jumping
      // straight to the value bar.
      await freshController.pickBodyEdgeForOffset('body-1', 1);
      expect(freshController.selectionSet, hasLength(2));

      freshController.finishOffsetChain();
      expect(freshController.offsetPreviewTargets, hasLength(2));
    });

    test('is a no-op without a documentPartId/sketchFeatureId (e.g. a bare, non-Part sketch)', () async {
      controller.enterOffsetMode();
      final lineCountBefore = controller.lines.length;

      await controller.pickBodyEdgeForOffset('body-1', 0);

      expect(controller.lines, hasLength(lineCountBefore));
      expect(controller.offsetPreviewTargets, isNull);
    });

    test(
        'bug fix ("when I offset a curved edge it creates a straight line"): a curved Body edge '
        'converts as a real Arc, with its own center Point, and accumulates as an Arc pick', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterOffsetMode();

      await freshController.pickBodyEdgeForOffset('body-1', 99); // 99 = this fake's "curved edge" sentinel

      expect(freshController.lines, isEmpty);
      expect(freshController.arcs, hasLength(1));
      final arc = freshController.arcs.values.single;
      // See the Line-pick test above for why Offset's own seed is
      // construction, unlike Convert Entities' real copy.
      expect(arc.construction, isTrue);
      expect(freshController.points.containsKey(arc.centerPointId), isTrue);
      expect(freshController.selectionSet, hasLength(1));
      expect(freshController.selectionSet.single.kind, SelectionKind.arc);
      expect(freshController.selectionSet.single.id, arc.id);

      final centerId = arc.centerPointId;
      final startId = arc.startPointId;
      final endId = arc.endPointId;

      await freshController.undo();

      expect(freshController.arcs.containsKey(arc.id), isFalse);
      expect(freshController.points.containsKey(centerId), isFalse);
      expect(freshController.points.containsKey(startId), isFalse);
      expect(freshController.points.containsKey(endId), isFalse);
      expect(freshBackend.requestLog.any((r) => r.contains('DELETE') && r.contains('/arcs/')), isTrue);
    });

    test(
        'bug fix ("offsetting the circular edge of a cylinder fails with a degenerate_edge error"): '
        'a full circular Body edge converts as a real Circle and goes straight to offsetPreviewTargets '
        '(bypassing the chain-pick set, same as a Sketch-entity Circle tap already does)', () async {
      final (freshController, freshBackend) = await adoptedController();
      freshController.enterOffsetMode();

      await freshController.pickBodyEdgeForOffset('body-1', 100); // 100 = this fake's "full circle" sentinel

      expect(freshController.lines, isEmpty);
      expect(freshController.arcs, isEmpty);
      expect(freshController.circles, hasLength(1));
      final circle = freshController.circles.values.single;
      // See the Line-pick test above for why Offset's own seed is
      // construction, unlike Convert Entities' real copy.
      expect(circle.construction, isTrue);
      expect(circle.cardinalPointIds, hasLength(4));
      for (final id in circle.cardinalPointIds) {
        expect(freshController.points.containsKey(id), isTrue);
      }
      // Unlike the Arc/Line cases above, a Circle pick never enters the
      // chain-accumulation selectionSet - it jumps straight to the value
      // bar as a standalone target, since offsetChain rejects Circles.
      expect(freshController.selectionSet, isEmpty);
      expect(freshController.offsetPreviewTargets, hasLength(1));
      expect(freshController.offsetPreviewTargets!.single.kind, SelectionKind.circle);
      expect(freshController.offsetPreviewTargets!.single.id, circle.id);

      final circleId = circle.id;
      final cardinalIds = List<String>.from(circle.cardinalPointIds);

      // Undo isn't reachable via the normal path here (offsetPreviewTargets
      // bypasses the ribbon), but the conversion itself still pushed a real
      // undo entry - confirm it cleans up the Circle and all 4 cardinal Points.
      await freshController.undo();

      expect(freshController.circles.containsKey(circleId), isFalse);
      for (final id in cardinalIds) {
        expect(freshController.points.containsKey(id), isFalse);
      }
      expect(freshBackend.requestLog.any((r) => r.contains('DELETE') && r.contains('/circles/')), isTrue);
    });
  });

  group('offsetLine/offsetCircle/offsetArc (P49, Sketcher-roadmap Phase 9 v1: Offset Entities)', () {
    Future<(SketchController, _FakeBackend)> adoptedControllerWithLine() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99');
      return (freshController, freshBackend);
    }

    test('offsetLine materializes a new, real, non-construction Line', () async {
      final (freshController, _) = await adoptedControllerWithLine();

      await freshController.offsetLine('line-a', 2.0);

      expect(freshController.lines, hasLength(2));
      final offsetLine = freshController.lines.values.firstWhere((l) => l.id != 'line-a');
      expect(offsetLine.construction, isFalse);
    });

    test('undo after offsetLine deletes the new Line and its new Points', () async {
      final (freshController, freshBackend) = await adoptedControllerWithLine();
      await freshController.offsetLine('line-a', 2.0);
      final offsetLine = freshController.lines.values.firstWhere((l) => l.id != 'line-a');
      final newLineId = offsetLine.id;
      final newStartId = offsetLine.startPointId;
      final newEndId = offsetLine.endPointId;

      await freshController.undo();

      expect(freshController.lines.containsKey(newLineId), isFalse);
      expect(freshController.points.containsKey(newStartId), isFalse);
      expect(freshController.points.containsKey(newEndId), isFalse);
      expect(freshBackend.lines.containsKey(newLineId), isFalse);
    });

    test('offsetting by a distance whose Points already exist reuses them, with no extra undo entry',
        () async {
      final (freshController, _) = await adoptedControllerWithLine();
      // First offset creates the shared 'offset-start-3.0'/'offset-end-3.0'
      // points (see the fake backend's own offset-line route above).
      await freshController.offsetLine('line-a', 3.0);
      final pointCountAfterFirst = freshController.points.length;

      // A second, independent offsetLine call landing on the exact same
      // derived points (the fake keys them by distance) - mirrors the real
      // backend's `add_or_reuse_point` reuse case.
      await freshController.offsetLine('line-a', 3.0);

      expect(freshController.points, hasLength(pointCountAfterFirst)); // no new Points
      expect(freshController.lines, hasLength(3)); // line-a + two offset Lines sharing Points
      // Undoing the second call should remove only its own Line - the
      // shared Points must survive, since the first call's Line still
      // references them.
      await freshController.undo();
      expect(freshController.points, hasLength(pointCountAfterFirst));
      expect(freshController.lines, hasLength(2));
    });

    test('offsetCircle materializes a new Circle sharing the original center Point', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 5.0, 'y': 0.0};
      freshBackend.circles['circle-a'] = {
        'id': 'circle-a',
        'center_point_id': 'point-a',
        'radius_point_id': 'point-b',
        'radius': 5.0,
        'construction': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99');

      await freshController.offsetCircle('circle-a', 2.0);

      expect(freshController.circles, hasLength(2));
      final offsetCircle = freshController.circles.values.firstWhere((c) => c.id != 'circle-a');
      expect(offsetCircle.centerPointId, 'point-a'); // same center - concentric
      expect(offsetCircle.construction, isFalse);
    });

    test('undo after offsetCircle deletes the new Circle and its new radius Point, keeping the shared center',
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 5.0, 'y': 0.0};
      freshBackend.circles['circle-a'] = {
        'id': 'circle-a',
        'center_point_id': 'point-a',
        'radius_point_id': 'point-b',
        'radius': 5.0,
        'construction': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99');
      await freshController.offsetCircle('circle-a', 2.0);
      final offsetCircle = freshController.circles.values.firstWhere((c) => c.id != 'circle-a');
      final newCircleId = offsetCircle.id;
      final newRadiusPointId = offsetCircle.radiusPointId;

      await freshController.undo();

      expect(freshController.circles.containsKey(newCircleId), isFalse);
      expect(freshController.points.containsKey(newRadiusPointId), isFalse);
      expect(freshController.points.containsKey('point-a'), isTrue); // shared center survives
    });

    test('offsetArc materializes a new Arc sharing the original center Point', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 5.0, 'y': 0.0};
      freshBackend.points['point-c'] = {'id': 'point-c', 'x': 0.0, 'y': 5.0};
      freshBackend.arcs['arc-a'] = {
        'id': 'arc-a',
        'center_point_id': 'point-a',
        'start_point_id': 'point-b',
        'end_point_id': 'point-c',
        'radius': 5.0,
        'construction': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99');

      await freshController.offsetArc('arc-a', 2.0);

      expect(freshController.arcs, hasLength(2));
      final offsetArc = freshController.arcs.values.firstWhere((a) => a.id != 'arc-a');
      expect(offsetArc.centerPointId, 'point-a');
      expect(offsetArc.construction, isFalse);
    });

    test('undo after offsetArc deletes the new Arc and both its new start/end Points', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-99', 'origin-99');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 5.0, 'y': 0.0};
      freshBackend.points['point-c'] = {'id': 'point-c', 'x': 0.0, 'y': 5.0};
      freshBackend.arcs['arc-a'] = {
        'id': 'arc-a',
        'center_point_id': 'point-a',
        'start_point_id': 'point-b',
        'end_point_id': 'point-c',
        'radius': 5.0,
        'construction': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-99');
      await freshController.offsetArc('arc-a', 2.0);
      final offsetArc = freshController.arcs.values.firstWhere((a) => a.id != 'arc-a');
      final newArcId = offsetArc.id;
      final newStartId = offsetArc.startPointId;
      final newEndId = offsetArc.endPointId;

      await freshController.undo();

      expect(freshController.arcs.containsKey(newArcId), isFalse);
      expect(freshController.points.containsKey(newStartId), isFalse);
      expect(freshController.points.containsKey(newEndId), isFalse);
    });

    test('offsetLine is a no-op while busy or without an adopted Sketch', () async {
      final freshController = SketchController(api: SketchApiClient(httpClient: MockClient((_) async => http.Response('', 404))));

      await freshController.offsetLine('line-a', 2.0);

      expect(freshController.lines, isEmpty);
    });
  });

  test('adoptSketch loads an existing Sketch\'s Points, Lines, and Circles, not just its origin', () async {
    final freshBackend = _FakeBackend();
    freshBackend.seedSketch('sketch-100', 'origin-100');
    freshBackend.points['point-a'] = {'id': 'point-a', 'x': 3.0, 'y': 4.0};
    freshBackend.points['point-b'] = {'id': 'point-b', 'x': 6.0, 'y': 4.0};
    freshBackend.lines['line-a'] = {
      'id': 'line-a',
      'start_point_id': 'point-a',
      'end_point_id': 'point-b',
      'length': 3.0,
      'construction': false,
    };
    freshBackend.circles['circle-a'] = {
      'id': 'circle-a',
      'center_point_id': 'point-a',
      'radius_point_id': 'point-b',
      'radius': 5.0,
      'construction': false,
    };
    final mockClient = MockClient((request) async => freshBackend.handle(request));
    final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));

    await freshController.adoptSketch('sketch-100');

    expect(freshController.points.keys, containsAll(['origin-100', 'point-a', 'point-b']));
    expect(freshController.lines.keys, contains('line-a'));
    expect(freshController.lines['line-a']!.startPointId, 'point-a');
    expect(freshController.lines['line-a']!.endPointId, 'point-b');
    expect(freshController.circles.keys, contains('circle-a'));
    expect(freshController.circles['circle-a']!.centerPointId, 'point-a');
    expect(freshController.circles['circle-a']!.radiusPointId, 'point-b');
    expect(freshController.errorMessage, isNull);
  });

  test(
      'feedback round: isCardinalAxisConstraint identifies a circle\'s cardinal-point '
      'axis constraint and excludes its own radius constraint', () async {
    final freshBackend = _FakeBackend();
    freshBackend.seedSketch('sketch-101', 'origin-101');
    freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
    freshBackend.points['point-b'] = {'id': 'point-b', 'x': 5.0, 'y': 0.0};
    freshBackend.points['point-north'] = {'id': 'point-north', 'x': 0.0, 'y': 5.0};
    freshBackend.circles['circle-a'] = {
      'id': 'circle-a',
      'center_point_id': 'point-a',
      'radius_point_id': 'point-b',
      'radius': 5.0,
      'construction': false,
      'cardinal_point_ids': ['point-north', 'point-east', 'point-south', 'point-west'],
    };
    freshBackend.constraints['radius-constraint'] = {
      'id': 'radius-constraint',
      'point_a_id': 'point-a',
      'point_b_id': 'point-b',
      'distance': 5.0,
    };
    freshBackend.constraints['cardinal-constraint'] = {
      'id': 'cardinal-constraint',
      'point_a_id': 'point-a',
      'point_b_id': 'point-north',
      'distance': 0.0,
    };
    final mockClient = MockClient((request) async => freshBackend.handle(request));
    final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));

    await freshController.adoptSketch('sketch-101');

    final radiusConstraint =
        freshController.constraints['radius-constraint']! as DistanceConstraintDto;
    final cardinalConstraint =
        freshController.constraints['cardinal-constraint']! as DistanceConstraintDto;
    expect(freshController.isCardinalAxisConstraint(radiusConstraint), isFalse);
    expect(freshController.isCardinalAxisConstraint(cardinalConstraint), isTrue);
  });

  // --- Stage 13 item 4: FAB categories --------------------------------------

  test('the FAB menu opens to categories, expands into Sketch Entities, and can go back', () {
    expect(controller.fabMenu, FabMenuState.closed);

    controller.openFabMenu();
    expect(controller.fabMenu, FabMenuState.categories);

    controller.showSketchEntitiesCategory();
    expect(controller.fabMenu, FabMenuState.sketchEntities);

    controller.backToFabCategories();
    expect(controller.fabMenu, FabMenuState.categories);

    controller.closeFabMenu();
    expect(controller.fabMenu, FabMenuState.closed);
  });

  test('selectDrawTool enters draw mode, sets the active tool, and closes the FAB', () {
    controller.openFabMenu();
    controller.showSketchEntitiesCategory();

    controller.selectDrawTool(SketchTool.circle);

    expect(controller.mode, SketchMode.draw);
    expect(controller.activeTool, SketchTool.circle);
    expect(controller.fabMenu, FabMenuState.closed);
  });

  test('enterDimensionMode enters dimension mode, closes the FAB, and updates the mode label', () {
    controller.openFabMenu();

    controller.enterDimensionMode();

    expect(controller.mode, SketchMode.dimension);
    expect(controller.fabMenu, FabMenuState.closed);
    expect(controller.modeLabel, 'Dimension');
  });

  test('exitToSelectMode returns to select mode and discards any dimension pick', () async {
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0.1, 0.1); // picks the origin point - no ghost yet

    controller.exitToSelectMode();

    expect(controller.mode, SketchMode.select);
    expect(controller.dimensionSelection, isEmpty);
    expect(controller.ghosts, isEmpty);
  });

  // --- Stage 13 item 6: Vertical/Horizontal constraint UX -------------------

  test('availableConstraintOptions offers wired Vertical/Horizontal for a single selected line', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    controller.finishChain();
    controller.exitToSelectMode();

    // Away from the line's midpoint (2.5, 2.5) - a tap there now snaps to/
    // materializes the midpoint Point instead of selecting the Line itself.
    await controller.handleCanvasTap(4, 4);

    final options = controller.availableConstraintOptions;
    expect(
      options.map((o) => o.type),
      containsAll([ConstraintOptionType.vertical, ConstraintOptionType.horizontal]),
    );
    expect(options.every((o) => o.wired), isTrue);
  });

  test('availableConstraintOptions is empty for a single selected point', () async {
    await controller.handleCanvasTap(0, 0); // selects the origin point

    expect(controller.availableConstraintOptions, isEmpty);
  });

  test('applyConstraintOption(vertical) creates a VerticalConstraint and re-solves', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(4, 4); // away from the line's midpoint

    await controller.applyConstraintOption(ConstraintOptionType.vertical);

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<VerticalConstraintDto>(), isNotEmpty);
  });

  test('applyConstraintOption(horizontal) creates a HorizontalConstraint and re-solves', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(4, 4); // away from the line's midpoint

    await controller.applyConstraintOption(ConstraintOptionType.horizontal);

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), isNotEmpty);
  });

  // --- Phase 6.1: auto-constrain on placement when snapped -------------------

  test('placing a near-horizontal line auto-adds a HorizontalConstraint on tap', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0.3); // within the snap threshold

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), isNotEmpty);
  });

  test('placing a near-vertical line auto-adds a VerticalConstraint on tap', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0.3, 10); // within the snap threshold

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<VerticalConstraintDto>(), isNotEmpty);
  });

  test('placing a line well off-axis does not auto-add a Horizontal/Vertical constraint', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(4, 5);

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), isEmpty);
    expect(controller.constraints.values.whereType<VerticalConstraintDto>(), isEmpty);
  });

  test('closing a chain loop back onto its start adds Horizontal when the closing edge is exactly axis-aligned, and only to '
      'the closing edge', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // chain start: the origin
    await controller.handleCanvasTap(5, 3); // edge1: ~31 degrees, no snap
    await controller.handleCanvasTap(8, 0); // edge2: 45 degrees, no snap
    // Close the loop: the closing edge runs from (8, 0) straight back to the
    // origin (0, 0) - exactly horizontal, so the loop closes with a Horizontal
    // (the marker the user sees while aiming); the other two edges get nothing.
    controller.cursorX = 0;
    controller.cursorY = 0;
    await controller.handleCanvasTap(0, 0);

    expect(controller.errorMessage, isNull);
    expect(controller.chainInProgress, isFalse);
    final closingLine = controller.lines.values.last;
    final horizontals = controller.constraints.values.whereType<HorizontalConstraintDto>().toList();
    expect(horizontals, hasLength(1));
    expect(horizontals.single.lineId, closingLine.id);
    expect(controller.constraints.values.whereType<VerticalConstraintDto>(), isEmpty);
  });

  group('line end snapping (zoom-scaled point snap, end resolved where the ghost shows it)', () {
    Future<void> drawThreeSidesOfRectangle() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(12, 2);
      await controller.handleCanvasTap(12, 12);
      await controller.handleCanvasTap(2, 12);
    }

    test('a cursor within the zoom-scaled radius of the first point closes the loop onto it', () async {
      await drawThreeSidesOfRectangle();
      controller.reportPixelsPerUnit(20); // 14 px = 0.7 units
      final firstPointId = controller.lines.values.first.startPointId;
      final pointsBefore = controller.points.length;

      controller.cursorX = 2;
      controller.cursorY = 2.5; // 0.5 off the first point: outside the old flat 0.2
      expect(controller.isHoveringChainStart, isTrue);
      expect(controller.snapCandidatePointId, firstPointId);
      await controller.handleCanvasTap(2, 2.5);

      expect(controller.errorMessage, isNull);
      expect(controller.lines.values.last.endPointId, firstPointId);
      expect(controller.points.length, pointsBefore);
      expect(controller.chainInProgress, isFalse);
      // The closing edge is vertical: the Vertical the marker showed is added.
      expect(controller.constraints.values.whereType<VerticalConstraintDto>(), hasLength(2)); // the right side and the closing edge
    });

    test('an H snap that lands the ghost end on the first point closes the loop although the raw cursor is outside the radius',
        () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(30, 10);
      await controller.handleCanvasTap(30, 2);
      controller.reportPixelsPerUnit(20);
      final firstPointId = controller.lines.values.first.startPointId;
      final pointsBefore = controller.points.length;

      // 1.5 above the first point (outside 0.7), but the edge from (30, 2) is 3 degrees off horizontal: the H snap puts the end on it.
      controller.cursorX = 2;
      controller.cursorY = 3.5;
      expect(controller.isHoveringChainStart, isTrue);
      final ghost = controller.activeDrawGhost as LineGhost;
      expect(ghost.endX, 2);
      expect(ghost.endY, 2);
      expect(controller.activeLineInference?.kind, LineInferenceKind.horizontal);
      await controller.handleCanvasTap(2, 3.5);

      expect(controller.errorMessage, isNull);
      expect(controller.lines.values.last.endPointId, firstPointId);
      expect(controller.points.length, pointsBefore);
      expect(controller.chainInProgress, isFalse);
      expect(controller.constraints.values.whereType<HorizontalConstraintDto>().single.lineId, controller.lines.values.last.id);
    });

    test('a free end is created at the snapped position, not the raw cursor', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(10, 2.3); // 1.6 degrees off horizontal: H snap

      final end = controller.points[controller.lines.values.single.endPointId]!;
      expect(end.x, 10);
      expect(end.y, 2);
      expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), hasLength(1));
    });

    test('zoomed in, the radius shrinks: a cursor 0.1 from the first point no longer closes the loop', () async {
      await drawThreeSidesOfRectangle();
      controller.reportPixelsPerUnit(400); // 14 px = 0.035 units
      final pointsBefore = controller.points.length;

      controller.cursorX = 2;
      controller.cursorY = 2.1;
      expect(controller.isHoveringChainStart, isFalse);
      await controller.handleCanvasTap(2, 2.1);

      expect(controller.chainInProgress, isTrue);
      expect(controller.points.length, pointsBefore + 1);
    });

    test('Orbit View reports its zoom with the cursor, which sets the radius', () async {
      await drawThreeSidesOfRectangle();

      controller.moveCursorToSketchPoint(2, 2.5, pixelsPerUnit: 20);
      expect(controller.isHoveringChainStart, isTrue);
      controller.moveCursorToSketchPoint(2, 2.5, pixelsPerUnit: 400);
      expect(controller.isHoveringChainStart, isFalse);
    });

    test('without any reported zoom the flat snapRadius applies', () async {
      await drawThreeSidesOfRectangle();

      controller.cursorX = 2;
      controller.cursorY = 2.5;
      expect(controller.isHoveringChainStart, isFalse);
      controller.cursorY = 2.1;
      expect(controller.isHoveringChainStart, isTrue);
    });
  });

  group('alignment guides (snapping aid only, no constraint)', () {
    Future<void> placePoints(List<(double, double)> at) async {
      controller.selectDrawTool(SketchTool.point);
      for (final (x, y) in at) {
        await controller.handleCanvasTap(x, y);
      }
    }

    test('a Point-tool cursor within tolerance of another point\'s x is moved onto it and the point is created there, with no constraint',
        () async {
      await placePoints([(10, 3)]);
      controller.reportPixelsPerUnit(20); // 7 px = 0.35 units
      final constraintsBefore = controller.constraints.length;

      controller.moveCursorToSketchPoint(10.3, 7);
      final guides = controller.activeAlignmentGuides;
      expect(guides, hasLength(1));
      expect((guides.single.fromX, guides.single.fromY), (10.0, 3.0));
      expect((guides.single.toX, guides.single.toY), (10.0, 7.0));

      await controller.handleCanvasTap(10.3, 7);
      final placed = controller.points.values.last;
      expect((placed.x, placed.y), (10.0, 7.0));
      expect(controller.constraints.length, constraintsBefore);
    });

    test('both axes can align at once, from two different points', () async {
      await placePoints([(10, 3), (-6, 20)]);
      controller.reportPixelsPerUnit(20);

      controller.moveCursorToSketchPoint(10.2, 20.2);
      expect(controller.activeAlignmentGuides, hasLength(2));
      await controller.handleCanvasTap(10.2, 20.2);
      final placed = controller.points.values.last;
      expect((placed.x, placed.y), (10.0, 20.0));
    });

    test('outside the tolerance, or with inference suppressed, there is no guide', () async {
      await placePoints([(10, 3)]);
      controller.reportPixelsPerUnit(20);

      controller.moveCursorToSketchPoint(10.5, 7); // 0.5 > 0.35
      expect(controller.activeAlignmentGuides, isEmpty);
      controller.moveCursorToSketchPoint(10.3, 7);
      expect(controller.activeAlignmentGuides, hasLength(1));
      controller.toggleInferenceSuppressed();
      expect(controller.activeAlignmentGuides, isEmpty);
    });

    test('a point snap outranks alignment: near the point itself there is no guide', () async {
      await placePoints([(10, 3)]);
      controller.reportPixelsPerUnit(20);

      controller.moveCursorToSketchPoint(10.2, 3.2);
      expect(controller.activeAlignmentGuides, isEmpty);
    });

    test('a Line with its own H snap also lines its end up with another point\'s x, and adds only the Horizontal', () async {
      await placePoints([(20, 9)]);
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(2, 2);
      controller.reportPixelsPerUnit(20);
      final constraintsBefore = controller.constraints.length;

      controller.moveCursorToSketchPoint(20.2, 2.3); // 0.9 degrees off horizontal
      expect(controller.activeLineInference?.kind, LineInferenceKind.horizontal);
      expect(controller.activeAlignmentGuides, hasLength(1));
      final ghost = controller.activeDrawGhost as LineGhost;
      expect((ghost.endX, ghost.endY), (20.0, 2.0));

      await controller.handleCanvasTap(20.2, 2.3);
      final end = controller.points[controller.lines.values.single.endPointId]!;
      expect((end.x, end.y), (20.0, 2.0));
      expect(controller.constraints.length, constraintsBefore + 1);
      expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), hasLength(1));
    });

    test('alignment outranks parallel/perpendicular: an aligned cursor reports no parallel candidate', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 5.773502691896258);
      controller.finishChain();
      await controller.handleCanvasTap(20, 0);
      controller.reportPixelsPerUnit(20);

      // Same direction as the first line, and level with its end point (y = 5.77...).
      controller.moveCursorToSketchPoint(30, 5.773502691896258);
      expect(controller.activeLineInference, isNull);
      expect(controller.activeAlignmentGuides, isNotEmpty);
    });

    test('Rectangle: both corners line up, the ghost shows the aligned corner, and no constraint is added', () async {
      await placePoints([(10, 3), (-6, 20)]);
      controller.reportPixelsPerUnit(20);
      controller.selectDrawTool(SketchTool.rectangle);
      await controller.handleCanvasTap(0, 8);
      final constraintsBefore = controller.constraints.length;

      controller.moveCursorToSketchPoint(10.2, 20.2);
      expect(controller.activeAlignmentGuides, hasLength(2));
      final ghost = controller.activeDrawGhost as RectGhost;
      expect((ghost.corner2.$1, ghost.corner2.$2), (10.0, 20.0));
      expect(controller.cursorX, 10.2, reason: 'the raw cursor is left alone');

      await controller.handleCanvasTap(10.2, 20.2);
      expect(controller.points.values.any((p) => p.x == 10 && p.y == 20), isTrue);
      // The rectangle's own structural constraints aside, alignment adds none.
      expect(controller.constraints.values.whereType<CoincidentConstraintDto>(), isEmpty);
      expect(controller.constraints.length, greaterThanOrEqualTo(constraintsBefore));
    });

    test('Circle: the centre aligns, the radius tap does not', () async {
      await placePoints([(10, 3)]);
      controller.reportPixelsPerUnit(20);
      controller.selectDrawTool(SketchTool.circle);

      controller.moveCursorToSketchPoint(10.2, 15);
      expect(controller.activeAlignmentGuides, hasLength(1));
      await controller.handleCanvasTap(10.2, 15);
      final center = controller.points[controller.points.keys.last]!;
      expect((center.x, center.y), (10.0, 15.0));

      controller.moveCursorToSketchPoint(10.2, 40); // radius tap, level in x with the point at (10, 3)
      expect(controller.activeAlignmentGuides, isEmpty);
    });

    test('alignmentGuideDashes cuts a guide into dashes that stay on it', () {
      final dashes = alignmentGuideDashes(const AlignmentGuide(0, 0, 10, 0), 10); // 6 px = 0.6 units on, 0.4 off
      expect(dashes, hasLength(10));
      expect(dashes.first, [(0.0, 0.0), (0.6, 0.0)]);
      expect(dashes.last.last.$1, closeTo(9.6, 1e-9)); // the last dash starts at 9.0 and stops short of the end
      for (final dash in dashes) {
        expect(dash.every((p) => p.$2 == 0), isTrue);
      }
    });
  });

  // --- Stage 13 item 5: Dimension mode + ghost dimensions -------------------

  test('tapping a line in dimension mode shows a single length ghost', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();

    await controller.handleCanvasTap(8, 0.1); // away from the line's midpoint (5, 0)

    expect(controller.ghosts.length, 1);
    expect(controller.ghosts.first.kind, GhostKind.length);
  });

  test('confirmGhostValue on a fresh line-length ghost creates a DistanceConstraint and clears ghosts', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1); // away from the line's midpoint (5, 0)
    controller.tapGhost('length');
    expect(controller.activeGhostKey, 'length');

    await controller.confirmGhostValue('length', 25.0);

    expect(controller.errorMessage, isNull);
    expect(controller.ghosts, isEmpty);
    expect(controller.activeGhostKey, isNull);
    expect(
      controller.constraints.values
          .whereType<DistanceConstraintDto>()
          .any((c) => c.distance == 25.0),
      isTrue,
    );
  });

  test('cancelGhostEdit clears the active ghost without dismissing the ghosts themselves', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1); // away from the line's midpoint (5, 0)
    controller.tapGhost('length');

    controller.cancelGhostEdit();

    expect(controller.activeGhostKey, isNull);
    expect(controller.ghosts, isNotEmpty);
  });

  test('tapping two distinct points in dimension mode offers V, H, and linear (aligned) in the drawer, previewing one', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();

    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);

    expect(controller.pendingDimensionOptions.map((g) => g.key).toSet(), {'v', 'h', 'linear'});
    expect(controller.ghosts, hasLength(1));
  });

  test('confirming a vertical/horizontal/linear ghost creates a DistanceConstraint with the '
      'matching orientation (Prompt B item B3)', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);

    await controller.confirmGhostValue('v', 4.0);

    final created = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    expect(created.orientation, 'vertical');
  });

  test('confirming a horizontal ghost sends orientation "horizontal"', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);

    await controller.confirmGhostValue('h', 3.0);

    final created = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    expect(created.orientation, 'horizontal');
  });

  test('confirming a linear ghost sends orientation "linear" (the default)', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);

    await controller.confirmGhostValue('linear', 5.0);

    final created = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    expect(created.orientation, 'linear');
  });

  test('bug-fix round: re-confirming a different orientation for the same point pair replaces '
      'the existing DistanceConstraint instead of just patching its value in place', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    await controller.confirmGhostValue('linear', 5.0);
    final firstId = controller.constraints.values.whereType<DistanceConstraintDto>().single.id;

    // Re-pick the same two points and confirm a *different* orientation.
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    await controller.confirmGhostValue('h', 3.0);

    final distanceConstraints = controller.constraints.values.whereType<DistanceConstraintDto>();
    expect(distanceConstraints.length, 1); // the old linear one was deleted, not left in place
    final replaced = distanceConstraints.single;
    expect(replaced.id, isNot(firstId));
    expect(replaced.orientation, 'horizontal');
    expect(replaced.distance, 3.0);
  });

  test(
      'on-device feedback: adding a horizontal dimension between two points that already have a '
      'vertical one leaves the vertical one in place instead of deleting it - vertical and '
      'horizontal are complementary, not conflicting, unlike linear-vs-specific', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    await controller.confirmGhostValue('v', 4.0);
    final verticalId = controller.constraints.values.whereType<DistanceConstraintDto>().single.id;

    // Re-pick the same two points and confirm the complementary orientation.
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    await controller.confirmGhostValue('h', 3.0);

    final distanceConstraints = controller.constraints.values.whereType<DistanceConstraintDto>();
    expect(distanceConstraints.length, 2); // both coexist - not over-writing each other
    final vertical = distanceConstraints.firstWhere((c) => c.id == verticalId);
    expect(vertical.orientation, 'vertical');
    expect(vertical.distance, 4.0);
    final horizontal = distanceConstraints.firstWhere((c) => c.id != verticalId);
    expect(horizontal.orientation, 'horizontal');
    expect(horizontal.distance, 3.0);
  });

  test(
      'bug-fix: a confirmed horizontal DistanceConstraint renders/hit-tests at its '
      'orientation-aware anchor, not the plain diagonal linear-dimension layout '
      '(this is what made a horizontal dimension look like it "became linear" on-device)',
      () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    await controller.confirmGhostValue('h', 3.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // Points at screen (400, 300) and (460, 220). A horizontal dimension's
    // anchor sits at their midpoint-x, offset down to the lower of the two
    // - not the diagonal parallel-offset midpoint a linear dimension uses.
    const horizontalAnchor = Offset(430, 318);
    expect(dimensionLabelAt(controller, transform, horizontalAnchor, 5), constraintId);

    // The old (pre-fix) diagonal-layout anchor no longer matches, since the
    // dimension is no longer rendered there.
    const oldDiagonalLayoutAnchor = Offset(444.4, 270.8);
    expect(dimensionLabelAt(controller, transform, oldDiagonalLayoutAnchor, 5), isNull);
  });

  test(
      'bug-fix: a confirmed vertical DistanceConstraint renders/hit-tests at its '
      'orientation-aware anchor, not the plain diagonal linear-dimension layout', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(3, 4);
    await controller.confirmGhostValue('v', 4.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // A vertical dimension's anchor sits at their midpoint-y, offset right
    // to whichever Point is further right on screen.
    const verticalAnchor = Offset(478, 260);
    expect(dimensionLabelAt(controller, transform, verticalAnchor, 5), constraintId);

    const oldDiagonalLayoutAnchor = Offset(444.4, 270.8);
    expect(dimensionLabelAt(controller, transform, oldDiagonalLayoutAnchor, 5), isNull);
  });

  test(
      'tapping a circle in dimension mode shows radius and diameter ghosts; '
      'confirming diameter halves the stored distance', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // radius point -> radius 10
    controller.enterDimensionMode();

    // On the boundary but off every cardinal axis - every Circle gets all
    // four North/East/South/West Points (see Sketch._add_cardinal_points),
    // so a diagonal spot is the only genuinely empty-space point on it.
    await controller.handleCanvasTap(10 * math.cos(math.pi / 4), 10 * math.sin(math.pi / 4));

    expect(controller.pendingDimensionOptions.map((g) => g.key).toSet(), {'radius', 'diameter'});
    expect(controller.pendingDimensionKey, 'diameter'); // a circle's default

    await controller.confirmGhostValue('diameter', 40.0);

    expect(controller.errorMessage, isNull);
    final distanceConstraints = controller.constraints.values.whereType<DistanceConstraintDto>();
    expect(distanceConstraints.single.distance, 20.0); // halved from the 40.0 diameter entered
  });

  test(
      'on-device feedback: confirming a diameter ghost marks the resulting dimension to display as '
      'a diameter; confirming a radius ghost marks it to display as a radius', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0); // center
    await controller.handleCanvasTap(10, 0); // radius point -> radius 10
    controller.enterDimensionMode();
    // Off every cardinal axis - see Sketch._add_cardinal_points.
    await controller.handleCanvasTap(10 * math.cos(math.pi / 4), 10 * math.sin(math.pi / 4));

    await controller.confirmGhostValue('diameter', 40.0);

    final constraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    expect(controller.showsDiameterFor(constraint.id), isTrue);

    // Re-picking the same circle and confirming the radius ghost this time
    // must flip the same (now-existing) constraint's display mode back.
    controller.enterDimensionMode();
    await controller.handleCanvasTap(10 * math.cos(math.pi / 4), 10 * math.sin(math.pi / 4));
    await controller.confirmGhostValue('radius', 20.0);

    expect(controller.showsDiameterFor(constraint.id), isFalse);
  });

  test(
      'on-device feedback: circleForDistanceConstraint identifies a circle radius/diameter dimension '
      'and returns null for an ordinary two-point dimension', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(10, 0);
    await controller.confirmGhostValue('radius', 10.0);
    final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;

    expect(controller.circleForDistanceConstraint(radiusConstraint), isNotNull);

    // A DistanceConstraintDto whose point pair doesn't match any Circle's
    // own (centerPointId, radiusPointId) order - even reusing the same two
    // point ids, just swapped - must not be treated as a radius/diameter
    // dimension.
    final notACircleConstraint = DistanceConstraintDto(
      id: 'fake-constraint',
      pointAId: radiusConstraint.pointBId,
      pointBId: radiusConstraint.pointAId,
      distance: 5.0,
    );
    expect(controller.circleForDistanceConstraint(notACircleConstraint), isNull);
  });

  test(
      'task #94 follow-up: polygonForDistanceConstraint identifies a confirmed Polygon circumradius '
      'as a radial dimension, not a generic two-point one (bug fix: it used to fall through to an '
      'internal center-to-vertex linear dimension, easy to miss as "the shape\'s size is now locked")',
      () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(6);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.exitToSelectMode();

    final radiusConstraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    // Still provisional - not yet a radial dimension either, same as an
    // unconfirmed Circle/Arc radius (isRadiusDistanceConstraint doesn't
    // itself gate on provisional, but nothing renders a provisional
    // DistanceConstraint at all - see _paintDimensionOverlays' own
    // `if (c.provisional) break;`).
    expect(controller.polygonForDistanceConstraint(radiusConstraint), isNotNull);
    expect(controller.isRadiusDistanceConstraint(radiusConstraint), isTrue);

    controller.selectConstraint(radiusConstraint.id);
    await controller.updateSelectedConstraintValue(10);
    final confirmed = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    expect(controller.isRadiusDistanceConstraint(confirmed), isTrue);
  });

  test(
      'on-device feedback: a regular Polygon\'s own auto-created angle ties between consecutive '
      'radial construction Lines are implicit structure, hidden while the shape is whole - only a '
      'genuinely unrelated Angle constraint between two ordinary Lines counts as a real dimension',
      () async {
    controller.selectDrawTool(SketchTool.polygon);
    controller.setPolygonSides(5);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.exitToSelectMode();

    // Bug fix (Polygon redesign - see app.sketch.models.Polygon's own
    // docstring): the auto-created AngleConstraint now ties consecutive
    // radial construction Lines (centre to each vertex), not consecutive
    // edges - there is no longer an EqualLengthConstraint at all (equal
    // edge length follows automatically from equal radii + equal central
    // angles, rather than being separately asserted).
    final polygonAngle = controller.constraints.values.whereType<AngleConstraintDto>().first;
    final polygon = controller.polygons.values.single;
    expect(polygon.radialLineIds, containsAll([polygonAngle.line1Id, polygonAngle.line2Id]));
    expect(controller.isImplicitPolygonEdgeTie(polygonAngle.line1Id, polygonAngle.line2Id), isTrue);
    // The same hiding logic also still recognizes a pair of the Polygon's
    // own edges (not just radial Lines) as implicit, for whichever future
    // constraint might tie two of them together directly.
    expect(controller.isImplicitPolygonEdgeTie(polygon.lineIds[0], polygon.lineIds[1]), isTrue);
    // An edge and a radial Line are never paired by the same Constraint -
    // not implicit either way.
    expect(controller.isImplicitPolygonEdgeTie(polygon.lineIds[0], polygon.radialLineIds[0]), isFalse);

    // Two ordinary Lines, nothing to do with the Polygon - an Angle
    // constraint between them is a real, user-facing dimension.
    final linesBefore = controller.lines.keys.toSet();
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(50, 50);
    await controller.handleCanvasTap(60, 55);
    controller.finishChain();
    await controller.handleCanvasTap(50, 60);
    await controller.handleCanvasTap(60, 65);
    controller.finishChain();
    final unrelatedLineIds =
        controller.lines.keys.where((id) => !linesBefore.contains(id)).toList();
    expect(unrelatedLineIds, hasLength(2));
    expect(
      controller.isImplicitPolygonEdgeTie(unrelatedLineIds[0], unrelatedLineIds[1]),
      isFalse,
    );
  });

  test(
      'on-device feedback ("the perpendicular constraint on the major and minor axes in an ellipse '
      'is implicit of the form of an ellipse so it shouldn\'t be visible"): an Ellipse\'s own '
      'auto-created PerpendicularConstraint between its major/minor axis Lines is hidden from '
      'constraintOverlayItems, but a genuinely unrelated Perpendicular constraint between two '
      'ordinary Lines still shows', () async {
    controller.selectDrawTool(SketchTool.ellipse);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(5, 4);

    final ellipsePerp = controller.constraints.values.whereType<PerpendicularConstraintDto>().single;
    expect(controller.isImplicitEllipseAxisPerpendicular(ellipsePerp.line1Id, ellipsePerp.line2Id), isTrue);
    expect(
      controller.constraintOverlayItems().whereType<ConstraintLabelItem>().where((i) => i.text == '⟂'),
      isEmpty,
    );

    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(50, 50);
    await controller.handleCanvasTap(60, 50);
    controller.finishChain();
    await controller.handleCanvasTap(50, 60);
    await controller.handleCanvasTap(50, 70);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(58, 50.1); // first unrelated Line, away from its own midpoint (55, 50)
    await controller.handleCanvasTap(50.1, 68); // second unrelated Line, away from its own midpoint (50, 65)
    await controller.addPerpendicularConstraint();
    final realPerp = controller.constraints.values.whereType<PerpendicularConstraintDto>().last;
    expect(controller.isImplicitEllipseAxisPerpendicular(realPerp.line1Id, realPerp.line2Id), isFalse);
    expect(
      controller.constraintOverlayItems().whereType<ConstraintLabelItem>().where((i) => i.text == '⟂'),
      isNotEmpty,
    );
  });

  test('on-device feedback: toggleRadiusDiameterDisplay flips the display mode and notifies listeners', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(10, 0);
    await controller.confirmGhostValue('radius', 10.0);
    final constraint = controller.constraints.values.whereType<DistanceConstraintDto>().single;
    expect(controller.showsDiameterFor(constraint.id), isFalse);

    var notified = false;
    controller.addListener(() => notified = true);
    controller.toggleRadiusDiameterDisplay(constraint.id);

    expect(controller.showsDiameterFor(constraint.id), isTrue);
    expect(notified, isTrue);

    controller.toggleRadiusDiameterDisplay(constraint.id);
    expect(controller.showsDiameterFor(constraint.id), isFalse);
  });

  test(
      'dimensionLabelAt finds a radius dimension label at its radial base anchor - rim point plus '
      '24px along the centre-to-rim direction, not the generic two-point diagonal midpoint', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0); // centre
    // The second tap only ever measures a distance (radius 10) - the radius
    // point it creates is always the north cardinal point, i.e. rim
    // direction is always +Y, regardless of where this tap lands.
    await controller.handleCanvasTap(10, 0);
    controller.enterDimensionMode();
    await controller.handleCanvasTap(10, 0); // on the boundary, not on a real Point
    await controller.confirmGhostValue('radius', 10.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // centre (0,0) -> screen (400,300); rim (0,10) -> screen (400,100);
    // direction = -Y on screen (+Y in sketch space), so the base anchor is
    // 24px further along it: (400, 300 - (200 + 24)) = (400, 76).
    const radialAnchor = Offset(400, 76);

    expect(dimensionLabelAt(controller, transform, radialAnchor, 5), constraintId);
  });

  test('tapping empty canvas with nothing picked in dimension mode exits to select mode', () async {
    controller.enterDimensionMode();

    await controller.handleCanvasTap(50, 50);

    expect(controller.mode, SketchMode.select);
  });

  test('tapping empty canvas after a pick in dimension mode drops the previewed dimension (part A); cancelling clears the '
      'pick but stays in dimension mode', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1); // away from the line's midpoint (5, 0)
    expect(controller.ghosts, isNotEmpty);

    await controller.handleCanvasTap(50, 50);
    expect(controller.activeGhostKey, 'length'); // dropped, its value editor is open

    expect(controller.cancelDimensionStep(), isTrue); // the editor goes back to the preview
    expect(controller.cancelDimensionStep(), isTrue); // the preview goes back to picking

    expect(controller.mode, SketchMode.dimension);
    expect(controller.ghosts, isEmpty);
  });

  // --- New work package item 1: Point tool ----------------------------------

  test('the point tool places a single Point and self-terminates (no chain)', () async {
    controller.selectDrawTool(SketchTool.point);

    await controller.handleCanvasTap(3, 4);

    expect(controller.points.length, 2); // origin + the new point
    expect(controller.points.values.any((p) => p.x == 3 && p.y == 4), isTrue);
    expect(controller.chainInProgress, isFalse);
    expect(controller.circleInProgress, isFalse);
    expect(controller.errorMessage, isNull);
  });

  test('Prompt B item B4: placing a point on top of an existing Point creates a distinct Point '
      'auto-linked by a CoincidentConstraint, not a silent reuse', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(3, 4);
    final firstId = controller.points.values.last.id;
    expect(controller.points.length, 2);

    await controller.handleCanvasTap(3.1, 4.1); // within snapRadius of the point just placed

    // 3: origin + the first Point + a genuinely new, distinct second Point.
    expect(controller.points.length, 3);
    final secondId = controller.points.values.last.id;
    expect(secondId, isNot(firstId));
    final created = controller.constraints.values.whereType<CoincidentConstraintDto>().single;
    expect({created.pointAId, created.pointBId}, {firstId, secondId});
    expect(controller.autoCoincidentIndicatorPointId, secondId);
  });

  test('placing a point well outside the snap threshold of any existing Point creates no '
      'CoincidentConstraint', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(3, 4);

    await controller.handleCanvasTap(30, 40); // far outside snapRadius

    expect(controller.points.length, 3);
    expect(controller.constraints.values.whereType<CoincidentConstraintDto>(), isEmpty);
    expect(controller.autoCoincidentIndicatorPointId, isNull);
  });

  test('undo after an auto-coincident point placement removes the CoincidentConstraint, then '
      'the Point, in two steps', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(3, 4);
    await controller.handleCanvasTap(3.1, 4.1);
    expect(controller.constraints.values.whereType<CoincidentConstraintDto>().length, 1);
    final placedCount = controller.points.length;

    await controller.undo();

    expect(controller.constraints.values.whereType<CoincidentConstraintDto>(), isEmpty);
    expect(controller.points.length, placedCount); // the Point itself is still there

    await controller.undo();

    expect(controller.points.length, placedCount - 1); // now the Point is gone too
  });

  test('the auto-coincident indicator clears on the next canvas tap', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(3, 4);
    await controller.handleCanvasTap(3.1, 4.1);
    expect(controller.autoCoincidentIndicatorPointId, isNotNull);

    await controller.handleCanvasTap(50, 50);

    expect(controller.autoCoincidentIndicatorPointId, isNull);
  });

  // --- New work package item 5: line-midpoint snapping ----------------------

  test('a draw-mode tap near a Line\'s midpoint reuses the materialized midpoint Point', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();

    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(5.1, 0.1); // within snapRadius of the line's midpoint (5, 0)

    // Bug fix (on-device feedback: "no entity should be able to use the
    // origin point as one of its points"): the Line's own start Point is
    // now a new Point coincident with the origin, not the origin's own id
    // directly - origin + line's own start Point + line's end Point +
    // midpoint, no extra.
    expect(controller.points.length, 4);
  });

  group('midpoint-method Line tool ties its midpoint to what the first tap snapped to', () {
    Iterable<AtMidpointConstraintDto> atMidpoints() => controller.constraints.values.whereType<AtMidpointConstraintDto>();

    test('a first tap on the origin adds an at_midpoint constraint on a Point coincident with it', () async {
      controller.selectDrawTool(SketchTool.line);
      controller.setLineConstructionMethod(LineConstructionMethod.midpoint);
      await controller.handleCanvasTap(0, 0); // the line's centre, on the origin
      await controller.handleCanvasTap(10, 0); // one end

      expect(controller.errorMessage, isNull);
      final line = controller.lines.values.firstWhere((l) => !l.construction);
      final constraint = atMidpoints().single;
      expect(constraint.lineId, line.id);
      // Never the origin itself, but a Point at the same place.
      expect(constraint.pointId, isNot(controller.originPointId));
      expect(controller.points[constraint.pointId]!.x, closeTo(0, 1e-9));
      expect(controller.points[constraint.pointId]!.y, closeTo(0, 1e-9));
      // The mirrored end sits opposite the tapped one.
      final ends = [controller.points[line.startPointId]!, controller.points[line.endPointId]!];
      expect(ends.map((p) => p.x).reduce((a, b) => a + b), closeTo(0, 1e-9));
    });

    test('a first tap on an existing Point snaps the centre onto it and constrains that Point', () async {
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(30, 10);
      final anchor = controller.points.values.firstWhere((p) => p.x == 30 && p.y == 10);

      controller.selectDrawTool(SketchTool.line);
      controller.setLineConstructionMethod(LineConstructionMethod.midpoint);
      await controller.handleCanvasTap(30.05, 10.05); // within snapRadius of the Point
      expect(controller.midpointAnchorX, 30);
      expect(controller.midpointAnchorY, 10);
      await controller.handleCanvasTap(40, 10);

      expect(atMidpoints().single.pointId, anchor.id);
    });

    test('a first tap on another Line\'s midpoint materializes it and constrains the new line to it', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(30, 0);
      controller.finishChain();
      final existing = controller.lines.values.firstWhere((l) => !l.construction);

      controller.setLineConstructionMethod(LineConstructionMethod.midpoint);
      await controller.handleCanvasTap(25.05, 0.05); // that line's midpoint (25, 0)
      expect(controller.midpointAnchorX, closeTo(25, 1e-9));
      await controller.handleCanvasTap(25, 10); // the new line runs vertically through it

      final constraints = atMidpoints().toList();
      expect(constraints, hasLength(2), reason: 'one tying the midpoint Point to the old line, one to the new');
      final materialized = constraints.firstWhere((c) => c.lineId == existing.id).pointId;
      expect(constraints.firstWhere((c) => c.lineId != existing.id).pointId, materialized);
    });
  });

  // --- New work package items 3 & 4: constraint selection/delete/edit -------

  test('selectConstraint selects a Constraint by id and opens the ribbon', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(4, 4); // selects the line, away from its midpoint
    await controller.applyConstraintOption(ConstraintOptionType.vertical);
    // Bug fix: the Line's own start Point at (0, 0) also creates a
    // CoincidentConstraint tying it to the origin (see
    // SketchController._pointIdAt's own doc comment), so `constraints.keys`
    // now has 2 entries - filter to the actual Vertical one.
    final constraintId = controller.constraints.entries.firstWhere((e) => e.value is VerticalConstraintDto).key;

    controller.selectConstraint(constraintId);

    expect(controller.selectionSet.length, 1);
    expect(controller.selectionSet.first.kind, SelectionKind.constraint);
    expect(controller.selectionSet.first.id, constraintId);
  });

  // On-device feedback ("when a constraint is selected the entity it's
  // driving should change colour"): sketch_canvas.dart's `isSelected` and
  // sketch_screen.dart's `_embeddedSelectedEntities` both expand a selected
  // Constraint into the Line/Point ids it references via this method, to
  // highlight them - exercised directly here since neither the CustomPainter
  // nor the embedded 3D view is unit-testable at this level.
  test('entitiesReferencedByConstraint returns the Line/Point ids a Vertical constraint '
      'references', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    controller.finishChain();
    final line = controller.lines.values.single;
    controller.exitToSelectMode();
    await controller.handleCanvasTap(4, 4);
    await controller.applyConstraintOption(ConstraintOptionType.vertical);
    final constraintId = controller.constraints.entries.firstWhere((e) => e.value is VerticalConstraintDto).key;

    final refs = controller.entitiesReferencedByConstraint(constraintId);

    expect(refs.lineIds, {line.id});
    expect(refs.pointIds, {line.startPointId, line.endPointId});
  });

  test('entitiesReferencedByConstraint returns an empty result for an unknown constraint id', () async {
    final refs = controller.entitiesReferencedByConstraint('does-not-exist');

    expect(refs.lineIds, isEmpty);
    expect(refs.pointIds, isEmpty);
  });

  test('deleteSelected removes a selected Constraint and re-solves', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(4, 4);
    await controller.applyConstraintOption(ConstraintOptionType.vertical);
    final constraintId = controller.constraints.entries.firstWhere((e) => e.value is VerticalConstraintDto).key;
    controller.selectConstraint(constraintId);

    await controller.deleteSelected();

    // Bug fix: the origin-coincidence CoincidentConstraint (see
    // SketchController._pointIdAt's own doc comment) is untouched by
    // deleting the unrelated Vertical constraint, so this is no longer
    // empty - it's down to just that one.
    expect(controller.constraints.values, [isA<CoincidentConstraintDto>()]);
    expect(controller.selectionSet, isEmpty);
    expect(controller.errorMessage, isNull);
  });

  test('selectedConstraintValue/selectedConstraintHasValue are null/false for a Vertical constraint', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 5);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(4, 4);
    await controller.applyConstraintOption(ConstraintOptionType.vertical);
    controller.selectConstraint(
      controller.constraints.entries.firstWhere((e) => e.value is VerticalConstraintDto).key,
    );

    expect(controller.selectedConstraintValue, isNull);
    expect(controller.selectedConstraintHasValue, isFalse);
    expect(controller.selectedConstraintIsAngle, isFalse);
  });

  test(
      'selectedConstraintValue exposes a Distance constraint\'s value, and '
      'updateSelectedConstraintValue PATCHes it then deselects', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    // Phase 6.1: off-axis (not (10, 0)) so placement doesn't auto-add a
    // HorizontalConstraint, which would make `constraints.keys.single`
    // below see two Constraints instead of just the confirmed length one.
    await controller.handleCanvasTap(10, 3);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 2.4); // on the line, away from its midpoint
    await controller.confirmGhostValue('length', 25.0);
    controller.exitToSelectMode();
    // Bug fix: the Line's own start Point at (0, 0) also creates a
    // CoincidentConstraint tying it to the origin (see
    // SketchController._pointIdAt's own doc comment) - filter to the
    // actual Distance one.
    final constraintId = controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;
    controller.selectConstraint(constraintId);

    expect(controller.selectedConstraintValue, 25.0);
    expect(controller.selectedConstraintHasValue, isTrue);
    expect(controller.selectedConstraintIsAngle, isFalse);

    await controller.updateSelectedConstraintValue(50.0);

    expect(controller.errorMessage, isNull);
    expect(controller.constraints[constraintId], isA<DistanceConstraintDto>());
    expect((controller.constraints[constraintId] as DistanceConstraintDto).distance, 50.0);
    expect(controller.selectionSet, isEmpty);
  });

  test(
      'bug fix (on-device feedback: "before this work any dimension could be edited... this has '
      'been lost on certain dimension types"): selectedConstraintValue exposes an Angle '
      'constraint\'s value, and updateSelectedConstraintValue PATCHes it', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 10);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(0.1, 8);
    await controller.confirmGhostValue('angle', 90.0);
    controller.exitToSelectMode();
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is AngleConstraintDto).key;
    controller.selectConstraint(constraintId);

    expect(controller.selectedConstraintValue, 90.0);
    expect(controller.selectedConstraintHasValue, isTrue);
    expect(controller.selectedConstraintIsAngle, isTrue);

    await controller.updateSelectedConstraintValue(60.0);

    expect(controller.errorMessage, isNull);
    expect((controller.constraints[constraintId] as AngleConstraintDto).angleDegrees, 60.0);
    expect(controller.selectionSet, isEmpty);
  });

  test(
      'bug fix (on-device feedback: "this has been lost on certain dimension types"): '
      'selectedConstraintValue exposes a LineDistance constraint\'s value (this getter never '
      'covered it, a pre-existing gap now closed)', () {
    controller.points['p2'] = const SketchPointView(id: 'p2', x: 0, y: 3);
    controller.points['p3'] = const SketchPointView(id: 'p3', x: 5, y: 3);
    controller.lines['l1'] = const SketchLineView(id: 'l1', startPointId: 'p2', endPointId: 'p3');
    controller.constraints['c0'] =
        const LineDistanceConstraintDto(id: 'c0', line1Id: 'l0', line2Id: 'l1', distance: 3.0);
    controller.selectConstraint('c0');

    expect(controller.selectedConstraintValue, 3.0);
    expect(controller.selectedConstraintHasValue, isTrue);
    expect(controller.selectedConstraintIsAngle, isFalse);
  });

  test(
      'bug fix (on-device feedback: "this has been lost on certain dimension types"): '
      'selectedConstraintValue exposes a PointLineDistance constraint\'s value (this getter never '
      'covered it, and the backend 422d any attempt to PATCH it - both gaps now closed)', () {
    controller.points['pt'] = const SketchPointView(id: 'pt', x: 2, y: 3);
    controller.constraints['c0'] =
        const PointLineDistanceConstraintDto(id: 'c0', pointId: 'pt', lineId: 'l0', distance: 3.0);
    controller.selectConstraint('c0');

    expect(controller.selectedConstraintValue, 3.0);
    expect(controller.selectedConstraintHasValue, isTrue);
    expect(controller.selectedConstraintIsAngle, isFalse);
  });

  test(
      'updateSelectedConstraintValue re-solves and refreshes isUnderConstrained (bug fix: this '
      'used to leave dof stale until some later, unrelated mutation forced a fresh solve)',
      () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 3);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 2.4);
    await controller.confirmGhostValue('length', 25.0);
    controller.exitToSelectMode();
    // Bug fix: the Line's own start Point at (0, 0) also creates a
    // CoincidentConstraint tying it to the origin (see
    // SketchController._pointIdAt's own doc comment) - filter to the
    // actual Distance one.
    final constraintId = controller.constraints.entries.firstWhere((e) => e.value is DistanceConstraintDto).key;
    controller.selectConstraint(constraintId);

    backend.dof = 3; // would surface in isUnderConstrained only if a fresh solve ran
    await controller.updateSelectedConstraintValue(50.0);

    expect(controller.errorMessage, isNull);
    expect(controller.isUnderConstrained, isTrue);
  });

  test(
      'setLineLength re-solves when patching an already-confirmed length, not just on first '
      'confirm (bug fix: the existing-constraint branch used to skip the solve entirely)',
      () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 3);
    controller.finishChain();
    controller.exitToSelectMode();
    final line = controller.lines.values.single;

    await controller.setLineLength(line.id, 25.0); // first confirm - creates the constraint
    expect(controller.errorMessage, isNull);

    backend.dof = 4; // would surface in isUnderConstrained only if a fresh solve ran
    await controller.setLineLength(line.id, 30.0); // second confirm - existing-constraint branch

    expect(controller.errorMessage, isNull);
    expect(controller.isUnderConstrained, isTrue);
  });

  test(
      'confirmGhostValue re-solves when re-confirming an existing point-based dimension, not '
      'just on first confirm (bug fix: the existing-constraint branch used to skip the solve, '
      'unlike the angle/lineDistance branches which already solved unconditionally)', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 3);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 2.4);
    await controller.confirmGhostValue('length', 25.0); // first confirm - creates it

    await controller.handleCanvasTap(8, 2.4); // re-pick the same Line
    backend.dof = 5; // would surface in isUnderConstrained only if a fresh solve ran
    await controller.confirmGhostValue('length', 30.0); // re-confirm - existing-constraint branch

    expect(controller.errorMessage, isNull);
    expect(controller.isUnderConstrained, isTrue);
  });

  // --- New work package item 6: line-pair ghosts (lineDistance/angle) -------

  test('two parallel Lines selected in dimension mode show a lineDistance ghost', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();

    await controller.handleCanvasTap(8, 0.1); // first line, away from its midpoint
    await controller.handleCanvasTap(8, 5.1); // second line, away from its midpoint

    expect(controller.ghosts.map((g) => g.key).toSet(), {'lineDistance'});
    expect(controller.ghosts.single.kind, GhostKind.lineDistance);
    expect(controller.currentGhostValue(controller.ghosts.single), closeTo(5.0, 1e-9));
  });

  test(
      'confirming a lineDistance ghost creates a LineDistanceConstraint between the two '
      'Lines directly, with no new Points (Stage 16 item 9)', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    final pointCountBefore = backend.points.length;

    await controller.confirmGhostValue('lineDistance', 7.0);

    expect(controller.errorMessage, isNull);
    expect(controller.ghosts, isEmpty);
    expect(backend.points.length, pointCountBefore); // no midpoint Point materialized
    final lineDistanceConstraints = controller.constraints.values.whereType<LineDistanceConstraintDto>();
    expect(lineDistanceConstraints.single.distance, 7.0);
  });

  test(
      'confirming an existing lineDistance ghost a second time PATCHes the existing '
      'LineDistanceConstraint instead of creating a second one', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 7.0);

    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 9.0);

    expect(controller.errorMessage, isNull);
    final lineDistanceConstraints = controller.constraints.values.whereType<LineDistanceConstraintDto>();
    expect(lineDistanceConstraints.length, 1);
    expect(lineDistanceConstraints.single.distance, 9.0);
  });

  test(
      'confirming a fresh lineDistance ghost also creates a real ParallelConstraint locking the '
      'two Lines parallel, when doing so solves cleanly (on-device feedback: "a dimension between '
      'two parallel lines should be line to line - their parallelism should be part of the '
      'dimension")', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);

    await controller.confirmGhostValue('lineDistance', 7.0);

    expect(controller.errorMessage, isNull);
    final lineDistance = controller.constraints.values.whereType<LineDistanceConstraintDto>().single;
    final parallel = controller.constraints.values.whereType<ParallelConstraintDto>().single;
    expect({parallel.line1Id, parallel.line2Id}, {lineDistance.line1Id, lineDistance.line2Id});
  });

  test(
      'the ParallelConstraint implied by a lineDistance ghost does not render its own ∥ badge '
      '(on-device feedback: "their parallelism should be included in this dimension but not '
      'explicitly shown to the user") - only the ConstraintLineDistanceDimensionItem itself '
      'shows, same as before this Parallel existed', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 7.0);

    final items = controller.constraintOverlayItems();

    expect(items.whereType<ConstraintLineDistanceDimensionItem>(), hasLength(1));
    expect(items.whereType<ConstraintLabelItem>().where((i) => i.text == '∥'), isEmpty);
  });

  test(
      'a ParallelConstraint that is NOT paired with a LineDistanceConstraint between the same '
      'two Lines still renders its own ∥ badge - isImplicitLineDistanceParallel only suppresses '
      'the specific pairing this dimension kind creates, not every Parallel', () {
    controller.points['p0'] = const SketchPointView(id: 'p0', x: 0, y: 0);
    controller.points['p1'] = const SketchPointView(id: 'p1', x: 5, y: 0);
    controller.lines['l0'] = const SketchLineView(id: 'l0', startPointId: 'p0', endPointId: 'p1');
    controller.points['p2'] = const SketchPointView(id: 'p2', x: 0, y: 3);
    controller.points['p3'] = const SketchPointView(id: 'p3', x: 5, y: 3);
    controller.lines['l1'] = const SketchLineView(id: 'l1', startPointId: 'p2', endPointId: 'p3');
    controller.constraints['c0'] = const ParallelConstraintDto(id: 'c0', line1Id: 'l0', line2Id: 'l1');

    final items = controller.constraintOverlayItems();

    expect(items.whereType<ConstraintLabelItem>().where((i) => i.text == '∥'), hasLength(1));
  });

  test(
      'computeDeleteCascade for a directly-selected lineDistance dimension also pulls in its own '
      'implied ParallelConstraint (on-device feedback: "confirm that the parallel constraint is '
      'linked to the line distance dimension so that deleting the dimension also deletes the '
      'parallel constraint. otherwise, an unwanted constraint could be left behind and '
      'invisible") - that Parallel is never independently selectable (its badge is suppressed, '
      'see isImplicitLineDistanceParallel), so nothing else could ever delete it on its own', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 7.0);
    final lineDistance = controller.constraints.values.whereType<LineDistanceConstraintDto>().single;
    final parallel = controller.constraints.values.whereType<ParallelConstraintDto>().single;

    final cascade = controller
        .computeDeleteCascade([SketchSelection(kind: SelectionKind.constraint, id: lineDistance.id)]);

    expect(cascade.constraints, {lineDistance.id, parallel.id});
  });

  test(
      'deleting a lineDistance dimension removes its implied ParallelConstraint too, and undo '
      'restores both together as a single step', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 7.0);
    final lineDistance = controller.constraints.values.whereType<LineDistanceConstraintDto>().single;
    controller.exitToSelectMode();
    controller.selectConstraint(lineDistance.id);

    await controller.deleteSelected();

    expect(controller.constraints.values.whereType<LineDistanceConstraintDto>(), isEmpty);
    expect(controller.constraints.values.whereType<ParallelConstraintDto>(), isEmpty);

    await controller.undo();

    expect(controller.constraints.values.whereType<LineDistanceConstraintDto>(), hasLength(1));
    expect(controller.constraints.values.whereType<ParallelConstraintDto>(), hasLength(1));
  });

  test(
      'confirming a fresh lineDistance ghost rolls the auxiliary ParallelConstraint back (keeping '
      'only the LineDistanceConstraint) when adding it would be redundant and fails to converge - '
      'on-device feedback: "adding a dimension between two parallel edges of a rectangle makes it '
      'over constrained... it looks like a clash between the horizontal (or vertical) constraints '
      'attached to the lines which indirectly causes them to be parallel"', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);

    // Simulates the two Lines already being forced parallel some other way
    // (e.g. a rectangle's own opposite Horizontal-constrained sides) - the
    // fake backend can't run a real solve, so this stands in for "adding
    // the trial Parallel constraint made the system fail to converge".
    backend.convergeFirst = 1;

    await controller.confirmGhostValue('lineDistance', 7.0);

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<LineDistanceConstraintDto>(), hasLength(1));
    expect(controller.constraints.values.whereType<ParallelConstraintDto>(), isEmpty);
  });

  test(
      'confirming an existing lineDistance ghost a second time does not create a second '
      'ParallelConstraint - the implied parallelism only needs asserting once, on first creation',
      () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 7.0);

    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 9.0);

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<ParallelConstraintDto>().length, 1);
  });

  test(
      'undo after confirming a fresh lineDistance ghost removes the ParallelConstraint first, '
      'then the LineDistanceConstraint, in two steps - mirrors the auto-coincident Point/'
      'CoincidentConstraint two-step undo pattern elsewhere in this file', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 7.0);
    expect(controller.constraints.values.whereType<LineDistanceConstraintDto>(), isNotEmpty);
    expect(controller.constraints.values.whereType<ParallelConstraintDto>(), isNotEmpty);

    await controller.undo();

    expect(controller.constraints.values.whereType<ParallelConstraintDto>(), isEmpty);
    expect(controller.constraints.values.whereType<LineDistanceConstraintDto>(), isNotEmpty);

    await controller.undo();

    expect(controller.constraints.values.whereType<LineDistanceConstraintDto>(), isEmpty);
  });

  test(
      'dimensioning a Slot\'s two parallel straight sides shows a lineDistance ghost, not a '
      'mismatched point-to-point one (on-device feedback: "I experienced an issue adding a '
      'dimension between the two parallel lines in a slot. it offered dimensions between the '
      'midpoint of one line and the end point of another" - _resolveSelectableAt resolves each '
      'tap independently: a tap near a Line\'s middle materializes its midpoint into a real '
      'Point, a tap nearer a Line\'s own end (here, shared with the adjacent Arc) resolves to '
      'that endpoint Point directly - both come back as SelectionKind.point, so the dispatch '
      'used to fall through to an ordinary point distance instead of the correct parallel-Line '
      'one)', () async {
    controller.selectDrawTool(SketchTool.slot);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(10, 5); // radius 5
    controller.exitToSelectMode();
    // line1 runs b=(0,-5) -> c=(20,-5); line2 runs d=(20,5) -> a=(0,5) - see
    // _slotCorners' own doc comment for this exact pairing.
    final line1 = controller.lines.values.firstWhere(
      (line) => !line.construction && controller.points[line.startPointId]!.y < 0,
    );
    final line2 = controller.lines.values.firstWhere(
      (line) => !line.construction && controller.points[line.startPointId]!.y > 0,
    );
    controller.enterDimensionMode();

    await controller.handleCanvasTap(10, -5); // line1's exact midpoint - materializes a Point
    // line2's own start Point (shared with an Arc) - a real endpoint, not a midpoint.
    final line2Start = controller.points[line2.startPointId]!;
    await controller.handleCanvasTap(line2Start.x, line2Start.y);

    expect(controller.ghosts.map((g) => g.key).toSet(), {'lineDistance'});
    final ghost = controller.ghosts.single;
    expect(ghost.kind, GhostKind.lineDistance);
    expect({ghost.lineAId, ghost.lineBId}, {line1.id, line2.id});
    expect(controller.currentGhostValue(ghost), closeTo(10.0, 1e-9));
  });

  group('Slot construction points (arc apex + centreline midpoint), hover/select-only visible '
      '(on-device feedback: "some points need to be available and visible for the user to use to '
      'constrain: mid point of slot, midpoints of slot radii... These should respect hover '
      'highlight and be visible when selected but should remain unseen otherwise")', () {
    test('hoveredLineMidpoint reveals an intact Slot\'s Arc apex when the cursor is near it, and '
        'stays null when it is not', () async {
      controller.selectDrawTool(SketchTool.slot);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(10, 5); // radius 5
      controller.exitToSelectMode();

      // arc1's apex is directly opposite the two straight sides, on the
      // extended centreline: centre1 - radius along the c1->c2 direction.
      controller.cursorX = -5;
      controller.cursorY = 0;
      expect(controller.hoveredLineMidpoint, isNotNull);
      expect(controller.hoveredLineMidpoint!.$1, closeTo(-5, 1e-9));
      expect(controller.hoveredLineMidpoint!.$2, closeTo(0, 1e-9));

      controller.cursorX = 100;
      controller.cursorY = 100;
      expect(controller.hoveredLineMidpoint, isNull);
    });

    test('tapping near an intact Slot\'s Arc apex in dimension mode materializes a real Point '
        'there, usable like any other dimension pick', () async {
      controller.selectDrawTool(SketchTool.slot);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(10, 5); // radius 5
      controller.exitToSelectMode();
      final pointCountBefore = controller.points.length;
      controller.enterDimensionMode();

      await controller.handleCanvasTap(-5, 0); // arc1's apex
      await controller.handleCanvasTap(25, 0); // arc2's apex

      expect(controller.points.length, pointCountBefore + 2);
      expect(controller.pendingDimensionOptions.map((g) => g.key).toSet(), {'v', 'h', 'linear'});
      final linearGhost = controller.pendingDimensionOptions.firstWhere((g) => g.key == 'linear');
      expect(controller.currentGhostValue(linearGhost), closeTo(30.0, 1e-6));
    });

    test('deleting one of a Slot\'s own straight Lines collapses just the Slot bookkeeping record '
        '(see computeDeleteCascade\'s own Slot block) - it no longer cascades the rest of the Slot\'s '
        'own geometry away with it, only leaving no Arc-apex snap target behind since the Slot is no '
        'longer intact', () async {
      controller.selectDrawTool(SketchTool.slot);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(20, 0);
      await controller.handleCanvasTap(10, 5); // radius 5
      controller.exitToSelectMode();
      final slot = controller.slots.values.single;
      final arc1 = controller.arcs.values.first;
      final line1 = controller.lines.values.firstWhere(
        (line) => !line.construction && (line.startPointId == arc1.endPointId || line.endPointId == arc1.endPointId),
      );
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: line1.id));
      await controller.deleteSelected();

      expect(controller.slots, isEmpty);
      expect(controller.errorMessage, isNull);
      expect(controller.lines.containsKey(line1.id), isFalse);
      // The rest of the Slot's own geometry survives - only the wrapper
      // record and the one directly-deleted Line are gone.
      expect(controller.arcs.containsKey(slot.arc1Id), isTrue);
      expect(controller.arcs.containsKey(slot.arc2Id), isTrue);
      expect(controller.lines.containsKey(slot.centerlineId), isTrue);
      final survivingSideId = slot.line1Id == line1.id ? slot.line2Id : slot.line1Id;
      expect(controller.lines.containsKey(survivingSideId), isTrue);
      controller.cursorX = -5;
      controller.cursorY = 0;
      expect(controller.hoveredLineMidpoint, isNull);
    });
  });

  group('Circle/Polygon centre hover-reveal with a 3-second delayed hide (on-device feedback: '
      '"when I hover over any part of a polygon or circle the midpoint should show as a centre '
      'mark and it should hide 3 seconds after the cursor is no longer hovering over part of that '
      'shape. This allows the user to see it, select it without it being otherwise distracting")', () {
    test('hovering a Circle\'s curve reveals its centre Point', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 0);
      controller.exitToSelectMode();
      final circle = controller.circles.values.single;
      expect(controller.revealedShapeCenterPointId, isNull);

      // On the circle's own curve, off every cardinal axis (see
      // Sketch._add_cardinal_points) - a cardinal Point itself would hover
      // as a Point, not the circle's edge.
      controller.moveCursorToSketchPoint(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));

      expect(controller.revealedShapeCenterPointId, circle.centerPointId);
    });

    test('hovering a Polygon\'s own edge reveals its centre Point', () async {
      controller.selectDrawTool(SketchTool.polygon);
      controller.setPolygonSides(6);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.exitToSelectMode();
      final polygon = controller.polygons.values.single;
      final line = controller.lines[polygon.lineIds.first]!;
      final start = controller.points[line.startPointId]!;
      final end = controller.points[line.endPointId]!;

      controller.moveCursorToSketchPoint((start.x + end.x) / 2, (start.y + end.y) / 2);

      expect(controller.revealedShapeCenterPointId, polygon.centerPointId);
    });

    test('hovering something unrelated never reveals a centre', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 0);
      controller.exitToSelectMode();

      controller.moveCursorToSketchPoint(100, 100);

      expect(controller.revealedShapeCenterPointId, isNull);
    });

    test('moving off the shape does not hide the centre immediately, hides it only after 3 '
        'seconds, and a re-hover before then cancels the pending hide', () {
      fakeAsync((async) {
        controller
          ..selectDrawTool(SketchTool.circle)
          ..handleCanvasTap(0, 0);
        async.flushMicrotasks();
        controller.handleCanvasTap(5, 0);
        async.flushMicrotasks();
        controller.exitToSelectMode();
        final circle = controller.circles.values.single;

        // Off every cardinal axis (see Sketch._add_cardinal_points) - a
        // cardinal Point itself would hover as a Point, not the curve.
        controller.moveCursorToSketchPoint(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));
        expect(controller.revealedShapeCenterPointId, circle.centerPointId);

        controller.moveCursorToSketchPoint(100, 100); // off the shape
        expect(controller.revealedShapeCenterPointId, circle.centerPointId,
            reason: 'must not hide the instant the cursor leaves');

        async.elapse(const Duration(seconds: 2));
        expect(controller.revealedShapeCenterPointId, circle.centerPointId, reason: 'not 3 seconds yet');

        controller.moveCursorToSketchPoint(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4)); // back on the circle before the hide fires
        async.elapse(const Duration(seconds: 2)); // 4s total since first leaving, but re-hovered at 2s
        expect(controller.revealedShapeCenterPointId, circle.centerPointId,
            reason: 'a re-hover before the hide fires must cancel it, not just delay it');

        controller.moveCursorToSketchPoint(100, 100);
        async.elapse(const Duration(seconds: 3, milliseconds: 1));
        expect(controller.revealedShapeCenterPointId, isNull);
      });
    });
  });

  test(
      'dimensionLabelAt finds a LineDistanceConstraint label at its default anchor, and '
      'follows it after a drag (Stage 16 item 9\'s leader-line fix)', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.1);
    await controller.confirmGhostValue('lineDistance', 7.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is LineDistanceConstraintDto).key;

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // Default anchor for this LineDistanceConstraint's label, per
    // _paintLineDistanceDimension's own layout: each Line's screen-space
    // midpoint, each nudged 18px along the perpendicular normal, averaged -
    // mirrors the point-pair DistanceConstraint test above, just anchored on
    // Line midpoints instead of Points.
    const defaultAnchor = Offset(518, 250);

    expect(dimensionLabelAt(controller, transform, defaultAnchor, 5), constraintId);

    // The label moved 30px right (along line 1) and 10px up (towards line 2): the sketch point under screen (548, 240).
    controller.beginLabelDrag(constraintId);
    await controller.updateGrabbedPosition(7.4, 3.0);
    controller.endLabelDrag();

    expect(dimensionLabelAt(controller, transform, defaultAnchor, 5), isNull);
    expect(dimensionLabelAt(controller, transform, const Offset(548, 240), 5), constraintId);
  });

  test(
      'Bug fix: a LineDistanceConstraint between mismatched-length parallel Lines anchors '
      "perpendicular to Line 1, not at Line 2's own (differently-positioned) midpoint - the old "
      'midpoint-to-midpoint layout drew a visibly diagonal dimension whenever the two Lines\' '
      'lengths differed, even though the labeled value was always the correct perpendicular '
      'distance', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 10);
    controller.finishChain();
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(5, 4);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(0.1, 8); // Line 1, away from its own midpoint (0, 5)
    await controller.handleCanvasTap(5.1, 2.7); // Line 2, away from its own midpoint (5, 2)
    await controller.confirmGhostValue('lineDistance', 5.0);
    final constraintId =
        controller.constraints.entries.firstWhere((e) => e.value is LineDistanceConstraintDto).key;

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // The perpendicular foot from Line 1's own midpoint (0, 5) onto Line
    // 2's infinite line (x = 5) lands at world (5, 5) - not Line 2's own
    // midpoint (5, 2), which the pre-fix code anchored on instead (that
    // would have produced a diagonal dimension segment, not a horizontal
    // one perpendicular to both vertical Lines). The label offset (18px,
    // parallel to both Lines - i.e. vertically, screen -y) then centers on
    // (450, 182): x is the mean of midA.dx=400 and midB.dx=500; y is
    // (200 - 18) for both, since the offset is purely vertical here.
    const expectedAnchor = Offset(450, 182);

    expect(dimensionLabelAt(controller, transform, expectedAnchor, 5), constraintId);
  });

  test('two non-parallel Lines selected in dimension mode show an angle ghost', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 10);
    controller.finishChain();
    controller.enterDimensionMode();

    await controller.handleCanvasTap(8, 0.1); // horizontal line, away from its midpoint
    await controller.handleCanvasTap(0.1, 8); // vertical line, away from its midpoint

    expect(controller.ghosts.map((g) => g.key).toSet(), {'angle'});
    expect(controller.ghosts.single.kind, GhostKind.angle);
    expect(controller.currentGhostValue(controller.ghosts.single), closeTo(90.0, 1e-6));
  });

  group('angle ghost: the cursor picks which of the four angles (bug report 2026-11-17 item 4)', () {
    // Line 1 along +x, line 2 from the origin up and to the right at about 63.4 degrees.
    Future<void> pickTwoLines() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 10);
      controller.finishChain();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 0.05);
      await controller.handleCanvasTap(4, 8); // on line 2, away from its midpoint
    }

    test('on the line no side is chosen: the outward angle, and no quadrant is sent', () async {
      await pickTwoLines();
      final ghost = controller.ghosts.single;
      expect(controller.angleGhostQuadrant(ghost), isNull);
      expect(controller.currentGhostValue(ghost), closeTo(63.435, 1e-3));
      await controller.confirmGhostValue('angle', 60.0);
      expect(controller.constraints.values.whereType<AngleConstraintDto>().single.quadrant, isNull);
    });

    test('the cursor in the supplement sector offers it, draws it and saves its quadrant', () async {
      await pickTwoLines();
      controller.moveCursorToSketchPoint(-3, 4); // left of line 2, above line 1's extension behind the vertex
      final ghost = controller.ghosts.single;
      expect(controller.angleGhostQuadrant(ghost), 1);
      expect(controller.currentGhostValue(ghost), closeTo(180 - 63.435, 1e-3));
      final item = controller.dimensionGhostOverlayItems().whereType<ConstraintAngleDimensionItem>().single;
      expect(item.quadrant, 1);

      controller.tapGhost('angle');
      controller.moveCursorToSketchPoint(5, -5); // e.g. the pointer going to the value editor: the tapped sector stays
      expect(controller.angleGhostQuadrant(ghost), 1);
      await controller.confirmGhostValue('angle', 120.0);
      final saved = controller.constraints.values.whereType<AngleConstraintDto>().single;
      expect(saved.quadrant, 1);
      expect(saved.angleDegrees, 120.0);
    });

    test('each sector around the vertex is its own quadrant', () async {
      await pickTwoLines();
      final ghost = controller.ghosts.single;
      final expected = {(6.0, 3.0): 0, (-3.0, 4.0): 1, (3.0, -4.0): 2, (-6.0, -3.0): 3};
      expected.forEach((p, q) {
        controller.moveCursorToSketchPoint(p.$1, p.$2);
        expect(controller.angleGhostQuadrant(ghost), q, reason: '$p');
      });
    });

    test('bug report 2026-11-18: a chosen sector stays while the pointer crosses a line on its way to the "?" flag', () async {
      await pickTwoLines();
      final ghost = controller.ghosts.single;
      controller.moveCursorToSketchPoint(-3, 4);
      expect(controller.angleGhostQuadrant(ghost), 1);
      // Onto line 1's extension behind the vertex, and onto the vertex itself: the flag sits this close to the lines.
      controller.moveCursorToSketchPoint(-3, 0.01);
      expect(controller.angleGhostQuadrant(ghost), 1);
      controller.moveCursorToSketchPoint(0, 0);
      expect(controller.angleGhostQuadrant(ghost), 1);
      controller.tapGhost('angle');
      await controller.confirmGhostValue('angle', 120.0);
      expect(controller.constraints.values.whereType<AngleConstraintDto>().single.quadrant, 1);
    });
  });

  test('confirming an angle ghost creates an AngleConstraint between the two Lines', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 10);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(0.1, 8);

    await controller.confirmGhostValue('angle', 90.0);

    expect(controller.errorMessage, isNull);
    expect(controller.ghosts, isEmpty);
    expect(controller.dimensionSelection, isEmpty);
    final angleConstraints = controller.constraints.values.whereType<AngleConstraintDto>();
    expect(angleConstraints.single.angleDegrees, 90.0);
  });

  test(
      'confirming an existing angle ghost a second time PATCHes the existing '
      'AngleConstraint instead of creating a second one', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 10);
    controller.finishChain();
    controller.enterDimensionMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(0.1, 8);
    await controller.confirmGhostValue('angle', 90.0);

    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(0.1, 8);
    await controller.confirmGhostValue('angle', 45.0);

    expect(controller.errorMessage, isNull);
    final angleConstraints = controller.constraints.values.whereType<AngleConstraintDto>();
    expect(angleConstraints.length, 1);
    expect(angleConstraints.single.angleDegrees, 45.0);
  });

  // --- New work package item 6: point+line ghost substitution ---------------

  test(
      'selecting a Point and a Line in dimension mode substitutes the Line\'s '
      'nearer endpoint for point-distance ghosts', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.exitToSelectMode();

    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 5); // a free-standing point above the line's start

    controller.enterDimensionMode();
    await controller.handleCanvasTap(0, 5); // the point
    await controller.handleCanvasTap(8, 0.1); // the line, away from its midpoint (nearer to its end)

    // Part A: the perpendicular distance is the default now; the point-distance kinds stay as options, to the nearer end.
    expect(controller.pendingDimensionOptions.map((g) => g.key).toSet(), {'perpendicular', 'v', 'h', 'linear'});
    // The line's start point (0, 0) is nearer to (0, 5) than its end point
    // (10, 0) is - distance 5 vs sqrt(125) - so the ghost set is built
    // against the start point, giving a linear distance of 5.
    final linearGhost = controller.pendingDimensionOptions.firstWhere((g) => g.key == 'linear');
    expect(controller.currentGhostValue(linearGhost), closeTo(5.0, 1e-9));
  });

  // --- New work package item 8: double-click-and-drag -----------------------
  //
  // isUnderConstrained only ever changes on a solve response (see
  // _solveAndTrackDof), and the Point tool's placement path doesn't solve at
  // all (see _clickPointTool) - so these tests draw a two-tap Line, whose
  // second tap's _clickEndToEndLineTool does solve, to drive backend.dof.

  test('dragTargetPointIdAt is null while the sketch is fully constrained', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // chain start, snaps to the origin
    await controller.handleCanvasTap(10, 0); // backend.dof defaults to 0
    controller.finishChain();
    controller.exitToSelectMode();
    // Phase 3 bug-fix round: backend.dof == 0 alone isn't "fully
    // constrained" any more - a bare Line with no Constraint tying its far
    // endpoint back to the origin can still be dragged freely, so it must
    // not read as fully constrained even though the fake backend already
    // reports dof == 0 by default. Ground it with a Vertical Constraint
    // (unions the Line's two endpoints - one of which is the origin
    // itself - into one cluster) so this test's premise actually holds.
    await controller.handleCanvasTap(8, 0.1); // the line, away from its midpoint (5, 0)
    await controller.addVerticalConstraint();

    expect(controller.isUnderConstrained, isFalse);
    expect(controller.dragTargetPointIdAt(0, 0, 1), isNull);
  });

  test('dragTargetPointIdAt returns a directly-hit Point once the sketch is under-constrained',
      () async {
    controller.selectDrawTool(SketchTool.line);
    // Away from the origin (0, 0) - that's covered by its own dedicated
    // "never offers the origin" test below, since the origin is never a
    // valid drag target regardless of how directly it's hit.
    await controller.handleCanvasTap(20, 20);
    backend.dof = 1;
    await controller.handleCanvasTap(30, 20);
    controller.finishChain();
    controller.exitToSelectMode();
    final line = controller.lines.values.last;

    expect(controller.isUnderConstrained, isTrue);
    expect(controller.dragTargetPointIdAt(20, 20, 1), line.startPointId);
  });

  test('dragTargetPointIdAt is null outside select mode even when under-constrained', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    backend.dof = 1;
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    // Still in draw mode (finishChain above doesn't exit it).

    expect(controller.dragTargetPointIdAt(0, 0, 1), isNull);
  });

  test('dragTargetPointIdAt resolves a Line to whichever endpoint is nearer the hit', () async {
    controller.selectDrawTool(SketchTool.line);
    // Away from the origin (0, 0) - see the identical reasoning in the test
    // above.
    await controller.handleCanvasTap(20, 20);
    backend.dof = 1;
    await controller.handleCanvasTap(30, 20);
    controller.finishChain();
    controller.exitToSelectMode();
    final line = controller.lines.values.last;

    expect(controller.dragTargetPointIdAt(28, 20, 1), line.endPointId);
    expect(controller.dragTargetPointIdAt(22, 20, 1), line.startPointId);
  });

  test('beginPointDrag sets draggingPointId for a known Point and rejects an unknown id', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    backend.dof = 1;
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.exitToSelectMode();
    // The line's start Point snapped onto the origin ((0, 0) is always
    // within snap radius of it) - use the *end* Point instead, since the
    // origin itself can never be dragged (see beginPointDrag's own origin
    // guard, added on-device feedback: "cannot move the sketch origin
    // point" appearing after dragging something that was never the
    // origin - the backend's own update_point 400s on it unconditionally).
    final pointId = controller.lines.values.last.endPointId;

    expect(controller.beginPointDrag('does-not-exist'), isFalse);
    expect(controller.draggingPointId, isNull);

    expect(controller.beginPointDrag(pointId), isTrue);
    expect(controller.draggingPointId, pointId);
  });

  test('beginPointDrag refuses to grab the sketch origin Point directly - the backend\'s own '
      'update_point 400s on it unconditionally', () async {
    expect(controller.beginPointDrag(controller.originPointId!), isFalse);
    expect(controller.draggingPointId, isNull);
  });

  test('beginPointDrag only records local drag state - no HTTP call, no Point movement', () async {
    // Stage 16 item 5 regression test: a double-tap's second pointer-down
    // typically lands within the hit-radius of the Point rather than
    // pixel-exact on it, so beginPointDrag must record that offset (via
    // _dragOriginCursorX/Y vs _dragOriginPointX/Y) rather than ever PATCHing
    // the touch-down position - otherwise the Point visibly jumps to the
    // touch position before any drag motion happens.
    // Away from (0, 0) on purpose - a tap there snaps onto the Sketch's own
    // origin Point, which can never be dragged (see beginPointDrag's own
    // origin guard).
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(5, 0);
    backend.dof = 1;
    await controller.handleCanvasTap(15, 0);
    controller.finishChain();
    controller.exitToSelectMode();
    final pointId = controller.lines.values.last.startPointId;
    final pointBefore = controller.points[pointId]!;

    backend.requestLog.clear();
    expect(controller.beginPointDrag(pointId), isTrue);

    expect(backend.requestLog, isEmpty);
    expect(controller.points[pointId]!.x, pointBefore.x);
    expect(controller.points[pointId]!.y, pointBefore.y);
  });

  test('updatePointDrag PATCHes the dragged Point, offset from the touch by where the drag started', () async {
    // Away from (0, 0) on purpose - see the test above's own doc comment.
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(5, 0);
    backend.dof = 1;
    await controller.handleCanvasTap(15, 0);
    controller.finishChain();
    controller.exitToSelectMode();
    final pointId = controller.lines.values.last.startPointId;
    // The chain's last tap left the controller's persistent cursor at
    // (15, 0); this Point (the line's start) sits at (5, 0). beginPointDrag
    // records that 10-unit offset, so updatePointDrag must apply moves
    // relative to it rather than snapping the Point to the raw touch
    // position - see beginPointDrag's doc comment.
    controller.beginPointDrag(pointId);
    _blockLocalClamp(controller, pointId); // not clampable locally: the network fallback under test

    backend.dof = 7; // would surface in isUnderConstrained if a solve ran
    await controller.updatePointDrag(17, 34);

    expect(controller.points[pointId]!.x, 7); // 5 + (17 - 15)
    expect(controller.points[pointId]!.y, 34); // 0 + (34 - 0)
    expect(controller.isUnderConstrained, isTrue); // unchanged: still the dof=1 from the line's solve
    expect(controller.errorMessage, isNull);
  });

  test(
      'updatePointDrag solves locally (no /solve round trip) when a native library is injected, '
      'reflowing the other Point to satisfy a live DistanceConstraint', () async {
    final libraryPath = _findHostSlvsLibrary();
    if (libraryPath == null) {
      markTestSkipped('host didsa_slvs_ffi library not built - see tools/solvespace-reference/CMakeLists.txt');
      return;
    }
    final bindings = SlvsNativeBindings(ffi.DynamicLibrary.open(libraryPath));
    final localBackend = _FakeBackend();
    final localClient = MockClient((request) async => localBackend.handle(request));
    final localController =
        SketchController(api: SketchApiClient(httpClient: localClient), dragClampOverride: solveSpaceDragClamp(bindings));
    await localController.ensureSketch();

    localController.selectDrawTool(SketchTool.line);
    // Away from (0, 0) on purpose - a tap there snaps onto the Sketch's
    // own origin Point (_pointIdAtCursor's documented behaviour), which
    // would make this test drag the origin instead of a free Point.
    await localController.handleCanvasTap(5, 5);
    // Nonzero dof - same reason as the "PATCHes the dragged Point" test
    // above: beginPointDrag refuses to grab a Point isFullyConstrained
    // already thinks is fully pinned, and the fake backend's dof defaults
    // to 0 (would otherwise look fully constrained the instant the line
    // finishes below).
    localBackend.dof = 1;
    await localController.handleCanvasTap(15, 5);
    localController.finishChain();
    localController.exitToSelectMode();
    final line = localController.lines.values.last;
    final draggedId = line.startPointId;
    final otherId = line.endPointId;
    // Injected directly into the controller's live state, not via the fake
    // backend - the in-process solver reads Points/Constraints/lines from
    // the controller itself, so this is enough to exercise it without
    // teaching the fake backend to model constraint solving too.
    localController.constraints['dc1'] =
        DistanceConstraintDto(id: 'dc1', pointAId: draggedId, pointBId: otherId, distance: 50.0);

    final grabbed = localController.beginPointDrag(draggedId);
    expect(grabbed, isTrue);
    localBackend.requestLog.clear();
    // The exact destination doesn't matter - only that dragging moves
    // draggedId somewhere new and the *other* Point reflows to keep the
    // 50.0 DistanceConstraint satisfied, without any server round trip.
    await localController.updatePointDrag(30, 40);

    // Round-trip elimination (on-device investigation: dragging still felt
    // bad even with the reflow solved locally, because the dragged Point's
    // own PATCH was still an awaited network round trip on every frame) -
    // updatePointDrag now writes the dragged Point's own position straight
    // into local state and tries the local solve for it too, so a
    // successful local drag frame makes NO network request at all, not
    // merely no /solve one.
    expect(localBackend.requestLog, isEmpty,
        reason: 'a successful local drag frame should touch the network not at all');

    final draggedPoint = localController.points[draggedId]!;
    final otherPoint = localController.points[otherId]!;
    final distance = math.sqrt(
      math.pow(otherPoint.x - draggedPoint.x, 2) + math.pow(otherPoint.y - draggedPoint.y, 2),
    );
    expect(distance, closeTo(50.0, 1e-6));
  });

  test(
      'updateLineDrag also solves locally (no /solve round trip) when a native library is injected, '
      'reflowing a third Point to satisfy a live DistanceConstraint on the dragged Line\'s own endpoint '
      '(on-device feedback: line drag never got the same in-process-solver treatment point drag did)',
      () async {
    final libraryPath = _findHostSlvsLibrary();
    if (libraryPath == null) {
      markTestSkipped('host didsa_slvs_ffi library not built - see tools/solvespace-reference/CMakeLists.txt');
      return;
    }
    final bindings = SlvsNativeBindings(ffi.DynamicLibrary.open(libraryPath));
    final localBackend = _FakeBackend();
    final localClient = MockClient((request) async => localBackend.handle(request));
    final localController =
        SketchController(api: SketchApiClient(httpClient: localClient), dragClampOverride: solveSpaceDragClamp(bindings));
    await localController.ensureSketch();

    // Third Point created *before* the Line, not after - beginLineDrag
    // records its drag-start offset from the controller's own persistent
    // cursor position (see beginLineDrag's doc comment), so an unrelated
    // tap between finishing the Line and starting the drag would corrupt
    // that baseline. Placing this first keeps the Line's own last tap as
    // the drag's actual starting cursor position, same as every other
    // drag test in this file.
    localController.selectDrawTool(SketchTool.point);
    await localController.handleCanvasTap(100, 100);
    localController.exitToSelectMode();
    final thirdPointId = localController.points.keys.firstWhere(
      (id) => id != localController.originPointId,
    );

    localController.selectDrawTool(SketchTool.line);
    // Away from (0, 0) on purpose - same origin-snap reasoning as the
    // point-drag test above. Deliberately off-axis (not near-horizontal/
    // vertical), unlike the regression test below - see that test's own
    // doc comment for why an axis-aligned Line is a separate case.
    await localController.handleCanvasTap(5, 5);
    localBackend.dof = 1;
    await localController.handleCanvasTap(19, 12);
    localController.finishChain();
    localController.exitToSelectMode();
    final line = localController.lines.values.last;
    final lineStartId = line.startPointId;
    // Injected directly, same reasoning as the point-drag test above - the
    // in-process solver reads live controller state, not the fake backend.
    localController.constraints['dc1'] =
        DistanceConstraintDto(id: 'dc1', pointAId: lineStartId, pointBId: thirdPointId, distance: 25.0);

    final grabbed = localController.beginLineDrag(line.id);
    expect(grabbed, isTrue);
    localBackend.requestLog.clear();
    await localController.updateLineDrag(20, 20);

    // Round-trip elimination - see the point-drag test above's own doc
    // comment. A successful local drag frame (both endpoints written
    // straight into local state, no PATCH for either) touches the network
    // not at all.
    expect(localBackend.requestLog, isEmpty,
        reason: 'a successful local drag frame should touch the network not at all');

    final draggedStart = localController.points[lineStartId]!;
    final third = localController.points[thirdPointId]!;
    final distance = math.sqrt(
      math.pow(third.x - draggedStart.x, 2) + math.pow(third.y - draggedStart.y, 2),
    );
    expect(distance, closeTo(25.0, 1e-6));
  });

  test(
      'updateLineDrag soft-drags both of an axis-aligned Line\'s endpoints at once (Horizontal '
      'Constraint) while a separate Constraint reaches out from one of them to a third, genuinely '
      'free Point - the exact fixture that used to trip up the older hard-pin mechanism (a '
      'Horizontal/Vertical Constraint between two simultaneously-anchored Points, combined with any '
      'other Constraint reaching from one of them to a free Point, could come back with an "anchored" '
      'Point moved by the native solver - see git history for the anchor-drift guard this used to be '
      'named for, retired once soft-drag made "the anchor moved" an expected outcome rather than a '
      'bug to detect) - now converges locally in one shot, both Constraints genuinely satisfied, no '
      'server round trip needed', () async {
    final libraryPath = _findHostSlvsLibrary();
    if (libraryPath == null) {
      markTestSkipped('host didsa_slvs_ffi library not built - see tools/solvespace-reference/CMakeLists.txt');
      return;
    }
    final bindings = SlvsNativeBindings(ffi.DynamicLibrary.open(libraryPath));
    final localBackend = _FakeBackend();
    final localClient = MockClient((request) async => localBackend.handle(request));
    final localController =
        SketchController(api: SketchApiClient(httpClient: localClient), dragClampOverride: solveSpaceDragClamp(bindings));
    await localController.ensureSketch();

    // Third Point first, same drag-start-cursor reasoning as the passing
    // test above.
    localController.selectDrawTool(SketchTool.point);
    await localController.handleCanvasTap(100, 100);
    localController.exitToSelectMode();
    final thirdPointId = localController.points.keys.firstWhere(
      (id) => id != localController.originPointId,
    );

    localController.selectDrawTool(SketchTool.line);
    // Away from (0, 0) on purpose, same reasoning as every other test in
    // this group - and exactly horizontal, so placing it auto-adds a
    // HorizontalConstraint between the Line's own two Points (see
    // "placing a near-horizontal line auto-adds a HorizontalConstraint on
    // tap" elsewhere in this file) - both of which this drag anchors
    // simultaneously.
    await localController.handleCanvasTap(5, 5);
    localBackend.dof = 1;
    await localController.handleCanvasTap(15, 5);
    localController.finishChain();
    localController.exitToSelectMode();
    final line = localController.lines.values.last;
    expect(
      localController.constraints.values.whereType<HorizontalConstraintDto>(),
      isNotEmpty,
      reason: 'sanity check: this scenario only reproduces the bug if the auto-Horizontal-Constraint '
          'actually landed',
    );
    localController.constraints['dc1'] = DistanceConstraintDto(
      id: 'dc1',
      pointAId: line.startPointId,
      pointBId: thirdPointId,
      distance: 25.0,
    );

    final grabbed = localController.beginLineDrag(line.id);
    expect(grabbed, isTrue);
    localBackend.requestLog.clear();
    await localController.updateLineDrag(20, 20);

    // Converges locally in one shot - no fallback to the server round trip
    // needed, now that a soft-dragged anchor moving to satisfy a Constraint
    // is the intended outcome rather than something to reject (see
    // solveSketchLocally's own doc comment). Round-trip elimination (see
    // the point-drag test above): both endpoints were also written
    // straight into local state rather than PATCHed, so this touches the
    // network not at all, not merely skipping /solve.
    expect(localBackend.requestLog, isEmpty,
        reason: 'a successful local drag frame should touch the network not at all');

    final start = localController.points[line.startPointId]!;
    final end = localController.points[line.endPointId]!;
    final third = localController.points[thirdPointId]!;
    expect(start.y, closeTo(end.y, 1e-6), reason: 'the Horizontal Constraint is still genuinely satisfied');
    final dc1Distance =
        math.sqrt(math.pow(third.x - start.x, 2) + math.pow(third.y - start.y, 2));
    expect(dc1Distance, closeTo(25.0, 1e-3), reason: 'the DistanceConstraint reaching to the third Point holds too');
    // Both endpoints still land close to where the drag put them (10, 20)/
    // (20, 20) - soft-drag clamps, it doesn't ignore the drag.
    expect(start.x, closeTo(10.0, 1.0));
    expect(start.y, closeTo(20.0, 1.0));
    expect(end.x, closeTo(20.0, 1.0));
    expect(end.y, closeTo(20.0, 1.0));
  });

  test(
      'updatePointDrag falls back to the network PATCH for the dragged Point itself, not just the '
      'reflow, when the local solve genuinely cannot converge (round-trip elimination\'s own safety '
      'net: a library IS available here, unlike the very first PATCH test in this group, but this '
      'frame\'s local solve still fails - a genuine triangle-inequality violation, not something a '
      'naive DOF count catches pre-drag, so even solveSketchLocally\'s own retry-without-anchor '
      'can\'t save it either)', () async {
    final libraryPath = _findHostSlvsLibrary();
    if (libraryPath == null) {
      markTestSkipped('host didsa_slvs_ffi library not built - see tools/solvespace-reference/CMakeLists.txt');
      return;
    }
    final bindings = SlvsNativeBindings(ffi.DynamicLibrary.open(libraryPath));
    final localBackend = _FakeBackend();
    final localClient = MockClient((request) async => localBackend.handle(request));
    final localController =
        SketchController(api: SketchApiClient(httpClient: localClient), dragClampOverride: solveSpaceDragClamp(bindings));
    await localController.ensureSketch();

    localController.selectDrawTool(SketchTool.point);
    await localController.handleCanvasTap(5, 5); // point A - away from the origin
    localController.exitToSelectMode();
    final pointA = localController.points.keys.firstWhere((id) => id != localController.originPointId);
    localController.selectDrawTool(SketchTool.point);
    await localController.handleCanvasTap(0, 5); // point B - a second free Point
    localController.exitToSelectMode();
    final pointB =
        localController.points.keys.firstWhere((id) => id != localController.originPointId && id != pointA);
    // Not two duplicate Constraints on the same pair (beginPointDrag's own
    // pre-drag rigidity check already refuses a grab for that - trivially
    // detectable by equation count alone, without ever running a solve).
    // This is a genuine *geometric* infeasibility instead - A and B both
    // confirmed at distance 5 from the (fixed) origin, but also confirmed
    // 100 apart from each other, violating the triangle inequality (two
    // Points each within 5 of a shared centre can never be more than 10
    // apart) - not visible to a naive DOF/equation count (3 equations, 4
    // unknowns, structurally under-determined by 1), so the grab is
    // allowed, and only the real numeric solve - both with and without the
    // dragged Point's own soft-drag bias - fails to converge.
    localController.constraints['c1'] = DistanceConstraintDto(
      id: 'c1',
      pointAId: localController.originPointId!,
      pointBId: pointA,
      distance: 5.0,
    );
    localController.constraints['c2'] = DistanceConstraintDto(
      id: 'c2',
      pointAId: localController.originPointId!,
      pointBId: pointB,
      distance: 5.0,
    );
    localController.constraints['c3'] = DistanceConstraintDto(
      id: 'c3',
      pointAId: pointA,
      pointBId: pointB,
      distance: 100.0,
    );

    final grabbed = localController.beginPointDrag(pointA);
    expect(grabbed, isTrue);
    localBackend.requestLog.clear();
    await localController.updatePointDrag(20, 20);
    // The fallback PATCH is no longer awaited before applying (round-trip
    // elimination, part 2 - see updatePointDrag's own fallback comment) -
    // it fires via `unawaited(...)`, so one microtask turn is needed
    // before it actually reaches the (fake) backend, same pattern already
    // used elsewhere in this file for _maybeSolveDuringDrag's own fire-
    // and-forget solve.
    await Future<void>.delayed(Duration.zero);

    expect(
      localBackend.requestLog.any((r) => r.startsWith('PATCH') && r.contains('/points/$pointA')),
      isTrue,
      reason: 'the dragged Point\'s own position must still reach the backend via the network '
          'fallback when the local solve can\'t converge - it is no longer PATCHed unconditionally '
          'on every frame the way it was before round-trip elimination',
    );
    // The fallback path applies the raw (unconstrained) drag position
    // exactly like it always did before this optimization existed - the
    // geometric contradiction is this Point's problem to settle on drop,
    // not something this frame's PATCH tries to resolve itself. Cursor
    // origin is (0, 5) (point B's placement tap, the most recent one
    // before the drag started), point origin is (5, 5) (point A's own
    // position).
    expect(localController.points[pointA]!.x, closeTo(25.0, 1e-6)); // 5 + (20 - 0)
    expect(localController.points[pointA]!.y, closeTo(20.0, 1e-6)); // 5 + (20 - 5)
  });

  test('endPointDrag clears draggingPointId and re-solves from the dropped position', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // snaps onto the origin
    backend.dof = 1;
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.exitToSelectMode();
    // Dragging the *end* Point, not the start - the start snapped onto the
    // origin, which can never be dragged (see beginPointDrag's own origin
    // guard), and the grounding check below needs the origin to stay part
    // of this Line.
    final pointId = controller.lines.values.last.endPointId;
    controller.beginPointDrag(pointId);
    _blockLocalClamp(controller, pointId); // not clampable locally: the network fallback under test
    await controller.updatePointDrag(12, 34); // lands at (12, 34): 10 + (12 - 10), 0 + (34 - 0)

    backend.dof = 0; // simulates the drop settling the sketch fully
    await controller.endPointDrag();

    expect(controller.draggingPointId, isNull);
    expect(controller.points[pointId]!.x, 12);
    expect(controller.points[pointId]!.y, 34);
    expect(controller.errorMessage, isNull);

    // Phase 3 bug-fix round: backend.dof == 0 alone isn't "fully
    // constrained" any more - ground the Line (a Vertical Constraint
    // unions its two endpoints, one of which is the origin, into one
    // cluster) to actually exercise the "fully constrained" case, rather
    // than asserting it against a still-ungrounded Line. Computed (not
    // hand-picked) tap point, since the drag above moved the Line's start.
    final line = controller.lines.values.last;
    final start = controller.points[line.startPointId]!;
    final end = controller.points[line.endPointId]!;
    await controller.handleCanvasTap(
      start.x + (end.x - start.x) * 0.25,
      start.y + (end.y - start.y) * 0.25,
    );
    await controller.addVerticalConstraint();
    expect(controller.isUnderConstrained, isFalse);
  });

  // --- Stage 16 item 7: Coincident/Parallel/Perpendicular/EqualLength/
  // Collinear moved from the dimension tool's button row to the select-mode
  // flyout, driven by [SketchController.selectionSet] (not
  // [SketchController.dimensionSelection]) via [availableConstraintOptions]/
  // [canApplyConstraint]. -----------------------------------------------

  test('canApplyConstraint(coincident) is true for two selected Points, false for the two-Line '
      'types', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(3, 9);
    controller.exitToSelectMode();

    expect(controller.canApplyConstraint(ConstraintOptionType.coincident), isFalse);
    await controller.handleCanvasTap(0, 5);
    expect(controller.canApplyConstraint(ConstraintOptionType.coincident), isFalse);

    await controller.handleCanvasTap(3, 9);

    expect(controller.canApplyConstraint(ConstraintOptionType.coincident), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.parallel), isFalse);
    expect(controller.canApplyConstraint(ConstraintOptionType.perpendicular), isFalse);
    expect(controller.canApplyConstraint(ConstraintOptionType.equalLength), isFalse);
    expect(controller.canApplyConstraint(ConstraintOptionType.collinear), isFalse);
  });

  test(
      'canApplyConstraint(parallel/perpendicular/equalLength/collinear) is true for two selected '
      'Lines, false for coincident', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(0, 10);
    controller.finishChain();
    controller.exitToSelectMode();

    await controller.handleCanvasTap(8, 0.1); // horizontal line, away from its midpoint
    await controller.handleCanvasTap(0.1, 8); // vertical line, away from its midpoint

    expect(controller.canApplyConstraint(ConstraintOptionType.parallel), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.perpendicular), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.equalLength), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.collinear), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.coincident), isFalse);
  });

  test('canApplyConstraint(coincident) is true for a selected Point and Line pair', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 5);
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(10, 0);
    await controller.handleCanvasTap(20, 0);
    controller.finishChain();
    controller.exitToSelectMode();

    await controller.handleCanvasTap(0, 5); // the Point
    await controller.handleCanvasTap(15, 0.1); // the Line, away from its midpoint

    expect(controller.canApplyConstraint(ConstraintOptionType.coincident), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.parallel), isFalse);
    expect(controller.canApplyConstraint(ConstraintOptionType.collinear), isFalse);
  });

  test('canApplyConstraint(concentric)/(equalRadius) are true for two selected Circles, '
      'false for every other type', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(23, 0);
    controller.exitToSelectMode();

    // Off every cardinal axis of each circle - every Circle gets all four
    // North/East/South/West Points (see Sketch._add_cardinal_points), so a
    // diagonal spot is the only genuinely empty-space point on the edge.
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4)); // first circle's edge
    await controller.handleCanvasTap(20 + 3 * math.cos(math.pi / 4), 3 * math.sin(math.pi / 4)); // second circle's edge

    expect(controller.selectionSet.length, 2);
    expect(controller.canApplyConstraint(ConstraintOptionType.concentric), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.equalRadius), isTrue);
    for (final type in ConstraintOptionType.values) {
      if (type == ConstraintOptionType.concentric || type == ConstraintOptionType.equalRadius) continue;
      expect(controller.canApplyConstraint(type), isFalse, reason: '$type');
    }
  });

  test('addConcentricConstraint ties two selected Circles\' centres together', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(23, 0);
    controller.exitToSelectMode();

    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4)); // first circle's edge
    await controller.handleCanvasTap(20 + 3 * math.cos(math.pi / 4), 3 * math.sin(math.pi / 4)); // second circle's edge
    expect(controller.selectionSet.length, 2);

    await controller.addConcentricConstraint();

    final created = controller.constraints.values.whereType<ConcentricConstraintDto>();
    expect(created, hasLength(1));
    final circles = controller.circles.values.toList();
    expect(created.first.center1PointId, circles[0].centerPointId);
    expect(created.first.center2PointId, circles[1].centerPointId);
    expect(controller.selectionSet, isEmpty);
  });

  test('addEqualRadiusConstraint ties two selected Circles\' radii together', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(23, 0);
    controller.exitToSelectMode();

    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4)); // first circle's edge
    await controller.handleCanvasTap(20 + 3 * math.cos(math.pi / 4), 3 * math.sin(math.pi / 4)); // second circle's edge
    expect(controller.selectionSet.length, 2);

    await controller.addEqualRadiusConstraint();

    final created = controller.constraints.values.whereType<EqualRadiusConstraintDto>();
    expect(created, hasLength(1));
    expect(controller.selectionSet, isEmpty);
  });

  // Bug fix (on-device feedback: Concentric/Equal radius only offered for
  // exactly 2 Circles selected - rejected any Arc, and any selection of 3+
  // entities). Both back onto the backend's own _center_radius_point_ids,
  // which already resolves either a Circle or an Arc, so any mix works -
  // covers 2 Arcs, a Circle+Arc mix, and 3+ selected entities (mirroring
  // Equal length's own N-ary generalization tested above).
  test('canApplyConstraint(concentric)/(equalRadius) are true for two selected Arcs', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(23, 0);
    await controller.handleCanvasTap(20, 3);
    controller.exitToSelectMode();

    final onRim1 = 5 * math.sqrt(0.5);
    await controller.handleCanvasTap(onRim1, onRim1); // first arc's rim, at 45 degrees
    final onRim2 = 3 * math.sqrt(0.5);
    await controller.handleCanvasTap(20 + onRim2, onRim2); // second arc's rim, at 45 degrees

    expect(controller.selectionSet.length, 2);
    expect(controller.selectionSet.every((s) => s.kind == SelectionKind.arc), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.concentric), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.equalRadius), isTrue);
    // Bug fix: Tangent only makes sense for two Arcs that already share an
    // endpoint Point - these two don't, so it must stay unavailable
    // alongside Concentric/Equal radius, not offered unconditionally.
    expect(controller.canApplyConstraint(ConstraintOptionType.tangent), isFalse);
  });

  // Bug fix (on-device feedback: Tangent was the last constraint-picker
  // button left permanently `wired: false`): two Arcs that DO share an
  // endpoint Point (drawn as a connected chain, e.g. an S-curve) offer
  // Tangent alongside Concentric/Equal radius.
  test('availableConstraintOptions offers Tangent for two Arcs sharing an endpoint Point', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0); // arc1 center
    await controller.handleCanvasTap(5, 0); // arc1 start - radius 5
    await controller.handleCanvasTap(0, 5); // arc1 end, at 90 degrees
    final arc1Id = controller.arcs.keys.single;
    final sharedPointId = controller.arcs[arc1Id]!.endPointId;

    await controller.handleCanvasTap(-10, 5); // arc2 center
    await controller.handleCanvasTap(0, 5); // arc2 start - lands exactly on arc1's own
    // end Point, so _pointIdAt reuses its id rather than creating a new,
    // merely-coincident one (see SketchController._pointIdAt's own doc
    // comment: only the origin is special-cased that way).
    await controller.handleCanvasTap(-10, 1000); // arc2 end, snapped onto its own
    // radius-10 circle in the +y direction from its center (-10, 5).
    controller.exitToSelectMode();

    final onRim1 = 5 * math.sqrt(0.5);
    await controller.handleCanvasTap(onRim1, onRim1); // arc1's rim, at 45 degrees
    final onRim2 = 10 * math.sqrt(0.5);
    await controller.handleCanvasTap(-10 + onRim2, 5 + onRim2); // arc2's rim, at 45 degrees

    expect(controller.selectionSet.length, 2);
    expect(controller.selectionSet.every((s) => s.kind == SelectionKind.arc), isTrue);
    final arc2Id = controller.selectionSet.last.id;
    expect(controller.arcs[arc2Id]!.startPointId, sharedPointId);

    final types = controller.availableConstraintOptions.map((o) => o.type).toSet();
    expect(
      types,
      {ConstraintOptionType.concentric, ConstraintOptionType.equalRadius, ConstraintOptionType.tangent},
    );
    expect(controller.canApplyConstraint(ConstraintOptionType.tangent), isTrue);
  });

  test('addTangentConstraint creates a CurveTangentConstraint for two Arcs sharing an endpoint',
      () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(0, 5);
    final arc1Id = controller.arcs.keys.single;
    final sharedPointId = controller.arcs[arc1Id]!.endPointId;

    await controller.handleCanvasTap(-10, 5);
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(-10, 1000);
    final arc2Id = controller.arcs.keys.last;
    controller.exitToSelectMode();

    final onRim1 = 5 * math.sqrt(0.5);
    await controller.handleCanvasTap(onRim1, onRim1);
    final onRim2 = 10 * math.sqrt(0.5);
    await controller.handleCanvasTap(-10 + onRim2, 5 + onRim2);

    await controller.addTangentConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    final created = controller.constraints.values.whereType<CurveTangentConstraintDto>().single;
    expect({created.entity1Id, created.entity2Id}, {arc1Id, arc2Id});
    expect(created.sharedPointId, sharedPointId);
    expect(created.center1PointId, controller.arcs[arc1Id]!.centerPointId);
    expect(created.center2PointId, controller.arcs[arc2Id]!.centerPointId);
  });

  // Bug fix: Tangent between a Line and a Circle/Arc is order-agnostic (the
  // user may select either one first) and, unlike the Arc+Arc case above,
  // doesn't require them to already touch - the backend's TangentConstraint
  // pins a perpendicular centre-to-line distance regardless.
  test('availableConstraintOptions offers Tangent for a Line+Arc selection, either tap order',
      () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(0, 5);
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(20, 10);
    controller.exitToSelectMode();

    final onRim = 5 * math.sqrt(0.5);
    await controller.handleCanvasTap(onRim, onRim); // the Arc
    await controller.handleCanvasTap(20, 3); // the Line, well away from its midpoint's own snap zone

    expect(controller.selectionSet.map((s) => s.kind).toSet(), {SelectionKind.arc, SelectionKind.line});
    final options = controller.availableConstraintOptions;
    expect(options.map((o) => o.type), [ConstraintOptionType.tangent]);
    expect(options.single.wired, isTrue);
  });

  test('addTangentConstraint creates a TangentConstraint for a Line+Circle selection', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    final circleId = controller.circles.keys.single;
    final centerId = controller.circles[circleId]!.centerPointId;
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(20, 10);
    final lineId = controller.lines.keys.single;
    controller.exitToSelectMode();

    await controller.handleCanvasTap(20, 3); // the Line, tapped first this time, well away from its midpoint's own snap zone
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4)); // the Circle

    await controller.addTangentConstraint();

    expect(controller.errorMessage, isNull);
    final created = controller.constraints.values.whereType<TangentConstraintDto>().single;
    expect(created.centerPointId, centerId);
    expect(created.lineId, lineId);
  });

  test('canApplyConstraint(concentric)/(equalRadius) are true for a Circle and an Arc selected together',
      () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(23, 0);
    await controller.handleCanvasTap(20, 3);
    controller.exitToSelectMode();

    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4)); // circle's edge
    final onRim = 3 * math.sqrt(0.5);
    await controller.handleCanvasTap(20 + onRim, onRim); // arc's rim, at 45 degrees

    expect(controller.selectionSet.length, 2);
    expect(controller.selectionSet.map((s) => s.kind).toSet(), {SelectionKind.circle, SelectionKind.arc});
    expect(controller.canApplyConstraint(ConstraintOptionType.concentric), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.equalRadius), isTrue);
  });

  test('addConcentricConstraint/addEqualRadiusConstraint chain N-1 constraints against the first '
      'selected entity when 3 Circles are selected', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(23, 0);
    await controller.handleCanvasTap(40, 0);
    await controller.handleCanvasTap(44, 0);
    controller.exitToSelectMode();
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));
    final firstCircleId = controller.selectionSet.single.id;
    await controller.handleCanvasTap(20 + 3 * math.cos(math.pi / 4), 3 * math.sin(math.pi / 4));
    await controller.handleCanvasTap(40 + 4 * math.cos(math.pi / 4), 4 * math.sin(math.pi / 4));

    final types = controller.availableConstraintOptions.map((o) => o.type).toSet();
    expect(types, {ConstraintOptionType.concentric, ConstraintOptionType.equalRadius});

    await controller.addConcentricConstraint();

    final created = controller.constraints.values.whereType<ConcentricConstraintDto>().toList();
    expect(created.length, 2);
    final firstCenterId = controller.circles[firstCircleId]!.centerPointId;
    for (final constraint in created) {
      expect({constraint.center1PointId, constraint.center2PointId}, contains(firstCenterId));
    }
  });

  // Bug fix (on-device feedback: "equal radius"/"concentric" should have a
  // glyph, like "equal length" does, so the user can see and select them):
  // both now render via SketchController.constraintOverlayItems - but an
  // EqualRadiusConstraint a shape tool auto-created internally (an Arc's
  // own end-Point tie, here) must stay hidden, the same "implicit
  // structure" rule EqualLength's own Polygon-edge tie already follows -
  // see isImplicitEqualRadiusTie's own doc comment.
  test('isImplicitEqualRadiusTie is true for an Arc\'s own internal end-radius tie, false for a '
      'user-created one between two Circles', () async {
    controller.selectDrawTool(SketchTool.arc);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    await controller.handleCanvasTap(0, 5);
    final arcInternalTie = controller.constraints.values.whereType<EqualRadiusConstraintDto>().single;
    expect(controller.isImplicitEqualRadiusTie(arcInternalTie), isTrue);
    expect(
      controller
          .constraintOverlayItems()
          .whereType<ConstraintLabelItem>()
          .any((i) => i.constraintId == arcInternalTie.id),
      isFalse,
    );

    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(20, 0);
    await controller.handleCanvasTap(25, 0);
    await controller.handleCanvasTap(40, 0);
    await controller.handleCanvasTap(43, 0);
    controller.exitToSelectMode();
    await controller.handleCanvasTap(20 + 5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));
    await controller.handleCanvasTap(40 + 3 * math.cos(math.pi / 4), 3 * math.sin(math.pi / 4));
    await controller.addEqualRadiusConstraint();
    final userCreated = controller.constraints.values
        .whereType<EqualRadiusConstraintDto>()
        .firstWhere((c) => c.id != arcInternalTie.id);

    expect(controller.isImplicitEqualRadiusTie(userCreated), isFalse);
    final overlayItem = controller.constraintOverlayItems().whereType<ConstraintLabelItem>().firstWhere(
          (i) => i.constraintId == userCreated.id,
        );
    expect(overlayItem.text, '=R');
  });

  // A Slot's own 2 "tie arc2's rim Points back to arc1" ties (see the Slot
  // tool's own creation test above - 4 EqualRadiusConstraintDto total, 2 of
  // this cross-centre shape) have genuinely *different* centre Points on
  // each side (arc1's own centre, arc2's own centre) - the same-centre
  // check above can't catch these, so isImplicitEqualRadiusTie also matches
  // by the two centres being exactly one Slot's own center1PointId/
  // center2PointId pair, tested directly here since building a real Slot
  // only exercises the *other* (same-centre) branch, both of a Slot's own
  // Arcs having their own internal end-radius tie too.
  test('isImplicitEqualRadiusTie is true for a Slot\'s own arc1<->arc2 cross-centre tie', () {
    controller.points['sc1'] = const SketchPointView(id: 'sc1', x: 0, y: 0);
    controller.points['sc2'] = const SketchPointView(id: 'sc2', x: 20, y: 0);
    controller.slots['s0'] = const SketchSlotView(
      id: 's0',
      center1PointId: 'sc1',
      center2PointId: 'sc2',
      centerlineId: 'cl',
      arc1Id: 'a1',
      arc2Id: 'a2',
      line1Id: 'l1',
      line2Id: 'l2',
      aPointId: 'a',
      bPointId: 'b',
      cPointId: 'c',
      dPointId: 'd',
    );
    const crossTie = EqualRadiusConstraintDto(
      id: 'cross',
      center1PointId: 'sc1',
      radius1PointId: 'rp1',
      center2PointId: 'sc2',
      radius2PointId: 'rp2',
    );

    expect(controller.isImplicitEqualRadiusTie(crossTie), isTrue);
  });

  test('canApplyConstraint is false for every wired type except Tangent when a Circle and a Line '
      'are selected', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(20, 10);
    await controller.handleCanvasTap(30, 10);
    controller.finishChain();
    controller.exitToSelectMode();

    // Off every cardinal axis - every Circle gets all four North/East/
    // South/West Points (see Sketch._add_cardinal_points).
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4)); // the circle's edge
    await controller.handleCanvasTap(23, 10.1); // the line, away from its midpoint

    expect(controller.selectionSet.length, 2);
    // Bug fix: Tangent used to be the one permanently `wired: false`
    // placeholder here - now wired for real, so it's the one exception to
    // this loop's own "nothing else applies" assertion.
    expect(controller.canApplyConstraint(ConstraintOptionType.tangent), isTrue);
    for (final type in ConstraintOptionType.values) {
      if (type == ConstraintOptionType.tangent) continue;
      expect(controller.canApplyConstraint(type), isFalse, reason: '$type');
    }
  });

  test('addCoincidentConstraint creates a CoincidentConstraint between the two selected Points '
      'and clears the selection set', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(3, 9);
    final pointA = controller.points.values.firstWhere((p) => p.x == 0 && p.y == 5).id;
    final pointB = controller.points.values.firstWhere((p) => p.x == 3 && p.y == 9).id;
    controller.exitToSelectMode();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(3, 9);

    await controller.addCoincidentConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    expect(controller.ribbonVisible, isFalse);
    final created = controller.constraints.values.whereType<CoincidentConstraintDto>().single;
    expect({created.pointAId, created.pointBId}, {pointA, pointB});
  });

  test('availableConstraintOptions offers pointOnLine (not coincident) for a Point+Line selection, '
      'regressing the bug where this row called createCoincidentConstraint with a Line id', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(3, 4);
    controller.exitToSelectMode();
    await controller.handleCanvasTap(3, 4); // the Point
    await controller.handleCanvasTap(8, 0.1); // the Line, away from its midpoint (snapRadius=0.2 would materialize a midpoint Point there) and endpoints

    expect(controller.selectionSet.map((s) => s.kind).toSet(), {SelectionKind.point, SelectionKind.line});
    final options = controller.availableConstraintOptions;
    expect(options.map((o) => o.type), [ConstraintOptionType.pointOnLine]);
    expect(options.single.wired, isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.coincident), isFalse);
  });

  test('addPointOnLineConstraint creates a PointOnLineConstraint regardless of which of the two '
      'was selected first', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    final lineId = controller.lines.keys.single;
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(3, 4);
    final pointId = controller.points.values.firstWhere((p) => p.x == 3 && p.y == 4).id;
    controller.exitToSelectMode();
    // Line selected first this time, Point second - the reverse order from
    // the row-shape test above, deliberately, since the two arguments have
    // fixed roles (unlike e.g. Coincident's interchangeable pair).
    await controller.handleCanvasTap(8, 0.1); // away from the midpoint snap zone
    await controller.handleCanvasTap(3, 4);

    await controller.addPointOnLineConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    final created = controller.constraints.values.whereType<PointOnLineConstraintDto>().single;
    expect(created.pointId, pointId);
    expect(created.lineId, lineId);
  });

  test('availableConstraintOptions offers pointOnCircle for a Point+Circle selection', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(20, 20);
    controller.exitToSelectMode();
    await controller.handleCanvasTap(20, 20); // the Point
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4)); // the Circle's edge

    expect(controller.selectionSet.map((s) => s.kind).toSet(), {SelectionKind.point, SelectionKind.circle});
    final options = controller.availableConstraintOptions;
    expect(options.map((o) => o.type), [ConstraintOptionType.pointOnCircle]);
    expect(options.single.wired, isTrue);
  });

  test('addPointOnCircleConstraint creates a PointOnCircleConstraint with the Circle\'s own '
      'centre/radius Point ids', () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(5, 0);
    final circleId = controller.circles.keys.single;
    final centerId = controller.circles[circleId]!.centerPointId;
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(20, 20);
    final pointId = controller.points.values.firstWhere((p) => p.x == 20 && p.y == 20).id;
    controller.exitToSelectMode();
    await controller.handleCanvasTap(5 * math.cos(math.pi / 4), 5 * math.sin(math.pi / 4));
    await controller.handleCanvasTap(20, 20);

    await controller.addPointOnCircleConstraint();

    expect(controller.errorMessage, isNull);
    final created = controller.constraints.values.whereType<PointOnCircleConstraintDto>().single;
    expect(created.pointId, pointId);
    expect(created.circleOrArcId, circleId);
    expect(created.centerPointId, centerId);
  });

  test('availableFixToggles/fixSelected/unfixSelected: Fix a Line, then Unfix it', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    final line = controller.lines.values.single;
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1); // select the Line, away from its midpoint snap zone

    expect(controller.availableFixToggles, (showFix: true, showUnfix: false));
    await controller.fixSelected();

    expect(controller.errorMessage, isNull);
    final fixed = controller.constraints.values.whereType<FixedConstraintDto>().single;
    expect(fixed.pointIds.toSet(), {line.startPointId, line.endPointId});

    // Re-select the now-fixed Line and confirm the toggle flips - this also
    // exercises that _lockedPointIds (refreshed from PointResponse.is_locked
    // by _solveAndTrackDof, which fixSelected calls) now reports both of the
    // Line's own endpoints as locked, since availableFixToggles reads that
    // same set.
    await controller.handleCanvasTap(8, 0.1);
    expect(controller.availableFixToggles, (showFix: false, showUnfix: true));
    await controller.unfixSelected();

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<FixedConstraintDto>(), isEmpty);
    await controller.handleCanvasTap(8, 0.1);
    expect(controller.availableFixToggles, (showFix: true, showUnfix: false));
  });

  test(
      'bug fix (on-device feedback: "when I drop a point on the origin/another point a coincident '
      'constraint is created... the problem is I can\'t see the constraint label - as it\'s a '
      'grounding constraint the user may want to delete it, so it should be visible"): '
      'dimensionLabelAt finds a CoincidentConstraint\'s own label nudged away from the shared '
      'Point, not sitting exactly on top of it', () {
    controller.points['p2'] = const SketchPointView(id: 'p2', x: 3, y: 4);
    controller.points['p3'] = const SketchPointView(id: 'p3', x: 3, y: 4); // exactly coincident with p2
    controller.constraints['c0'] = const CoincidentConstraintDto(id: 'c0', pointAId: 'p2', pointBId: 'p3');

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // p2/p3 both project to screen (460, 220) - the fixed (14, -14) nudge
    // moves the badge to (474, 206), off the Point marker itself.
    expect(dimensionLabelAt(controller, transform, const Offset(460, 220), 5), isNull);
    expect(dimensionLabelAt(controller, transform, const Offset(474, 206), 5), 'c0');
  });

  test('dimensionLabelAt finds a ConcentricConstraint\'s own label at the midpoint between the two '
      'centre Points', () {
    controller.points['p1'] = const SketchPointView(id: 'p1', x: 0, y: 0);
    controller.points['p2'] = const SketchPointView(id: 'p2', x: 6, y: 0);
    controller.constraints['c0'] = const ConcentricConstraintDto(
      id: 'c0',
      entity1Id: 'e1',
      entity2Id: 'e2',
      center1PointId: 'p1',
      center2PointId: 'p2',
    );

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // Midpoint (3, 0) projects to screen (400 + 60, 300) = (460, 300).
    expect(dimensionLabelAt(controller, transform, const Offset(460, 300), 5), 'c0');
  });

  // Bug fix (on-device feedback: "equal radius"/"concentric" should have a
  // glyph, like "equal length" does, so the user can see and select it to
  // see its affected entities and delete it) - covers the actual
  // canvas-level hit-test (dimensionLabelAt), not just
  // constraintOverlayItems (the 3D-embedded sketcher's own separate glyph
  // list, covered by the isImplicitEqualRadiusTie test above). An implicit
  // (same-centre-Point-on-both-sides) EqualRadiusConstraint - the shape an
  // Arc's own internal end-radius tie always has - must stay unhittable,
  // same as it stays unpainted (see isImplicitEqualRadiusTie's own doc
  // comment).
  test('dimensionLabelAt finds a user-created EqualRadiusConstraint\'s own label, but not an '
      'implicit same-centre one (an Arc\'s own internal end-radius tie)', () {
    controller.points['p1'] = const SketchPointView(id: 'p1', x: 0, y: 0);
    controller.points['r1'] = const SketchPointView(id: 'r1', x: 5, y: 0);
    controller.points['r2'] = const SketchPointView(id: 'r2', x: 0, y: 5);
    controller.constraints['implicit'] = const EqualRadiusConstraintDto(
      id: 'implicit',
      center1PointId: 'p1',
      radius1PointId: 'r1',
      center2PointId: 'p1', // same centre Point on both sides - Arc's own internal tie shape
      radius2PointId: 'r2',
    );
    controller.points['q1'] = const SketchPointView(id: 'q1', x: 20, y: 0);
    controller.points['q2'] = const SketchPointView(id: 'q2', x: 26, y: 0);
    controller.constraints['user'] = const EqualRadiusConstraintDto(
      id: 'user',
      center1PointId: 'p1',
      radius1PointId: 'r1',
      center2PointId: 'q1',
      radius2PointId: 'q2',
    );

    const transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(400, 300));
    // The implicit tie's own midpoint (both centres at (0,0)) projects to
    // screen (400, 300) - unhittable there even though a genuine
    // user-created tie at that exact position would be.
    expect(dimensionLabelAt(controller, transform, const Offset(400, 300), 5), isNull);
    // The user tie's own midpoint ((0+20)/2, 0) = (10, 0) projects to
    // screen (400 + 200, 300) = (600, 300).
    expect(dimensionLabelAt(controller, transform, const Offset(600, 300), 5), 'user');
  });

  test('the origin is selectable so a Point can be constrained Coincident to it', () async {
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(3, 9);
    final pointB = controller.points.values.firstWhere((p) => p.x == 3 && p.y == 9).id;
    controller.exitToSelectMode();

    await controller.handleCanvasTap(0, 0); // the origin
    expect(controller.selection!.kind, SelectionKind.point);
    expect(controller.selection!.id, controller.originPointId);

    await controller.handleCanvasTap(3, 9); // adds the second Point to the selection

    await controller.addCoincidentConstraint();

    expect(controller.errorMessage, isNull);
    final created = controller.constraints.values.whereType<CoincidentConstraintDto>().single;
    expect({created.pointAId, created.pointBId}, {controller.originPointId, pointB});
  });

  test('dragTargetPointIdAt never offers the origin\'s own real point as a drag target, even '
      'under-constrained', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0); // chain start
    final startId = controller.chainFirstPointId;
    backend.dof = 1;
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    controller.exitToSelectMode();

    expect(controller.isUnderConstrained, isTrue);
    // Bug fix (on-device feedback: "no entity should be able to use the
    // origin point as one of its points"): the chain's own start Point is
    // now a new, distinct Point coincident with the origin (see
    // SketchController._pointIdAt's own doc comment), not the origin's own
    // id - so it *is* now a legitimate drag target (that's the whole point
    // of decoupling it), unlike the origin's own real point, which never is.
    expect(controller.dragTargetPointIdAt(0, 0, 1), startId);
    expect(controller.dragTargetPointIdAt(0, 0, 1), isNot(controller.originPointId));
  });

  group('conflict rule (parity plan S1): a constraint the solve refuses is taken straight back out', () {
    Future<void> twoLines({double endY = 6}) async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      await controller.handleCanvasTap(0, 5);
      await controller.handleCanvasTap(10, endY);
      controller.finishChain();
    }

    test('a relation (Parallel) the solve refuses is deleted again, with the reason, and leaves no undo step', () async {
      await twoLines();
      controller.exitToSelectMode();
      await controller.handleCanvasTap(8, 0.1);
      await controller.handleCanvasTap(8, 5.8);
      final depth = controller.undoDepth;

      backend.converged = false;
      await controller.addParallelConstraint();

      expect(controller.constraints.values.whereType<ParallelConstraintDto>(), isEmpty);
      expect(backend.constraints.values.where((c) => c['type'] == 'parallel'), isEmpty);
      expect(controller.errorMessage, contains("can't satisfy that constraint"));
      expect(controller.undoDepth, depth);
    });

    test('a relation the solve accepts is kept, with its undo step', () async {
      await twoLines();
      controller.exitToSelectMode();
      await controller.handleCanvasTap(8, 0.1);
      await controller.handleCanvasTap(8, 5.8);
      final depth = controller.undoDepth;

      await controller.addParallelConstraint();

      expect(controller.constraints.values.whereType<ParallelConstraintDto>(), hasLength(1));
      expect(controller.errorMessage, isNull);
      expect(controller.undoDepth, depth + 1);
    });

    test('Horizontal from the ribbon is taken back too', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 3);
      controller.finishChain();
      controller.exitToSelectMode();
      await controller.handleCanvasTap(8, 2.4);
      final depth = controller.undoDepth;

      backend.converged = false;
      await controller.addHorizontalConstraint();

      expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), isEmpty);
      expect(controller.errorMessage, isNotNull);
      expect(controller.undoDepth, depth);
    });

    test('a new dimension the solve refuses is deleted again and the message says dimension', () async {
      await twoLines(endY: 5);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 0.1);
      await controller.handleCanvasTap(8, 5.1);
      final depth = controller.undoDepth;

      backend.converged = false;
      await controller.confirmGhostValue('lineDistance', 7.0);

      expect(controller.constraints.values.whereType<LineDistanceConstraintDto>(), isEmpty);
      expect(controller.errorMessage, contains("can't satisfy that dimension"));
      expect(controller.undoDepth, depth);
    });

    test('a line length the solve refuses is deleted again', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 0.1);
      final depth = controller.undoDepth;

      backend.converged = false;
      await controller.confirmGhostValue('length', 25.0);

      expect(controller.constraints.values.whereType<DistanceConstraintDto>(), isEmpty);
      expect(controller.errorMessage, isNotNull);
      expect(controller.undoDepth, depth);
    });

    test('an inferred relation made while drawing is taken back, but the line stays', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      controller.moveCursorToSketchPoint(10, 0.1);
      expect(controller.activeLineInference?.kind, LineInferenceKind.horizontal);
      final depth = controller.undoDepth;

      backend.converged = false;
      await controller.handleCanvasTap(10, 0.1);

      expect(controller.lines, hasLength(1));
      expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), isEmpty);
      expect(controller.errorMessage, isNotNull);
      final undoneConstraintEntries = controller.undoDepth - depth;
      // The line's own steps are there; none of them is the (taken back) Horizontal's: undoing them all leaves nothing to delete twice.
      while (controller.canUndo) {
        await controller.undo();
      }
      expect(controller.errorMessage, isNull, reason: 'undoing never meets a stale delete ($undoneConstraintEntries steps)');
      expect(controller.lines, isEmpty);
    });

    test('an inferred relation the solve accepts is kept', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      controller.moveCursorToSketchPoint(10, 0.1);
      await controller.handleCanvasTap(10, 0.1);

      expect(controller.constraints.values.whereType<HorizontalConstraintDto>(), hasLength(1));
      expect(controller.errorMessage, isNull);
    });

    test('a conflict that appears later (a changed value) is kept, not taken back', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 0.1);
      await controller.confirmGhostValue('length', 25.0);
      final dimension = controller.constraints.values.whereType<DistanceConstraintDto>().single;

      backend.converged = false;
      backend.solverReportedFailedConstraintIds = [dimension.id];
      await controller.handleCanvasTap(8, 0.1);
      await controller.confirmGhostValue('length', 30.0);

      expect(controller.constraints.values.whereType<DistanceConstraintDto>(), hasLength(1));
      expect(controller.errorMessage, isNull);
      expect(controller.backendFlaggedOverConstrainedPointIds, isNotEmpty, reason: 'its geometry goes red');
    });

    test('a sketch that already fails keeps a new constraint the solver does not blame', () async {
      await twoLines();
      backend.converged = false;
      backend.solverReportedFailedConstraintIds = ['somebody-else'];
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 20);
      await controller.handleCanvasTap(10, 28);
      controller.finishChain();
      controller.exitToSelectMode();
      await controller.handleCanvasTap(8, 0.1);
      await controller.handleCanvasTap(8, 5.8);

      await controller.addParallelConstraint();

      expect(controller.constraints.values.whereType<ParallelConstraintDto>(), hasLength(1));
      expect(controller.errorMessage, isNull);
    });
  });

  group('reference dimensions of the part D kinds (parity plan S1)', () {
    test('a line offers an angle to the horizontal, and adding it asks the backend for exactly that kind', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 3);
      controller.finishChain();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 2.4);

      expect(controller.referenceDimensionKinds, ['distance', 'horizontal', 'vertical', 'horizontal_angle']);
      expect(await controller.addReferenceDimension('horizontal_angle'), isTrue);
      expect(backend.referenceDimensions.values.single['kind'], 'horizontal_angle');
    });

    test('a circle and a Point offer minimum / maximum distance whichever was picked first', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 0);
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(20, 20);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(20, 20); // the Point
      await controller.handleCanvasTap(-3.5355, 3.5355); // the circle's rim, away from its Points
      expect(controller.referenceDimensionKinds, ['min_distance', 'max_distance']);
      expect(await controller.addReferenceDimension('min_distance'), isTrue);
      expect(backend.referenceDimensions.values.single['kind'], 'min_distance');
      expect([for (final r in backend.referenceDimensions.values.single['refs'] as List) r['type']], ['point', 'circle']);
    });
  });

  test('addParallelConstraint creates a ParallelConstraint between the two selected Lines and '
      'clears the selection set', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 6);
    controller.finishChain();
    final lineIds = controller.lines.keys.toSet();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1); // first line, away from its midpoint (5, 0)
    await controller.handleCanvasTap(8, 5.8); // second line, away from its midpoint (5, 5.5)

    await controller.addParallelConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    expect(controller.ribbonVisible, isFalse);
    final created = controller.constraints.values.whereType<ParallelConstraintDto>().single;
    expect({created.line1Id, created.line2Id}, lineIds);
  });

  test('addPerpendicularConstraint creates a PerpendicularConstraint between the two selected '
      'Lines and clears the selection set', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(3, 3);
    await controller.handleCanvasTap(5, 9);
    controller.finishChain();
    final lineIds = controller.lines.keys.toSet();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(3.5, 4.5); // second line, away from its midpoint (4, 6)

    await controller.addPerpendicularConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    expect(controller.ribbonVisible, isFalse);
    final created = controller.constraints.values.whereType<PerpendicularConstraintDto>().single;
    expect({created.line1Id, created.line2Id}, lineIds);
  });

  test('addEqualLengthConstraint creates an EqualLengthConstraint between the two selected Lines '
      'and clears the selection set', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(0, 8);
    controller.finishChain();
    final lineIds = controller.lines.keys.toSet();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1);
    // Second line, away from both its midpoint (0, 6.5) and its own
    // endpoints (0, 5)/(0, 8) - (0.1, 7.5) used to land within
    // pointHitRadiusMultiplier's widened radius of the (0, 8) endpoint,
    // selecting that Point instead of the Line.
    await controller.handleCanvasTap(0.15, 7.1);

    await controller.addEqualLengthConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    expect(controller.ribbonVisible, isFalse);
    final created = controller.constraints.values.whereType<EqualLengthConstraintDto>().single;
    expect({created.line1Id, created.line2Id}, lineIds);
  });

  test('addCollinearConstraint creates a CollinearConstraint between the two selected Lines and '
      'clears the selection set', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(2, 3);
    await controller.handleCanvasTap(8, 3);
    controller.finishChain();
    final lineIds = controller.lines.keys.toSet();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1); // first line, away from its midpoint (5, 0)
    // Second line, away from its midpoint (5, 3) - (5, 3.1) used to land
    // within snapRadius of that midpoint, materializing a new Point there
    // (see _resolveSelectableAt/_nearestLineMidpointId) instead of
    // selecting the Line itself.
    await controller.handleCanvasTap(6.5, 3.1);

    await controller.addCollinearConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    expect(controller.ribbonVisible, isFalse);
    final created = controller.constraints.values.whereType<CollinearConstraintDto>().single;
    expect({created.line1Id, created.line2Id}, lineIds);
  });

  test('addCoincidentConstraint is a no-op when the current selection set is not a valid '
      'Coincident shape', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 6);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1); // two Lines, not two Points
    await controller.handleCanvasTap(8, 5.8);
    // Bug fix: the first Line's own start Point at (0, 0) already created
    // one real CoincidentConstraint tying it to the origin (see
    // SketchController._pointIdAt's own doc comment) - the no-op below
    // must add no more than that.
    final coincidentCountBefore = controller.constraints.values.whereType<CoincidentConstraintDto>().length;
    expect(coincidentCountBefore, 1);

    await controller.addCoincidentConstraint();

    expect(controller.constraints.values.whereType<CoincidentConstraintDto>().length, coincidentCountBefore);
    expect(controller.selectionSet.length, 2); // left untouched by the no-op
  });

  test('applyConstraintOption(collinear) dispatches to addCollinearConstraint', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(2, 3);
    await controller.handleCanvasTap(8, 3);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1);
    // Away from the second line's midpoint (5, 3) - see the identical fix
    // in addCollinearConstraint's own test above.
    await controller.handleCanvasTap(6.5, 3.1);

    await controller.applyConstraintOption(ConstraintOptionType.collinear);

    expect(controller.errorMessage, isNull);
    expect(controller.constraints.values.whereType<CollinearConstraintDto>().length, 1);
  });

  // On-device feedback: Equal/Collinear used to require exactly 2 selected
  // Lines - selecting a 3rd offered neither. Both generalize to N lines by
  // chaining pairwise against the first selected Line.
  test('availableConstraintOptions offers Equal/Collinear (not Parallel/Perpendicular) for 3 '
      'selected Lines', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(0, 8);
    controller.finishChain();
    await controller.handleCanvasTap(2, 20);
    await controller.handleCanvasTap(9, 20);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(0.15, 7.1); // away from (0, 8)'s hit radius, see tests above
    await controller.handleCanvasTap(5, 20.1);

    final types = controller.availableConstraintOptions.map((o) => o.type).toSet();

    expect(types, {ConstraintOptionType.equalLength, ConstraintOptionType.collinear});
    expect(controller.canApplyConstraint(ConstraintOptionType.equalLength), isTrue);
    expect(controller.canApplyConstraint(ConstraintOptionType.collinear), isTrue);
  });

  test('addEqualLengthConstraint chains N-1 EqualLengthConstraints against the first selected '
      'Line when 3 Lines are selected, and undoes as a single step', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(0, 8);
    controller.finishChain();
    await controller.handleCanvasTap(2, 20);
    await controller.handleCanvasTap(9, 20);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1);
    final firstLineId = (controller.selectionSet.single).id;
    await controller.handleCanvasTap(0.15, 7.1);
    await controller.handleCanvasTap(5, 20.1);

    await controller.addEqualLengthConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    final created = controller.constraints.values.whereType<EqualLengthConstraintDto>().toList();
    expect(created.length, 2);
    for (final constraint in created) {
      expect({constraint.line1Id, constraint.line2Id}, contains(firstLineId));
    }

    await controller.undo();

    expect(controller.constraints.values.whereType<EqualLengthConstraintDto>(), isEmpty);
  });

  test('addCollinearConstraint chains N-1 CollinearConstraints against the first selected Line '
      'when 3 Lines are selected', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(2, 3);
    await controller.handleCanvasTap(8, 3);
    controller.finishChain();
    await controller.handleCanvasTap(2, 40);
    await controller.handleCanvasTap(9, 40);
    controller.finishChain();
    controller.exitToSelectMode();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(6.5, 3.1);
    // Third line's midpoint is (5.5, 40), not (5, 40) - matches the same
    // asymmetric-endpoints pattern the two tests above already use, so
    // this tap doesn't land on/near the midpoint and snap-select a Point
    // there instead of the Line (see the identical fix's own comment on
    // addEqualLengthConstraint's sibling test above).
    await controller.handleCanvasTap(5, 40.1);

    await controller.addCollinearConstraint();

    expect(controller.errorMessage, isNull);
    expect(controller.selectionSet, isEmpty);
    expect(controller.constraints.values.whereType<CollinearConstraintDto>().length, 2);
  });

  // --- Stage 23g/23h: marquee selection and the Selected Entities list ------

  test('hasEntityNear is true near existing geometry and false on truly empty canvas', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(10, 10);
    await controller.handleCanvasTap(20, 10);
    controller.finishChain();
    controller.exitToSelectMode();

    expect(controller.hasEntityNear(10, 10, 1), isTrue);
    expect(controller.hasEntityNear(500, 500, 1), isFalse);
  });

  test('hasEntityNear is true near the origin Point even though it is never selectable',
      () async {
    expect(controller.hasEntityNear(0, 0, 1), isTrue);
  });

  test('selectInRect selects a Line and its endpoints when fully inside the rect, and excludes '
      'a Line that falls outside it', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(5, 5);
    await controller.handleCanvasTap(15, 5);
    controller.finishChain();
    final insideLine = controller.lines.values.first;
    await controller.handleCanvasTap(50, 50);
    await controller.handleCanvasTap(60, 50);
    controller.finishChain();
    final outsideLine = controller.lines.values.last;
    controller.exitToSelectMode();

    controller.selectInRect(const Rect.fromLTRB(4, 4, 16, 6));

    final selectedIds = controller.selectionSet.map((s) => s.id).toSet();
    expect(selectedIds, contains(insideLine.id));
    expect(selectedIds, isNot(contains(outsideLine.id)));
    expect(
      controller.selectionSet.where((s) => s.kind == SelectionKind.point).length,
      2, // the inside Line's two endpoints
    );
    expect(controller.ribbonVisible, isTrue);
  });

  test('selectInRect never selects the origin Point even when the rect contains it', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(50, 50);
    await controller.handleCanvasTap(60, 50);
    controller.finishChain();
    controller.exitToSelectMode();

    controller.selectInRect(const Rect.fromLTRB(-1, -1, 1, 1));

    expect(controller.selectionSet, isEmpty);
    expect(controller.ribbonVisible, isFalse);
  });

  test('selectInRect selects a Circle only once its full bounding box is inside the rect',
      () async {
    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(30, 30); // center
    await controller.handleCanvasTap(35, 30); // radius point - radius 5
    final circle = controller.circles.values.first;
    controller.exitToSelectMode();

    controller.selectInRect(const Rect.fromLTRB(40, 40, 60, 60)); // misses the circle entirely
    expect(controller.selectionSet.any((s) => s.kind == SelectionKind.circle), isFalse);

    controller.selectInRect(const Rect.fromLTRB(20, 20, 40, 40)); // fully contains it
    expect(
      controller.selectionSet,
      contains(predicate<SketchSelection>((s) => s.kind == SelectionKind.circle && s.id == circle.id)),
    );
  });

  group('cancelling a draw tool takes back the Points it placed but no entity uses yet', () {
    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    // One tap places the first Point of each of these; the tool then waits for more.
    final tools = <SketchTool, List<(double, double)>>{
      SketchTool.line: [(5, 5)],
      SketchTool.rectangle: [(5, 5)],
      SketchTool.circle: [(5, 5)],
      SketchTool.arc: [(5, 5), (15, 5)],
      SketchTool.polygon: [(5, 5)],
      SketchTool.slot: [(5, 5)],
      SketchTool.ellipse: [(5, 5)],
      SketchTool.ellipseArc: [(5, 5)],
      SketchTool.spline: [(5, 5), (15, 15)],
    };

    for (final MapEntry(key: tool, value: taps) in tools.entries) {
      test('${tool.name}: Esc (exit to select) leaves no loose Point and nothing to undo', () async {
        final pointsBefore = controller.points.length;
        controller.selectDrawTool(tool);
        for (final (x, y) in taps) {
          await controller.handleCanvasTap(x, y);
        }
        expect(controller.points.length, greaterThan(pointsBefore), reason: 'the tap placed a Point');
        controller.exitToSelectMode();
        await settle();
        expect(controller.points.length, pointsBefore);
        expect(controller.canUndo, isFalse);
      });
    }

    test('switching to another tool takes them back too', () async {
      final pointsBefore = controller.points.length;
      controller.selectDrawTool(SketchTool.rectangle);
      await controller.handleCanvasTap(5, 5);
      controller.selectDrawTool(SketchTool.circle);
      await settle();
      expect(controller.points.length, pointsBefore);
    });

    test('ending a chain with no line drawn takes the start Point back; a drawn line keeps its Points', () async {
      final pointsBefore = controller.points.length;
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(5, 5);
      controller.finishChain();
      await settle();
      expect(controller.points.length, pointsBefore);

      await controller.handleCanvasTap(5, 5);
      await controller.handleCanvasTap(15, 5);
      controller.finishChain();
      controller.exitToSelectMode();
      await settle();
      expect(controller.lines.length, 1);
      expect(controller.points.length, pointsBefore + 2);
    });

    test('a finished rectangle keeps its corners when the tool is left afterwards', () async {
      controller.selectDrawTool(SketchTool.rectangle);
      await controller.handleCanvasTap(5, 5);
      await controller.handleCanvasTap(25, 15);
      final pointsAfter = controller.points.length;
      final linesAfter = controller.lines.length;
      expect(linesAfter, greaterThanOrEqualTo(4));
      controller.exitToSelectMode();
      await settle();
      expect(controller.points.length, pointsAfter);
      expect(controller.lines.length, linesAfter);
    });

    test('a Point the user placed earlier is not taken back when a tool starts on it and is cancelled', () async {
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(5, 5);
      final pointsWithOne = controller.points.length;
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(5, 5); // snaps onto the existing Point
      controller.exitToSelectMode();
      await settle();
      expect(controller.points.length, pointsWithOne);
    });

    test('points left over from a deleted entity are not mistaken for a cancelled tool\'s', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(5, 5);
      await controller.handleCanvasTap(15, 5);
      controller.finishChain();
      controller.exitToSelectMode();
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: controller.lines.keys.single));
      await controller.deleteSelected();
      final loose = controller.points.length;
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(50, 50);
      controller.exitToSelectMode();
      await settle();
      expect(controller.points.length, loose, reason: 'only the circle\'s own centre goes');
    });
  });

  group('desktop input D4: a right click selects what is under it unless it is already selected', () {
    Future<(SketchLineView, SketchLineView)> placeTwoLines() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(5, 5);
      await controller.handleCanvasTap(15, 5);
      controller.finishChain();
      final first = controller.lines.values.first;
      await controller.handleCanvasTap(50, 50);
      await controller.handleCanvasTap(60, 50);
      controller.finishChain();
      final second = controller.lines.values.last;
      controller.exitToSelectMode();
      return (first, second);
    }

    Set<String> selectedLineIds() => {
          for (final s in controller.selectionSet)
            if (s.kind == SelectionKind.line) s.id,
        };

    test('an unselected entity replaces the selection and the click rule is left as it was', () async {
      final (first, second) = await placeTwoLines();
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: second.id));
      expect(selectedLineIds(), {second.id});

      controller.selectClick = SelectClick.touch;
      controller.moveCursorToSketchPoint(10, 5);
      final hit = controller.selectUnderCursorForContextMenu();
      expect(hit?.id, first.id);
      expect(selectedLineIds(), {first.id}, reason: 'a right click on something unselected replaces the selection');
      expect(controller.selectClick, SelectClick.touch);
    });

    test('an entity already in the selection keeps the whole selection', () async {
      final (first, second) = await placeTwoLines();
      controller.selectInRect(const Rect.fromLTRB(0, 0, 100, 100), crossing: true);

      controller.moveCursorToSketchPoint(55, 50);
      final hit = controller.selectUnderCursorForContextMenu();
      expect(hit?.id, second.id);
      expect(selectedLineIds(), {first.id, second.id});
    });

    test('empty canvas returns null and leaves the selection alone', () async {
      final (first, _) = await placeTwoLines();
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: first.id));

      controller.moveCursorToSketchPoint(200, 200);
      expect(controller.selectUnderCursorForContextMenu(), isNull);
      expect(selectedLineIds(), {first.id});
    });
  });

  group('desktop input D2: crossing / additive box select and mouse click rules', () {
    Future<(SketchLineView, SketchLineView)> placeTwoLines() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(5, 5);
      await controller.handleCanvasTap(15, 5);
      controller.finishChain();
      final first = controller.lines.values.first;
      await controller.handleCanvasTap(50, 50);
      await controller.handleCanvasTap(60, 50);
      controller.finishChain();
      final second = controller.lines.values.last;
      controller.exitToSelectMode();
      return (first, second);
    }

    bool selected(SelectionKind kind, String id) => controller.selectionSet.any((s) => s.kind == kind && s.id == id);

    test('a crossing box picks a Line it only partly covers; a window box does not', () async {
      final (line, _) = await placeTwoLines();
      const box = Rect.fromLTRB(8, 0, 12, 10); // the middle of the first Line only

      controller.selectInRect(box);
      expect(selected(SelectionKind.line, line.id), isFalse);

      controller.selectInRect(box, crossing: true);
      expect(selected(SelectionKind.line, line.id), isTrue);
      expect(controller.ribbonVisible, isTrue);
    });

    test('a crossing box picks a Circle whose rim it touches, not one it misses', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(30, 30);
      await controller.handleCanvasTap(35, 30); // radius 5
      final circle = controller.circles.values.single;
      controller.exitToSelectMode();

      controller.selectInRect(const Rect.fromLTRB(34, 28, 40, 32), crossing: true); // over the rim at (35, 30)
      expect(selected(SelectionKind.circle, circle.id), isTrue);

      controller.selectInRect(const Rect.fromLTRB(29, 29, 31, 31), crossing: true); // inside, off the rim
      expect(selected(SelectionKind.circle, circle.id), isFalse);
    });

    test("a crossing box follows an Arc's counter-clockwise sweep", () async {
      controller.selectDrawTool(SketchTool.arc);
      await controller.handleCanvasTap(0, 0); // centre
      await controller.handleCanvasTap(10, 0); // start
      await controller.handleCanvasTap(0, 10); // end - a quarter arc through (7.07, 7.07)
      final arc = controller.arcs.values.single;
      controller.exitToSelectMode();

      controller.selectInRect(const Rect.fromLTRB(6, 6, 8, 8), crossing: true);
      expect(selected(SelectionKind.arc, arc.id), isTrue);

      // The same spot in the opposite quadrant is on the full circle but not the arc.
      controller.selectInRect(const Rect.fromLTRB(-8, -8, -6, -6), crossing: true);
      expect(selected(SelectionKind.arc, arc.id), isFalse);
    });

    test('an additive box keeps what was already selected', () async {
      final (first, second) = await placeTwoLines();
      controller.selectInRect(const Rect.fromLTRB(4, 4, 16, 6));
      expect(selected(SelectionKind.line, first.id), isTrue);

      controller.selectInRect(const Rect.fromLTRB(49, 49, 61, 51), additive: true);
      expect(selected(SelectionKind.line, first.id), isTrue);
      expect(selected(SelectionKind.line, second.id), isTrue);

      controller.selectInRect(const Rect.fromLTRB(49, 49, 61, 51));
      expect(selected(SelectionKind.line, first.id), isFalse, reason: 'a plain box replaces');
    });

    test('a plain mouse click replaces; Ctrl+click toggles; Ctrl+click on blank keeps', () async {
      final (first, second) = await placeTwoLines();

      controller.selectClick = SelectClick.replace;
      await controller.handleCanvasTap(8, 5);
      expect(selected(SelectionKind.line, first.id), isTrue);
      await controller.handleCanvasTap(53, 50);
      expect(selected(SelectionKind.line, second.id), isTrue);
      expect(selected(SelectionKind.line, first.id), isFalse, reason: 'a plain click replaces');

      controller.selectClick = SelectClick.toggle;
      await controller.handleCanvasTap(8, 5);
      expect(selected(SelectionKind.line, first.id), isTrue);
      expect(selected(SelectionKind.line, second.id), isTrue, reason: 'Ctrl+click adds');
      await controller.handleCanvasTap(53, 50);
      expect(selected(SelectionKind.line, second.id), isFalse, reason: 'Ctrl+click removes');
      await controller.handleCanvasTap(30, 30); // blank
      expect(selected(SelectionKind.line, first.id), isTrue, reason: 'Ctrl+click on blank keeps');

      controller.selectClick = SelectClick.replace;
      await controller.handleCanvasTap(30, 30); // blank
      expect(controller.selectionSet, isEmpty, reason: 'a plain click on blank clears');
      expect(controller.ribbonVisible, isFalse);
    });

    test('the touch rule is unchanged: each tap adds while the flyout is open', () async {
      final (first, second) = await placeTwoLines();
      expect(controller.selectClick, SelectClick.touch);
      await controller.handleCanvasTap(8, 5);
      await controller.handleCanvasTap(53, 50);
      await controller.handleCanvasTap(8, 5); // again - stays selected
      expect(selected(SelectionKind.line, first.id), isTrue);
      expect(selected(SelectionKind.line, second.id), isTrue);
    });
  });

  test('deselect removes one entity from a multi-selection and closes the ribbon once the last '
      'one is removed', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(5, 5);
    await controller.handleCanvasTap(15, 5);
    controller.finishChain();
    await controller.handleCanvasTap(5, 50);
    await controller.handleCanvasTap(15, 50);
    controller.finishChain();
    controller.exitToSelectMode();
    controller.selectInRect(const Rect.fromLTRB(0, 0, 20, 60));
    expect(controller.selectionSet.length, greaterThanOrEqualTo(2));
    final toRemove = controller.selectionSet.first;

    controller.deselect(toRemove);

    expect(controller.selectionSet.any((s) => s.sameAs(toRemove)), isFalse);
    expect(controller.ribbonVisible, isTrue);

    for (final remaining in List<SketchSelection>.from(controller.selectionSet)) {
      controller.deselect(remaining);
    }
    expect(controller.selectionSet, isEmpty);
    expect(controller.ribbonVisible, isFalse);
  });

  test('selectionLabel names Lines, Points and Circles by creation order, excluding the origin '
      'Point from Point numbering', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(5, 5);
    await controller.handleCanvasTap(15, 5);
    controller.finishChain();
    final line = controller.lines.values.first;
    final linePoints = controller.points.values.where((p) => p.x != 0 || p.y != 0).toList();

    controller.selectDrawTool(SketchTool.circle);
    await controller.handleCanvasTap(30, 30);
    await controller.handleCanvasTap(35, 30);
    final circle = controller.circles.values.first;
    controller.exitToSelectMode();

    expect(
      controller.selectionLabel(SketchSelection(kind: SelectionKind.line, id: line.id)),
      'Line 1',
    );
    expect(
      controller.selectionLabel(SketchSelection(kind: SelectionKind.point, id: linePoints.first.id)),
      'Point 1',
    );
    expect(
      controller.selectionLabel(SketchSelection(kind: SelectionKind.circle, id: circle.id)),
      'Circle 1',
    );
  });

  test('degenerateConstraintPointIds flags a Line carrying both a Vertical and a Horizontal '
      'Constraint', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    final line = controller.lines.values.single;
    controller.exitToSelectMode();

    await controller.handleCanvasTap(2, 1); // the line, away from its midpoint (5, 2.5)
    await controller.addVerticalConstraint();
    await controller.handleCanvasTap(2, 1);
    await controller.addHorizontalConstraint();

    expect(controller.degenerateConstraintPointIds, {line.startPointId, line.endPointId});
    expect(controller.isPointForcedOverConstrained(line.startPointId), isTrue);
    expect(controller.isPointForcedOverConstrained(line.endPointId), isTrue);
    expect(controller.beginPointDrag(line.startPointId), isFalse);
  });

  test('degenerateConstraintPointIds flags a Line pair carrying both a Parallel and a '
      'Perpendicular Constraint between them', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 0);
    controller.finishChain();
    await controller.handleCanvasTap(0, 5);
    await controller.handleCanvasTap(10, 6);
    controller.finishChain();
    final lines = controller.lines.values.toList();
    final expectedIds = {
      for (final line in lines) ...[line.startPointId, line.endPointId],
    };
    controller.exitToSelectMode();

    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.8);
    await controller.addParallelConstraint();
    await controller.handleCanvasTap(8, 0.1);
    await controller.handleCanvasTap(8, 5.8);
    await controller.addPerpendicularConstraint();

    expect(controller.degenerateConstraintPointIds, expectedIds);
  });

  test('degenerateConstraintPointIds is empty for a Line with only a Vertical Constraint',
      () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    await controller.handleCanvasTap(10, 5);
    controller.finishChain();
    controller.exitToSelectMode();

    await controller.handleCanvasTap(2, 1);
    await controller.addVerticalConstraint();

    expect(controller.degenerateConstraintPointIds, isEmpty);
  });

  test('backendFlaggedOverConstrainedPointIds reflects py-slvs\'s own failed-constraint report '
      'when the last solve did not converge', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(0, 0);
    // Phase 6.1: off-axis (not (10, 0)) so placement doesn't auto-add a
    // HorizontalConstraint ahead of the explicit VerticalConstraint below,
    // which would leave this Line with two (conflicting) Constraints
    // instead of just the one this test means to add.
    await controller.handleCanvasTap(10, 3);
    controller.finishChain();
    final line = controller.lines.values.single;
    controller.exitToSelectMode();

    // A single Vertical Constraint only removes 1 of the far endpoint's 2
    // degrees of freedom - dof = 1, not the fake backend's default 0, so
    // isFullyConstrained correctly stays false and the drag below (needed
    // to trigger a fresh solve) isn't refused by the newer "a fully
    // constrained and grounded Point can't be dragged" check.
    backend.dof = 1;
    await controller.handleCanvasTap(8, 2.4); // the line, away from its midpoint
    await controller.addVerticalConstraint();
    final constraintId = controller.constraints.values.whereType<VerticalConstraintDto>().single.id;

    backend.converged = false;
    backend.solverReportedFailedConstraintIds = [constraintId];
    // Any further mutation re-solves and refreshes the tracked result - a
    // no-op drag of the line's end Point (itself unrelated to the fake
    // failure - and not the start, which snapped onto the origin and can
    // never be dragged, see beginPointDrag's own origin guard) is a
    // convenient way to trigger one without adding new geometry.
    final endBefore = controller.points[line.endPointId]!;
    controller.cursorX = endBefore.x;
    controller.cursorY = endBefore.y;
    controller.beginPointDrag(line.endPointId);
    await controller.updatePointDrag(endBefore.x, endBefore.y);
    await controller.endPointDrag();

    expect(controller.isUnderConstrained, isTrue);
    expect(
      controller.backendFlaggedOverConstrainedPointIds,
      {line.startPointId, line.endPointId},
    );
    expect(controller.isPointForcedOverConstrained(line.startPointId), isTrue);
  });

  test('isFullyConstrained is the backend\'s word: converged, an exact dof of 0 (a floating shape reports its translation, '
      'so it is not 0)', () async {
    expect(controller.isFullyConstrained, isFalse); // no geometry yet.

    controller.selectDrawTool(SketchTool.line);
    // Away from the origin, deliberately not snapped to it.
    await controller.handleCanvasTap(20, 0);
    // Off-axis so placement doesn't auto-add a Constraint of its own.
    await controller.handleCanvasTap(30, 3);
    controller.finishChain();
    final line = controller.lines.values.single;
    final startId = line.startPointId;
    controller.exitToSelectMode();

    // Nothing ties the Line to the origin: the backend counts its translation and rotation, so dof is not 0.
    backend.dof = 3;
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(50, 50); // any mutation re-solves; unrelated standalone Point.
    expect(controller.isUnderConstrained, isTrue);
    expect(controller.isFullyConstrained, isFalse);

    // Ground it: a real CoincidentConstraint ties the Line's start Point to the origin, and the backend now counts 0.
    backend.dof = 0;
    controller.exitToSelectMode();
    await controller.handleCanvasTap(0, 0); // the origin
    expect(controller.selection!.id, controller.originPointId);
    await controller.handleCanvasTap(20, 0); // adds the Line's start Point to the selection
    await controller.addCoincidentConstraint();

    // A Vertical Constraint on the Line unions its two endpoints - one of
    // which is now grounded via the CoincidentConstraint above - into one
    // cluster.
    controller.exitToSelectMode();
    await controller.handleCanvasTap(25, 1.5); // the line, away from its midpoint
    await controller.addVerticalConstraint();

    expect(controller.isUnderConstrained, isFalse);
    expect(controller.isFullyConstrained, isTrue);
    expect(startId, isNot(controller.originPointId));
  });

  test('a fully constrained and grounded Point refuses to be dragged even while an unrelated '
      'Point elsewhere in the same Sketch is still free', () async {
    controller.selectDrawTool(SketchTool.line);
    await controller.handleCanvasTap(20, 20); // away from the origin, deliberately not snapped to it
    // Phase 6.1: off-axis (not (30, 20)) so placement doesn't auto-add a
    // HorizontalConstraint, which would change this Line's own DOF/rigidity
    // clustering beyond just the CoincidentConstraint this test adds below.
    await controller.handleCanvasTap(30, 23);
    controller.finishChain();
    final line = controller.lines.values.single;
    final pointAId = line.startPointId; // about to be grounded
    final pointDId = line.endPointId; // stays free throughout

    controller.exitToSelectMode();
    await controller.handleCanvasTap(0, 0); // the origin
    expect(controller.selection!.id, controller.originPointId);
    await controller.handleCanvasTap(20, 20); // adds A to the selection
    await controller.addCoincidentConstraint();

    // The backend's answer: the rest of the Sketch (here, D's own freedom) isn't done yet (dof 1, so the whole-Sketch padlock
    // reads false), while A, grounded by the Coincident, is not in the free set.
    backend.pinned = {pointAId, controller.originPointId!};
    backend.dof = 1;
    controller.selectDrawTool(SketchTool.point);
    await controller.handleCanvasTap(25, 30); // any mutation re-solves; unrelated standalone Point.

    expect(controller.isFullyConstrained, isFalse);
    expect(controller.isPointFullyConstrained(pointAId), isTrue);
    expect(controller.isPointPinned(pointAId), isTrue);
    expect(controller.beginPointDrag(pointAId), isFalse);

    // Control: D is still genuinely free, and must remain draggable - the
    // refusal above is per-Point, not an accidental whole-Sketch block.
    expect(controller.isPointPinned(pointDId), isFalse);
    expect(controller.beginPointDrag(pointDId), isTrue);
  });

  group('trim/extend tool (Phase 11)', () {
    test('enterTrimMode switches to SketchMode.trim with a "Trim/Extend" label', () {
      controller.enterTrimMode();
      expect(controller.mode, SketchMode.trim);
      expect(controller.modeLabel, 'Trim/Extend');
    });

    test("tapping near a Line's nearer endpoint extends it to the configured target, in place",
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-trim-1', 'origin-trim-1');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.trimTargetPoint = (15.0, 0.0);
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-trim-1');
      freshController.enterTrimMode();

      // Closer to point-b (x=10) than point-a (x=0) - point-b is the one
      // that moves.
      await freshController.handleCanvasTap(9, 0);

      expect(freshController.errorMessage, isNull);
      expect(freshController.points['point-b']!.x, closeTo(15.0, 1e-9));
      expect(freshController.points['point-b']!.y, closeTo(0.0, 1e-9));
      expect(freshController.lines['line-a']!.startPointId, 'point-a');
      expect(freshController.lines['line-a']!.endPointId, 'point-b');
      // Stays "hot" for another pick, unlike draw/dimension tools.
      expect(freshController.mode, SketchMode.trim);
    });

    test('trimming an endpoint shared with another Line creates a fresh Point instead of '
        'moving it', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-trim-2', 'origin-trim-2');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.points['point-c'] = {'id': 'point-c', 'x': 10.0, 'y': 10.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.lines['line-b'] = {
        'id': 'line-b',
        'start_point_id': 'point-b',
        'end_point_id': 'point-c',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.trimTargetPoint = (15.0, 0.0);
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-trim-2');
      freshController.enterTrimMode();

      await freshController.handleCanvasTap(9, 0);

      expect(freshController.errorMessage, isNull);
      // point-b itself is untouched, and the *other* Line sharing it
      // (line-b) still points at it.
      expect(freshController.points['point-b']!.x, closeTo(10.0, 1e-9));
      expect(freshController.lines['line-b']!.startPointId, 'point-b');
      // line-a's own end was repointed to a brand-new Point at the target.
      final newEndId = freshController.lines['line-a']!.endPointId;
      expect(newEndId, isNot('point-b'));
      expect(freshController.points[newEndId]!.x, closeTo(15.0, 1e-9));
    });

    test('no configured intersection surfaces the 422 as errorMessage and leaves the Line '
        'untouched', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-trim-3', 'origin-trim-3');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      // trimTargetPoint left null - "nothing found", mirroring the real
      // backend's NoIntersectionFoundError (422).
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-trim-3');
      freshController.enterTrimMode();

      await freshController.handleCanvasTap(9, 0);

      expect(freshController.errorMessage, isNotNull);
      expect(freshController.points['point-b']!.x, closeTo(10.0, 1e-9));
      expect(freshController.mode, SketchMode.trim);
    });

    test('tapping empty canvas in trim mode is a silent no-op - no network request', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      controller.finishChain();
      controller.exitToSelectMode();
      final requestCountBeforeTrim = backend.requestLog.length;

      controller.enterTrimMode();
      await controller.handleCanvasTap(500, 500); // nowhere near the Line

      expect(backend.requestLog.length, requestCountBeforeTrim);
      expect(controller.errorMessage, isNull);
    });

    test("undo after an in-place trim/extend reverts the moved Point's position", () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-trim-4', 'origin-trim-4');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.trimTargetPoint = (15.0, 0.0);
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-trim-4');
      freshController.enterTrimMode();

      await freshController.handleCanvasTap(9, 0);
      expect(freshController.points['point-b']!.x, closeTo(15.0, 1e-9));
      expect(freshController.canUndo, isTrue);

      await freshController.undo();

      expect(freshController.points['point-b']!.x, closeTo(10.0, 1e-9));
      expect(freshController.points['point-b']!.y, closeTo(0.0, 1e-9));
    });

    test('undo after a shared-endpoint trim/extend deletes the new Point and recreates the '
        'original Line', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-trim-5', 'origin-trim-5');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.points['point-c'] = {'id': 'point-c', 'x': 10.0, 'y': 10.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.lines['line-b'] = {
        'id': 'line-b',
        'start_point_id': 'point-b',
        'end_point_id': 'point-c',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.trimTargetPoint = (15.0, 0.0);
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-trim-5');
      freshController.enterTrimMode();

      await freshController.handleCanvasTap(9, 0);
      final newPointId = freshController.lines['line-a']!.endPointId;
      expect(newPointId, isNot('point-b'));

      await freshController.undo();

      expect(freshController.points.containsKey(newPointId), isFalse);
      expect(freshController.points.containsKey('point-a'), isTrue);
      expect(freshController.points.containsKey('point-b'), isTrue);
      // The recreated Line gets a fresh id (same convention as every other
      // undo-of-a-mutation in this class - see [_restoreDeletedEntities]),
      // but a Line between the two original endpoints exists again
      // (moved/kept order, not necessarily the original start/end order).
      final recreated = freshController.lines.values.singleWhere(
        (l) =>
            (l.startPointId == 'point-a' && l.endPointId == 'point-b') ||
            (l.startPointId == 'point-b' && l.endPointId == 'point-a'),
      );
      expect(recreated.id, isNot('line-a'));
    });

    // --- On-device feedback follow-up: split-trim (P37), Circle/Arc trim (P36) ---

    test('P37: a click bracketed by two interior crossings splits the Line into two, discarding '
        'the clicked segment, instead of moving either original endpoint', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-split-1', 'origin-split-1');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': -10.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 20.0,
        'construction': false,
      };
      freshBackend.splitTrimTargets = ((-3.0, 0.0), (3.0, 0.0));
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-split-1');
      freshController.enterTrimMode();

      await freshController.handleCanvasTap(0, 0); // the middle, between the two configured crossings

      expect(freshController.errorMessage, isNull);
      expect(freshController.lines.containsKey('line-a'), isFalse);
      expect(freshController.lines, hasLength(2));
      final byStartX = freshController.lines.values.toList()
        ..sort((a, b) => freshController.points[a.startPointId]!.x.compareTo(freshController.points[b.startPointId]!.x));
      expect(freshController.points[byStartX[0].startPointId]!.x, closeTo(-10.0, 1e-9));
      expect(freshController.points[byStartX[0].endPointId]!.x, closeTo(-3.0, 1e-9));
      expect(freshController.points[byStartX[1].startPointId]!.x, closeTo(3.0, 1e-9));
      expect(freshController.points[byStartX[1].endPointId]!.x, closeTo(10.0, 1e-9));
      expect(freshController.mode, SketchMode.trim);
    });

    test('P37: undo after a split-trim deletes both new Lines and recreates the original',
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-split-2', 'origin-split-2');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': -10.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 20.0,
        'construction': false,
      };
      freshBackend.splitTrimTargets = ((-3.0, 0.0), (3.0, 0.0));
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-split-2');
      freshController.enterTrimMode();

      await freshController.handleCanvasTap(0, 0);
      expect(freshController.lines, hasLength(2));
      expect(freshController.canUndo, isTrue);

      await freshController.undo();

      expect(freshController.lines, hasLength(1));
      final recreated = freshController.lines.values.single;
      expect(freshController.points[recreated.startPointId]!.x, closeTo(-10.0, 1e-9));
      expect(freshController.points[recreated.endPointId]!.x, closeTo(10.0, 1e-9));
    });

    test('P37: a click NOT bracketed by two interior crossings falls back to the original '
        'single-endpoint trim/extend', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-split-3', 'origin-split-3');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      // splitTrimTargets left null (422) - only a single-endpoint target is
      // configured, exactly like the original Phase 11 tests above.
      freshBackend.trimTargetPoint = (15.0, 0.0);
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-split-3');
      freshController.enterTrimMode();

      await freshController.handleCanvasTap(9, 0);

      expect(freshController.errorMessage, isNull);
      expect(freshController.lines, hasLength(1));
      expect(freshController.points['point-b']!.x, closeTo(15.0, 1e-9));
    });

    test('P36: trimming a Circle converts it into an Arc', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-curve-1', 'origin-curve-1');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-curve-1');
      freshController.selectDrawTool(SketchTool.circle);
      await freshController.handleCanvasTap(0, 0);
      await freshController.handleCanvasTap(5, 0);
      final circleId = freshController.circles.keys.single;

      freshBackend.curveTrimTargetPoint = (0.0, 5.0);
      freshController.enterTrimMode();
      // The Circle tool places its own radius Point at a canonical angle
      // (north, i.e. (0, 5) here), not necessarily the second tap's own
      // position - clicking there would hit that Point first (a Point
      // always outranks a Circle in `_entityAt`'s own priority order), not
      // the circle's own curve. 45deg around the circle (~3.54, 3.54) is
      // clearly on the boundary but far from every one of the Circle's own
      // defining Points.
      await freshController.handleCanvasTap(5 * 0.70710678, 5 * 0.70710678);

      expect(freshController.errorMessage, isNull);
      expect(freshController.circles.containsKey(circleId), isFalse);
      expect(freshController.arcs, hasLength(1));
      expect(freshController.mode, SketchMode.trim);
    });

    test('P36: undo after trimming a Circle deletes the new Arc and recreates a plain Circle',
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-curve-2', 'origin-curve-2');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-curve-2');
      freshController.selectDrawTool(SketchTool.circle);
      await freshController.handleCanvasTap(0, 0);
      await freshController.handleCanvasTap(5, 0);

      freshBackend.curveTrimTargetPoint = (0.0, 5.0);
      freshController.enterTrimMode();
      await freshController.handleCanvasTap(5 * 0.70710678, 5 * 0.70710678);
      expect(freshController.canUndo, isTrue);

      await freshController.undo();

      expect(freshController.arcs, isEmpty);
      expect(freshController.circles, hasLength(1));
    });

    test('trimming an Ellipse converts it into an EllipseArc (v1: against a Line only)', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-ellipse-trim-1', 'origin-ellipse-trim-1');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-ellipse-trim-1');
      freshController.selectDrawTool(SketchTool.ellipse);
      await freshController.handleCanvasTap(0, 0); // center
      await freshController.handleCanvasTap(10, 0); // major point - major radius 10
      await freshController.handleCanvasTap(5, 4); // minor radius 4
      final ellipseId = freshController.ellipses.keys.single;

      freshBackend.curveTrimTargetPoint = (0.0, 4.0);
      freshController.enterTrimMode();
      await freshController.handleCanvasTap(7.0710678, 2.8284271);

      expect(freshController.errorMessage, isNull);
      expect(freshController.ellipses.containsKey(ellipseId), isFalse);
      expect(freshController.ellipseArcs, hasLength(1));
      expect(freshController.mode, SketchMode.trim);
    });

    test(
        'undo after trimming an Ellipse deletes the new EllipseArc and recreates a plain Ellipse',
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-ellipse-trim-2', 'origin-ellipse-trim-2');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-ellipse-trim-2');
      freshController.selectDrawTool(SketchTool.ellipse);
      await freshController.handleCanvasTap(0, 0);
      await freshController.handleCanvasTap(10, 0);
      await freshController.handleCanvasTap(5, 4);

      freshBackend.curveTrimTargetPoint = (0.0, 4.0);
      freshController.enterTrimMode();
      await freshController.handleCanvasTap(7.0710678, 2.8284271);
      expect(freshController.canUndo, isTrue);

      await freshController.undo();

      expect(freshController.ellipseArcs, isEmpty);
      expect(freshController.ellipses, hasLength(1));
      final restored = freshController.ellipses.values.single;
      expect(restored.minorRadius, closeTo(4, 1e-9));
    });

    test('trimming an Ellipse with no intersection surfaces the 422 as errorMessage, leaving it untouched',
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-ellipse-trim-3', 'origin-ellipse-trim-3');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-ellipse-trim-3');
      freshController.selectDrawTool(SketchTool.ellipse);
      await freshController.handleCanvasTap(0, 0);
      await freshController.handleCanvasTap(10, 0);
      await freshController.handleCanvasTap(5, 4);
      final ellipseId = freshController.ellipses.keys.single;

      // curveTrimTargetPoint left null - the fake backend's own 422 path.
      freshController.enterTrimMode();
      await freshController.handleCanvasTap(7.0710678, 2.8284271);

      expect(freshController.errorMessage, isNotNull);
      expect(freshController.ellipses.containsKey(ellipseId), isTrue);
      expect(freshController.ellipseArcs, isEmpty);
    });

    test('P36: trimming an Arc extends its end Point to the configured target, in place',
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-curve-3', 'origin-curve-3');
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-curve-3');
      freshController.selectDrawTool(SketchTool.arc);
      await freshController.handleCanvasTap(0, 0); // center
      await freshController.handleCanvasTap(5, 0); // start (0deg)
      await freshController.handleCanvasTap(0, 5); // end (90deg)
      final arcId = freshController.arcs.keys.single;
      final arc = freshController.arcs[arcId]!;
      final startPointId = arc.startPointId;

      freshBackend.curveTrimTargetPoint = (0.0, -5.0);
      freshController.enterTrimMode();
      // 20deg around the arc - clearly on its own sweep and far from every
      // one of its own defining Points (a Point always outranks an Arc in
      // `_entityAt`'s own priority order - see the Circle test above for
      // why this matters), and clearly nearer the start (0deg) than the
      // end (90deg), so start is the Point that moves.
      await freshController.handleCanvasTap(5 * 0.93969262, 5 * 0.34202014);

      expect(freshController.errorMessage, isNull);
      expect(freshController.points[startPointId]!.x, closeTo(0.0, 1e-9));
      expect(freshController.points[startPointId]!.y, closeTo(-5.0, 1e-9));
      expect(freshController.arcs[arcId]!.startPointId, startPointId);
    });
  });

  group('offset tool (on-device feedback: "when I start the offset tool, the cursor should be '
      'available so I can select the entities to offset")', () {
    test('enterOffsetMode switches to SketchMode.offset with an "Offset" label', () {
      controller.enterOffsetMode();
      expect(controller.mode, SketchMode.offset);
      expect(controller.modeLabel, 'Offset');
    });

    Future<(SketchController, _FakeBackend)> adoptedControllerWithLine() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-offset-1', 'origin-offset-1');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-offset-1');
      return (freshController, freshBackend);
    }

    test('tapping a Line adds it to selectionSet without calling the offset API yet (P54)', () async {
      final (freshController, freshBackend) = await adoptedControllerWithLine();
      freshController.enterOffsetMode();

      await freshController.handleCanvasTap(3, 0); // off the exact midpoint, on the Line itself

      expect(freshController.offsetPreviewTargets, isNull);
      expect(freshController.selectionSet, hasLength(1));
      expect(freshController.selectionSet.single.kind, SelectionKind.line);
      expect(freshController.selectionSet.single.id, 'line-a');
      // W1b: opening a sketch now lists its linked offsets (GET .../offset-groups); no offset was made.
      expect(freshBackend.requestLog.any((r) => r.startsWith('POST') && r.contains('/offset')), isFalse);
    });

    test('tapping the same Line again removes it from selectionSet (P54)', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(3, 0);
      expect(freshController.selectionSet, isNotEmpty);

      await freshController.handleCanvasTap(3, 0);

      expect(freshController.selectionSet, isEmpty);
    });

    test('tapping empty canvas leaves offsetPreviewTargets null and selectionSet empty', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterOffsetMode();

      await freshController.handleCanvasTap(500, 500);

      expect(freshController.offsetPreviewTargets, isNull);
      expect(freshController.selectionSet, isEmpty);
    });

    test('tapping a Point (not a valid offset target) leaves offsetPreviewTargets null and selectionSet empty',
        () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterOffsetMode();

      await freshController.handleCanvasTap(0, 0); // point-a

      expect(freshController.offsetPreviewTargets, isNull);
      expect(freshController.selectionSet, isEmpty);
    });

    test('a Circle tap still goes straight to offsetPreviewTargets (P54: no chain endpoint for a lone Circle)',
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-offset-circle', 'origin-offset-circle');
      freshBackend.points['center'] = {'id': 'center', 'x': 0.0, 'y': 0.0};
      freshBackend.points['rim'] = {'id': 'rim', 'x': 5.0, 'y': 0.0};
      freshBackend.circles['circle-a'] = {
        'id': 'circle-a',
        'center_point_id': 'center',
        'radius_point_id': 'rim',
        'radius': 5.0,
        'construction': false,
        'cardinal_point_ids': ['n', 'e', 's', 'w'],
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-offset-circle');
      freshController.enterOffsetMode();

      // 45deg around the boundary - away from the rim Point at (5, 0),
      // which would otherwise win hit-test priority over the Circle itself.
      await freshController.handleCanvasTap(5 * 0.70710678, 5 * 0.70710678);

      expect(freshController.offsetPreviewTargets, hasLength(1));
      expect(freshController.offsetPreviewTargets!.single.kind, SelectionKind.circle);
      expect(freshController.offsetPreviewTargets!.single.id, 'circle-a');
      expect(freshController.selectionSet, isEmpty);
    });

    test('cancelOffsetPreview clears offsetPreviewTargets and notifies listeners', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishOffsetChain(); // exactly one pick -> opens the value bar
      expect(freshController.offsetPreviewTargets, isNotNull);
      var notified = false;
      freshController.addListener(() => notified = true);

      freshController.cancelOffsetPreview();

      expect(freshController.offsetPreviewTargets, isNull);
      expect(notified, isTrue);
    });

    test('entering offset mode clears any stale offsetPreviewTargets from a previous session', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishOffsetChain();
      expect(freshController.offsetPreviewTargets, isNotNull);

      freshController.enterOffsetMode();

      expect(freshController.offsetPreviewTargets, isNull);
    });
  });

  group('offset chain (P54: multi-entity, corner-joining Offset)', () {
    // Deliberately non-`<prefix>-<n>`-shaped seed ids (`line-a`/`line-b`,
    // matching `offsetLine/offsetCircle/offsetArc`'s own
    // `adoptedControllerWithLine` convention above) - `_FakeBackend._newId`
    // mints its own ids as `line-1`, `line-2`, ... from a fresh per-instance
    // counter, so a seed id shaped like `line-1` would silently collide
    // with (and get overwritten by) the fake's own first auto-generated id.
    Future<(SketchController, _FakeBackend)> adoptedControllerWithTwoConnectedLines() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-offset-chain-1', 'origin-offset-chain-1');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-corner'] = {'id': 'point-corner', 'x': 10.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 10.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-corner',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.lines['line-b'] = {
        'id': 'line-b',
        'start_point_id': 'point-corner',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-offset-chain-1');
      return (freshController, freshBackend);
    }

    test('finishing with nothing picked exits to select mode', () async {
      final (freshController, _) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();

      freshController.finishOffsetChain();

      expect(freshController.mode, SketchMode.select);
      expect(freshController.offsetPreviewTargets, isNull);
    });

    test('picking two connected Lines then finishing hands off offsetPreviewTargets, clearing selectionSet',
        () async {
      final (freshController, freshBackend) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(5, 0); // line-a
      await freshController.handleCanvasTap(10, 5); // line-b

      freshController.finishOffsetChain();

      final targets = freshController.offsetPreviewTargets;
      expect(targets, isNotNull);
      expect(targets!.length, 2);
      expect(targets.any((s) => s.kind == SelectionKind.line && s.id == 'line-a'), isTrue);
      expect(targets.any((s) => s.kind == SelectionKind.line && s.id == 'line-b'), isTrue);
      expect(freshController.selectionSet, isEmpty);
      // W1b: opening a sketch now lists its linked offsets (GET .../offset-groups); no offset was made.
      expect(freshBackend.requestLog.any((r) => r.startsWith('POST') && r.contains('/offset')), isFalse);
    });

    test('cancelOffsetPreview clears offsetPreviewTargets and notifies listeners', () async {
      final (freshController, _) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(5, 0);
      await freshController.handleCanvasTap(10, 5);
      freshController.finishOffsetChain();
      expect(freshController.offsetPreviewTargets, isNotNull);
      var notified = false;
      freshController.addListener(() => notified = true);

      freshController.cancelOffsetPreview();

      expect(freshController.offsetPreviewTargets, isNull);
      expect(notified, isTrue);
    });

    test(
        'updateOffsetPreviewDistance sets offsetPreviewDistance and offsetPreviewGhosts previews a raw '
        'offset per target, live', () async {
      final (freshController, _) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(5, 0);
      await freshController.handleCanvasTap(10, 5);
      freshController.finishOffsetChain();
      expect(freshController.offsetPreviewGhosts, isEmpty); // no distance typed yet

      freshController.updateOffsetPreviewDistance(1.0);

      expect(freshController.offsetPreviewDistance, 1.0);
      final ghosts = freshController.offsetPreviewGhosts;
      expect(ghosts, hasLength(2));
      expect(ghosts, everyElement(isA<LineGhost>()));
      // line-a: (0,0)->(10,0), offset by +1 -> perpendicular (0,1) shift.
      final lineAGhost =
          ghosts.cast<LineGhost>().firstWhere((g) => g.startX == 0.0 && g.startY == 1.0);
      expect(lineAGhost.endX, 10.0);
      expect(lineAGhost.endY, 1.0);

      // Flipping the sign should flip which side the ghost lands on.
      freshController.updateOffsetPreviewDistance(-1.0);
      final flipped = freshController.offsetPreviewGhosts.cast<LineGhost>();
      expect(flipped.any((g) => g.startY == -1.0), isTrue);
    });

    test('offsetPreviewGhosts keeps a connected chain on one side when its Lines were drawn in different directions', () async {
      final (freshController, freshBackend) = await adoptedControllerWithTwoConnectedLines();
      // line-b drawn towards the corner: its own left is outside the corner, line-a's is inside.
      freshBackend.lines['line-b']!['start_point_id'] = 'point-b';
      freshBackend.lines['line-b']!['end_point_id'] = 'point-corner';
      await freshController.adoptSketch('sketch-offset-chain-1');
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(5, 0);
      await freshController.handleCanvasTap(10, 5);
      freshController.finishOffsetChain();

      freshController.updateOffsetPreviewDistance(1.0);
      final inside = freshController.offsetPreviewGhosts.cast<LineGhost>();
      expect(inside, hasLength(2));
      expect(inside[0].startY, closeTo(1.0, 1e-9));
      expect(inside[1].startX, closeTo(9.0, 1e-9));

      freshController.updateOffsetPreviewDistance(-1.0);
      final outside = freshController.offsetPreviewGhosts.cast<LineGhost>();
      expect(outside[0].startY, closeTo(-1.0, 1e-9));
      expect(outside[1].startX, closeTo(11.0, 1e-9));
    });

    test('confirmOffsetPreview with a single target calls the single-entity offset endpoint, not offsetChain',
        () async {
      final (freshController, freshBackend) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(5, 0); // line-a only
      freshController.finishOffsetChain();
      freshController.updateOffsetPreviewDistance(1.0);

      await freshController.confirmOffsetPreview();

      expect(freshController.offsetPreviewTargets, isNull);
      expect(freshController.offsetPreviewDistance, isNull);
      expect(freshBackend.requestLog.any((r) => r.contains('/offset-chain')), isFalse);
      expect(freshBackend.requestLog.any((r) => r.contains('/lines/line-a/offset')), isTrue);
    });

    test('confirmOffsetPreview with multiple targets calls offsetChain', () async {
      final (freshController, freshBackend) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(5, 0);
      await freshController.handleCanvasTap(10, 5);
      freshController.finishOffsetChain();
      freshController.updateOffsetPreviewDistance(1.0);

      await freshController.confirmOffsetPreview();

      expect(freshController.offsetPreviewTargets, isNull);
      expect(freshBackend.requestLog.any((r) => r.contains('/offset-chain')), isTrue);
    });

    test('confirmOffsetPreview with no distance typed is a no-op', () async {
      final (freshController, freshBackend) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();
      await freshController.handleCanvasTap(5, 0);
      freshController.finishOffsetChain();

      await freshController.confirmOffsetPreview();

      expect(freshController.offsetPreviewTargets, isNull); // still cleared, just no API call
      // W1b: opening a sketch now lists its linked offsets (GET .../offset-groups); no offset was made.
      expect(freshBackend.requestLog.any((r) => r.startsWith('POST') && r.contains('/offset')), isFalse);
    });

    test('offsetChain applies the joined corner to local state with undo support', () async {
      final (freshController, freshBackend) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();

      await freshController.offsetChain(['line-a', 'line-b'], 1.0);

      expect(freshController.errorMessage, isNull);
      expect(freshController.lines.length, 4); // the 2 originals + 2 new offsets
      final newLines = freshController.lines.values.where((l) => l.id != 'line-a' && l.id != 'line-b').toList();
      expect(newLines, hasLength(2));
      // The fake backend derives each new Point's id from the *original*
      // shared corner id (see the fake's own offsetChainMatch route) - the
      // two new Lines sharing that same derived id is exactly the "stayed
      // connected" signal the real corner-join produces.
      final line1Offset = newLines.firstWhere((l) => l.startPointId == 'offset-chain-point-a');
      final line2Offset = newLines.firstWhere((l) => l.startPointId != 'offset-chain-point-a');
      expect(line1Offset.endPointId, 'offset-chain-point-corner');
      expect(line2Offset.startPointId, 'offset-chain-point-corner');
      expect(line2Offset.endPointId, 'offset-chain-point-b');

      await freshController.undo();

      expect(freshController.lines.keys.toSet(), {'line-a', 'line-b'});
      expect(freshBackend.requestLog.where((r) => r.contains('DELETE') && r.contains('/lines/')), hasLength(2));
    });

    test('offsetChain is a no-op with an empty entity list', () async {
      final (freshController, freshBackend) = await adoptedControllerWithTwoConnectedLines();
      freshController.enterOffsetMode();

      await freshController.offsetChain([], 1.0);

      expect(freshBackend.requestLog.any((r) => r.contains('/offset-chain')), isFalse);
    });
  });

  group('hit-testing picks the nearest entity, not the first kind checked (on-device feedback: '
      '"when I pick the arc to add to the offset, it seems to pick a straight line between the '
      'end points of the arc")', () {
    test('tapping a dome Arc that shares both endpoints with straight Lines picks the Arc, even '
        'close to its own tangent points where a Line\'s own clamped segment end sits right next '
        'to it', () async {
      // Two vertical sides + an Arc bulging upward across the top, sharing
      // an endpoint Point with each Line - the exact shape a rounded-top
      // profile's own tangent points put a Line and an Arc directly
      // against each other.
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(0, 10);
      controller.finishChain();
      await controller.handleCanvasTap(10, 0);
      await controller.handleCanvasTap(10, 10);
      controller.finishChain();

      controller.selectDrawTool(SketchTool.arc);
      await controller.handleCanvasTap(5, 10); // center
      await controller.handleCanvasTap(10, 10); // start (radius 5, angle 0 relative to center)
      // The direction hint is relative to the centre (5, 10), not
      // absolute - (-100, 10) is 180 degrees from center, landing the end
      // exactly at (0, 10) and sweeping CCW through 90 degrees (the
      // dome's own peak), matching the Line's own end Points at both
      // (0, 10) and (10, 10).
      await controller.handleCanvasTap(-100, 10);
      expect(controller.lines, hasLength(2));
      expect(controller.arcs, hasLength(1));
      final arc = controller.arcs.values.single;

      controller.enterOffsetMode();
      for (final (x, y) in [
        (5.0, 15.0), // dome peak, far from either Line
        (5 - 5 * 0.7071, 10 + 5 * 0.7071), // 45 degrees up-left of centre
        (5 + 5 * 0.7071, 10 + 5 * 0.7071), // 45 degrees up-right of centre
        // Just past the shared corner Point's own widened hit radius
        // (radius * pointHitRadiusMultiplier = 0.6, see _entityAt's own
        // doc comment) so this actually exercises the Line-vs-Arc
        // tie-break instead of hitting the Point pass first - 0.65 above
        // (10, 10)/(0, 10) is ~0.65 from the Line's own clamped segment
        // end (just outside the default 0.5 hit radius, so the Line
        // isn't even a candidate here) but only ~0.04 from the Arc's own
        // curve (comfortably inside it).
        (10.0, 10.65),
        (0.0, 10.65),
      ]) {
        controller.enterOffsetMode(); // resets the pick set between probes
        await controller.handleCanvasTap(x, y);
        expect(controller.selectionSet, hasLength(1), reason: 'tap ($x, $y)');
        expect(controller.selectionSet.single.kind, SelectionKind.arc, reason: 'tap ($x, $y)');
        expect(controller.selectionSet.single.id, arc.id, reason: 'tap ($x, $y)');
      }

      // A tap clearly on one of the straight sides still correctly picks
      // that Line, not the Arc - this fix is about picking the *nearest*
      // entity, not about ever preferring an Arc.
      controller.enterOffsetMode();
      await controller.handleCanvasTap(10.0, 5.0);
      expect(controller.selectionSet.single.kind, SelectionKind.line);
    });
  });

  group('Sketcher-roadmap Phase 7 (2D Pattern/Mirror)', () {
    test('enterPatternMode switches to SketchMode.pattern with a "Pattern" label', () {
      controller.enterPatternMode();
      expect(controller.mode, SketchMode.pattern);
      expect(controller.modeLabel, 'Pattern');
    });

    Future<(SketchController, _FakeBackend)> adoptedControllerWithLine() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-pattern-1', 'origin-pattern-1');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-pattern-1');
      return (freshController, freshBackend);
    }

    test('tapping a Line accumulates into selectionSet without calling the create API yet', () async {
      final (freshController, freshBackend) = await adoptedControllerWithLine();
      freshController.enterPatternMode();

      await freshController.handleCanvasTap(3, 0);

      expect(freshController.patternPreviewTargets, isNull);
      expect(freshController.selectionSet, hasLength(1));
      expect(freshController.selectionSet.single.id, 'line-a');
      expect(
        freshBackend.requestLog.any((r) => r.startsWith('POST') &&
            (r.contains('pattern-instances') || r.contains('mirror-instances'))),
        isFalse,
      );
    });

    test('tapping the same Line again removes it from selectionSet', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      expect(freshController.selectionSet, isNotEmpty);

      await freshController.handleCanvasTap(3, 0);

      expect(freshController.selectionSet, isEmpty);
    });

    test('tapping a Point (not a valid pattern/mirror source) is ignored', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();

      await freshController.handleCanvasTap(0, 0); // point-a

      expect(freshController.selectionSet, isEmpty);
    });

    /// Ellipse/EllipseArc became valid Pattern/Mirror sources alongside
    /// Line/Circle/Arc - an Ellipse centred at the origin, plus a quarter
    /// EllipseArc centred well away from it so the two shapes' own curves
    /// never overlap in a hit-test.
    Future<(SketchController, _FakeBackend)> adoptedControllerWithEllipseAndEllipseArc() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-pattern-ellipse', 'origin-pattern-ellipse');
      freshBackend.points['ec'] = {'id': 'ec', 'x': 0.0, 'y': 0.0};
      freshBackend.points['emaj'] = {'id': 'emaj', 'x': 4.0, 'y': 0.0};
      freshBackend.points['emajneg'] = {'id': 'emajneg', 'x': -4.0, 'y': 0.0};
      freshBackend.points['emin'] = {'id': 'emin', 'x': 0.0, 'y': 2.0};
      freshBackend.points['eminneg'] = {'id': 'eminneg', 'x': 0.0, 'y': -2.0};
      freshBackend.ellipses['ellipse-a'] = {
        'id': 'ellipse-a',
        'center_point_id': 'ec',
        'major_point_id': 'emaj',
        'major_point_neg_id': 'emajneg',
        'minor_point_id': 'emin',
        'minor_point_neg_id': 'eminneg',
        'major_axis_line_id': 'ellipse-a-major-line',
        'minor_axis_line_id': 'ellipse-a-minor-line',
        'major_radius': 4.0,
        'minor_radius': 2.0,
        'rotation': 0.0,
        'construction': false,
      };
      freshBackend.lines['ellipse-a-major-line'] = {
        'id': 'ellipse-a-major-line',
        'start_point_id': 'emajneg',
        'end_point_id': 'emaj',
        'length': 8.0,
        'construction': true,
      };
      freshBackend.lines['ellipse-a-minor-line'] = {
        'id': 'ellipse-a-minor-line',
        'start_point_id': 'eminneg',
        'end_point_id': 'emin',
        'length': 4.0,
        'construction': true,
      };

      freshBackend.points['ac'] = {'id': 'ac', 'x': 0.0, 'y': 50.0};
      freshBackend.points['amaj'] = {'id': 'amaj', 'x': 4.0, 'y': 50.0};
      freshBackend.points['amin'] = {'id': 'amin', 'x': 0.0, 'y': 52.0};
      freshBackend.points['astart'] = {'id': 'astart', 'x': 4.0, 'y': 50.0};
      freshBackend.points['aend'] = {'id': 'aend', 'x': 0.0, 'y': 52.0};
      freshBackend.ellipseArcs['ellipsearc-a'] = {
        'id': 'ellipsearc-a',
        'center_point_id': 'ac',
        'major_point_id': 'amaj',
        'minor_point_id': 'amin',
        'start_point_id': 'astart',
        'end_point_id': 'aend',
        'major_axis_line_id': 'ellipsearc-a-major-line',
        'minor_axis_line_id': 'ellipsearc-a-minor-line',
        'major_radius': 4.0,
        'minor_radius': 2.0,
        'rotation': 0.0,
        'construction': false,
      };
      freshBackend.lines['ellipsearc-a-major-line'] = {
        'id': 'ellipsearc-a-major-line',
        'start_point_id': 'ac',
        'end_point_id': 'amaj',
        'length': 4.0,
        'construction': true,
      };
      freshBackend.lines['ellipsearc-a-minor-line'] = {
        'id': 'ellipsearc-a-minor-line',
        'start_point_id': 'ac',
        'end_point_id': 'amin',
        'length': 2.0,
        'construction': true,
      };

      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-pattern-ellipse');
      return (freshController, freshBackend);
    }

    test('tapping an Ellipse accumulates into selectionSet as a valid pattern/mirror source', () async {
      final (freshController, _) = await adoptedControllerWithEllipseAndEllipseArc();
      freshController.enterPatternMode();

      // A point on the curve away from the axis Points/Lines, so the hit
      // resolves to the Ellipse itself, not a Point or a construction Line.
      await freshController.handleCanvasTap(4 * math.cos(math.pi / 4), 2 * math.sin(math.pi / 4));

      expect(freshController.selectionSet, hasLength(1));
      expect(freshController.selectionSet.single.kind, SelectionKind.ellipse);
      expect(freshController.selectionSet.single.id, 'ellipse-a');
    });

    test('tapping an EllipseArc accumulates into selectionSet as a valid pattern/mirror source', () async {
      final (freshController, _) = await adoptedControllerWithEllipseAndEllipseArc();
      freshController.enterPatternMode();

      await freshController.handleCanvasTap(4 * math.cos(math.pi / 4), 50 + 2 * math.sin(math.pi / 4));

      expect(freshController.selectionSet, hasLength(1));
      expect(freshController.selectionSet.single.kind, SelectionKind.ellipseArc);
      expect(freshController.selectionSet.single.id, 'ellipsearc-a');
    });

    test('confirmPatternMirrorPreview for an Ellipse source produces a translated EllipseGhost', () async {
      final (freshController, _) = await adoptedControllerWithEllipseAndEllipseArc();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(4 * math.cos(math.pi / 4), 2 * math.sin(math.pi / 4));
      freshController.finishPatternPick();
      freshController.setPatternDirectionFixedAxis('x');
      freshController.setPatternSpacing1(10.0);
      freshController.setPatternCount1(2);

      await freshController.confirmPatternMirrorPreview();

      final ellipseGhosts = freshController.patternMirrorGhosts.whereType<EllipseGhost>();
      expect(ellipseGhosts, hasLength(1));
      final ghost = ellipseGhosts.single;
      expect(ghost.centerX, closeTo(10.0, 1e-9));
      expect(ghost.centerY, closeTo(0.0, 1e-9));
      expect(ghost.majorX, closeTo(14.0, 1e-9));
      expect(ghost.minorRadius, closeTo(2.0, 1e-9));
    });

    test('confirmPatternMirrorPreview for an EllipseArc source produces a translated EllipseArcGhost', () async {
      final (freshController, _) = await adoptedControllerWithEllipseAndEllipseArc();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(4 * math.cos(math.pi / 4), 50 + 2 * math.sin(math.pi / 4));
      freshController.finishPatternPick();
      freshController.setPatternDirectionFixedAxis('y');
      freshController.setPatternSpacing1(10.0);
      freshController.setPatternCount1(2);

      await freshController.confirmPatternMirrorPreview();

      final arcGhosts = freshController.patternMirrorGhosts.whereType<EllipseArcGhost>();
      expect(arcGhosts, hasLength(1));
      final ghost = arcGhosts.single;
      expect(ghost.centerX, closeTo(0.0, 1e-9));
      expect(ghost.centerY, closeTo(60.0, 1e-9));
      expect(ghost.majorX, closeTo(4.0, 1e-9));
      expect(ghost.majorY, closeTo(60.0, 1e-9));
      expect(ghost.minorRadius, closeTo(2.0, 1e-9));
      // The swept range (start->end, CCW) is unaffected by a pure
      // translation - still the same quarter turn as the source.
      expect(ghost.endAngle - ghost.startAngle, closeTo(math.pi / 2, 1e-6));
    });

    test('finishPatternPick with nothing picked exits to select mode', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();

      freshController.finishPatternPick();

      expect(freshController.mode, SketchMode.select);
    });

    test('finishPatternPick hands off patternPreviewTargets and clears selectionSet', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);

      freshController.finishPatternPick();

      expect(freshController.patternPreviewTargets, hasLength(1));
      expect(freshController.selectionSet, isEmpty);
    });

    test('cancelPatternMirrorPreview clears patternPreviewTargets', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishPatternPick();

      freshController.cancelPatternMirrorPreview();

      expect(freshController.patternPreviewTargets, isNull);
    });

    test('canConfirmPatternMirror is false until a direction and non-zero spacing/count are set', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishPatternPick();
      expect(freshController.canConfirmPatternMirror, isFalse);

      freshController.setPatternDirectionFixedAxis('x');
      expect(freshController.canConfirmPatternMirror, isFalse); // still no spacing

      freshController.setPatternSpacing1(5.0);
      expect(freshController.canConfirmPatternMirror, isTrue); // default count is 2

      freshController.setPatternCount1(1);
      expect(freshController.canConfirmPatternMirror, isFalse);
    });

    test('a configuring-phase Line tap sets the pattern direction from that Line, not the fixed axis',
        () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-pattern-dir', 'origin-pattern-dir');
      freshBackend.points['a'] = {'id': 'a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['b'] = {'id': 'b', 'x': 10.0, 'y': 0.0};
      freshBackend.points['c'] = {'id': 'c', 'x': 0.0, 'y': 20.0};
      freshBackend.points['d'] = {'id': 'd', 'x': 0.0, 'y': 25.0};
      freshBackend.lines['line-source'] = {
        'id': 'line-source',
        'start_point_id': 'a',
        'end_point_id': 'b',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.lines['line-dir'] = {
        'id': 'line-dir',
        'start_point_id': 'c',
        'end_point_id': 'd',
        'length': 5.0,
        'construction': true,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-pattern-dir');
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(5, 0); // picks line-source
      freshController.finishPatternPick();
      freshController.setPatternDirectionFixedAxis('x');

      await freshController.handleCanvasTap(0, 22.5); // picks line-dir

      expect(freshController.patternDirectionLineId, 'line-dir');
      expect(freshController.patternDirectionFixedAxis, isNull);
    });

    test('confirmPatternMirrorPreview creates a pattern instance, records it locally, and supports undo',
        () async {
      final (freshController, freshBackend) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishPatternPick();
      freshController.setPatternDirectionFixedAxis('x');
      freshController.setPatternSpacing1(5.0);
      freshController.setPatternCount1(3);

      await freshController.confirmPatternMirrorPreview();

      expect(freshController.patternPreviewTargets, isNull);
      expect(freshController.patternInstances, hasLength(1));
      final instance = freshController.patternInstances.values.single;
      expect(instance.sourceEntityIds, ['line-a']);
      expect(instance.directionFixedAxis, 'x');
      expect(instance.count1, 3);
      expect(instance.spacing1, 5.0);
      expect(freshBackend.requestLog.any((r) => r.startsWith('POST') && r.contains('pattern-instances')), isTrue);

      await freshController.undo();
      expect(freshController.patternInstances, isEmpty);
      expect(freshBackend.requestLog.any((r) => r.startsWith('DELETE') && r.contains('pattern-instances')), isTrue);
    });

    test(
        'on-device feedback fix ("dynamic highlight isn\'t working"): hoveredEntity now previews a '
        'committed pattern instance in Select mode, matching what a tap there actually selects', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishPatternPick();
      freshController.setPatternDirectionFixedAxis('x');
      freshController.setPatternSpacing1(5.0);
      freshController.setPatternCount1(3);
      await freshController.confirmPatternMirrorPreview();
      final instanceId = freshController.patternInstances.keys.single;

      freshController.exitToSelectMode();
      expect(freshController.mode, SketchMode.select);

      // Copy index 2 (offset 10) spans x:10..20 - clear of the real source
      // Line (x:0..10) and of copy index 1 (x:5..15)'s own endpoints, so
      // this can only ever resolve via the Pattern/Mirror fallback, never
      // real geometry.
      freshController.cursorX = 17;
      freshController.cursorY = 0;
      final hovered = freshController.hoveredEntity();
      expect(hovered?.kind, SelectionKind.patternInstance);
      expect(hovered?.id, instanceId);

      // The same spot's own owning-instance ghosts (what the canvas would
      // now redraw with hover emphasis) - non-empty for the real instance,
      // empty for a bogus one that happens to have no ghosts of its own.
      expect(freshController.patternMirrorGhostsForInstance(instanceId), isNotEmpty);
      expect(freshController.patternMirrorGhostsForInstance('no-such-instance'), isEmpty);

      await freshController.handleCanvasTap(17, 0);
      expect(freshController.selectionSet, hasLength(1));
      expect(freshController.selectionSet.single.kind, SelectionKind.patternInstance);
      expect(freshController.selectionSet.single.id, instanceId);
    });

    test(
        'hoveredEntity does not preview a Pattern/Mirror instance outside Select/Dimension mode - a synthetic '
        'copy is never itself pickable as another Pattern\'s own source', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishPatternPick();
      freshController.setPatternDirectionFixedAxis('x');
      freshController.setPatternSpacing1(5.0);
      freshController.setPatternCount1(3);
      await freshController.confirmPatternMirrorPreview();

      // Still in SketchMode.pattern (confirming doesn't itself exit to
      // Select) - picking a *new* pattern's own sources here.
      expect(freshController.mode, SketchMode.pattern);
      freshController.cursorX = 17;
      freshController.cursorY = 0;
      expect(freshController.hoveredEntity(), isNull);
    });

    test('confirmPatternMirrorPreview for Mirror creates a mirror instance and supports undo', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-mirror-1', 'origin-mirror-1');
      freshBackend.points['a'] = {'id': 'a', 'x': 2.0, 'y': 0.0};
      freshBackend.points['b'] = {'id': 'b', 'x': 2.0, 'y': 3.0};
      freshBackend.points['ma'] = {'id': 'ma', 'x': 0.0, 'y': -5.0};
      freshBackend.points['mb'] = {'id': 'mb', 'x': 0.0, 'y': 5.0};
      freshBackend.lines['line-source'] = {
        'id': 'line-source',
        'start_point_id': 'a',
        'end_point_id': 'b',
        'length': 3.0,
        'construction': false,
      };
      freshBackend.lines['line-mirror'] = {
        'id': 'line-mirror',
        'start_point_id': 'ma',
        'end_point_id': 'mb',
        'length': 10.0,
        'construction': true,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-mirror-1');
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(2, 1.5); // picks line-source
      freshController.finishPatternPick();
      freshController.setPatternMirrorOperation(SketchPatternMirrorOperation.mirror);
      expect(freshController.canConfirmPatternMirror, isFalse);

      await freshController.handleCanvasTap(0, 0); // picks line-mirror (on the mirror axis itself)
      expect(freshController.mirrorLineId, 'line-mirror');
      expect(freshController.canConfirmPatternMirror, isTrue);

      await freshController.confirmPatternMirrorPreview();

      expect(freshController.mirrorInstances, hasLength(1));
      final instance = freshController.mirrorInstances.values.single;
      expect(instance.sourceEntityIds, ['line-source']);
      expect(instance.mirrorLineId, 'line-mirror');
      expect(freshBackend.requestLog.any((r) => r.startsWith('POST') && r.contains('mirror-instances')), isTrue);

      await freshController.undo();
      expect(freshController.mirrorInstances, isEmpty);
    });

    test('patternMirrorGhosts previews a live X-axis pattern from currently-picked sources', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishPatternPick();
      freshController.setPatternDirectionFixedAxis('x');
      freshController.setPatternSpacing1(5.0);
      freshController.setPatternCount1(3);

      final ghosts = freshController.patternMirrorGhosts;

      expect(ghosts, hasLength(2)); // count 3 = seed + 2 new instances
      final lineGhosts = ghosts.whereType<LineGhost>().toList();
      expect(lineGhosts, hasLength(2));
      final startXs = lineGhosts.map((g) => g.startX).toList()..sort();
      expect(startXs, [5.0, 10.0]);
    });

    test('patternMirrorGhosts is empty for an incomplete live configuration (no direction/spacing yet)',
        () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishPatternPick();

      expect(freshController.patternMirrorGhosts, isEmpty);
    });

    test('patternMirrorGhosts keeps previewing every already-committed instance, recomputed from current '
        'source geometry (associativity)', () async {
      final (freshController, _) = await adoptedControllerWithLine();
      freshController.enterPatternMode();
      await freshController.handleCanvasTap(3, 0);
      freshController.finishPatternPick();
      freshController.setPatternDirectionFixedAxis('x');
      freshController.setPatternSpacing1(5.0);
      freshController.setPatternCount1(2);
      await freshController.confirmPatternMirrorPreview();
      expect(freshController.patternMirrorGhosts, hasLength(1));
      expect(freshController.patternMirrorGhosts.whereType<LineGhost>().single.startX, 5.0);

      // Move the source Line's own start Point - the committed instance's
      // own ghost must move with it, recomputed fresh, not frozen at
      // whatever it was when created.
      freshController.points['point-a'] =
          SketchPointView(id: 'point-a', x: 100.0, y: 0.0);

      expect(freshController.patternMirrorGhosts.whereType<LineGhost>().single.startX, 105.0);
    });

    test('a re-adopted Sketch loads its previously-created pattern/mirror instances', () async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-reload-1', 'origin-reload-1');
      freshBackend.points['point-a'] = {'id': 'point-a', 'x': 0.0, 'y': 0.0};
      freshBackend.points['point-b'] = {'id': 'point-b', 'x': 10.0, 'y': 0.0};
      freshBackend.lines['line-a'] = {
        'id': 'line-a',
        'start_point_id': 'point-a',
        'end_point_id': 'point-b',
        'length': 10.0,
        'construction': false,
      };
      freshBackend.patternInstances['existing-pattern'] = {
        'id': 'existing-pattern',
        'source_entity_ids': ['line-a'],
        'direction_1': {'line_id': null, 'fixed_axis': 'y'},
        'count_1': 2,
        'spacing_1': 7.0,
        'reverse_1': false,
        'direction_2': null,
        'count_2': 1,
        'spacing_2': 0.0,
        'reverse_2': false,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));

      await freshController.adoptSketch('sketch-reload-1');

      expect(freshController.patternInstances, hasLength(1));
      final instance = freshController.patternInstances.values.single;
      expect(instance.spacing1, 7.0);
      expect(instance.directionFixedAxis, 'y');
    });
  });

  group('geometryBoundingBox (Zoom to Fit)', () {
    Future<SketchController> adoptedControllerWithEllipseArc() async {
      final freshBackend = _FakeBackend();
      freshBackend.seedSketch('sketch-bbox-1', 'origin-bbox-1');
      freshBackend.points['center'] = {'id': 'center', 'x': 0.0, 'y': 0.0};
      freshBackend.points['major'] = {'id': 'major', 'x': 20.0, 'y': 0.0};
      freshBackend.points['minor'] = {'id': 'minor', 'x': 0.0, 'y': 5.0};
      freshBackend.points['start'] = {'id': 'start', 'x': 20.0, 'y': 0.0};
      freshBackend.points['end'] = {'id': 'end', 'x': 0.0, 'y': 5.0};
      freshBackend.ellipseArcs['ea-1'] = {
        'id': 'ea-1',
        'center_point_id': 'center',
        'major_point_id': 'major',
        'minor_point_id': 'minor',
        'start_point_id': 'start',
        'end_point_id': 'end',
        'major_axis_line_id': 'ea-1-major-line',
        'minor_axis_line_id': 'ea-1-minor-line',
        'major_radius': 20.0,
        'minor_radius': 5.0,
        'rotation': 0.0,
        'construction': false,
      };
      freshBackend.lines['ea-1-major-line'] = {
        'id': 'ea-1-major-line',
        'start_point_id': 'center',
        'end_point_id': 'major',
        'length': 20.0,
        'construction': true,
      };
      freshBackend.lines['ea-1-minor-line'] = {
        'id': 'ea-1-minor-line',
        'start_point_id': 'center',
        'end_point_id': 'minor',
        'length': 5.0,
        'construction': true,
      };
      final mockClient = MockClient((request) async => freshBackend.handle(request));
      final freshController = SketchController(api: SketchApiClient(httpClient: mockClient));
      await freshController.adoptSketch('sketch-bbox-1');
      return freshController;
    }

    test(
        'bug fix (on-device feedback: "the zoom level feels clamped, can\'t zoom out beyond a '
        'certain level" after drawing an ellipse): an EllipseArc-only sketch is bounded by its own '
        'majorRadius square, not just its own defining Points - the origin Point alone (0,0) would '
        'otherwise undersize Zoom to Fit for a sketch whose only real content is an EllipseArc far '
        'from the origin\'s own immediate neighbourhood', () async {
      final freshController = await adoptedControllerWithEllipseArc();

      final box = freshController.geometryBoundingBox;

      expect(box, isNotNull);
      // Conservative majorRadius-square around the arc's own centre (0,0),
      // radius 20 - covers every Point already (start/major both sit
      // exactly on that square's own edge), but the point-only bound would
      // still have found them; this is really guarding against a *rotated*
      // partial ellipse whose curve bulges beyond its own start/end Points'
      // own straight-line extent, which the square catches and a plain
      // per-Point bound would not.
      expect(box!.left, closeTo(-20.0, 1e-9));
      expect(box.right, closeTo(20.0, 1e-9));
      expect(box.top, closeTo(-20.0, 1e-9));
      expect(box.bottom, closeTo(20.0, 1e-9));
    });
  });
  // --- Point Merge (docs/point-merge-and-vr-sketcher-plan.md, M2) ----------------------------------------------------------------------------------

  group('Point Merge', () {
    late _FakeBackend mergeBackend;
    late SketchController merging;

    /// Two lines that nearly meet: line-1 runs a (10,10) -> b (20,10), line-2 runs b2 (20,10) -> c (30,30), and b and b2 are two Points stacked on
    /// each other with nothing tying them. `rect` is a rectangle drawn separately, `lone` a Point on its own.
    Future<SketchController> seeded() async {
      mergeBackend = _FakeBackend();
      mergeBackend.seedSketch('sketch-m', 'origin-m');
      mergeBackend.points['a'] = {'id': 'a', 'x': 10.0, 'y': 10.0};
      mergeBackend.points['b'] = {'id': 'b', 'x': 20.0, 'y': 10.0};
      mergeBackend.points['b2'] = {'id': 'b2', 'x': 20.0, 'y': 10.0};
      mergeBackend.points['c'] = {'id': 'c', 'x': 30.0, 'y': 30.0};
      mergeBackend.points['lone'] = {'id': 'lone', 'x': 60.0, 'y': 60.0};
      mergeBackend.lines['line-1'] = {'id': 'line-1', 'start_point_id': 'a', 'end_point_id': 'b', 'length': 10.0, 'construction': false};
      mergeBackend.lines['line-2'] = {'id': 'line-2', 'start_point_id': 'b2', 'end_point_id': 'c', 'length': 22.4, 'construction': false};
      mergeBackend.constraints['horizontal-1'] = {
        'id': 'horizontal-1',
        'type': 'horizontal',
        'line_id': 'line-1',
        'point_a_id': 'a',
        'point_b_id': 'b',
      };
      final client = MockClient((request) async => mergeBackend.handle(request));
      merging = SketchController(api: SketchApiClient(httpClient: client));
      await merging.adoptSketch('sketch-m');
      return merging;
    }

    void pick(SketchController c, Iterable<String> ids) {
      for (final id in ids) {
        c.selectEntity(SketchSelection(kind: SelectionKind.point, id: id));
      }
    }

    test('Merge is offered for two or more Points, not for one, the origin, or two Points of one line', () async {
      await seeded();
      pick(merging, ['b']);
      expect(merging.canApplyConstraint(ConstraintOptionType.merge), isFalse);
      pick(merging, ['b2']);
      expect(merging.canApplyConstraint(ConstraintOptionType.merge), isTrue);
      expect(merging.canApplyConstraint(ConstraintOptionType.coincident), isTrue);
      pick(merging, ['lone']);
      expect(merging.canApplyConstraint(ConstraintOptionType.merge), isTrue, reason: 'three Points: Merge only');
      expect(merging.canApplyConstraint(ConstraintOptionType.coincident), isFalse);

      merging.closeRibbon();
      pick(merging, ['a', 'b']); // the two ends of line-1
      expect(merging.canApplyConstraint(ConstraintOptionType.merge), isFalse);

      merging.closeRibbon();
      pick(merging, [merging.originPointId!, 'lone']);
      expect(merging.canApplyConstraint(ConstraintOptionType.merge), isFalse);
    });

    test('a circle quadrant Point is not offered Merge', () async {
      await seeded();
      mergeBackend.points['ctr'] = {'id': 'ctr', 'x': 100.0, 'y': 100.0};
      mergeBackend.points['rim'] = {'id': 'rim', 'x': 105.0, 'y': 100.0};
      mergeBackend.points['north'] = {'id': 'north', 'x': 100.0, 'y': 105.0};
      mergeBackend.circles['circle-1'] = {
        'id': 'circle-1',
        'center_point_id': 'ctr',
        'radius_point_id': 'rim',
        'radius': 5.0,
        'cardinal_point_ids': ['north', 'rim', 'rim', 'rim'],
        'construction': false,
      };
      final client = MockClient((request) async => mergeBackend.handle(request));
      final fresh = SketchController(api: SketchApiClient(httpClient: client));
      await fresh.adoptSketch('sketch-m');
      pick(fresh, ['north', 'lone']);
      expect(fresh.canApplyConstraint(ConstraintOptionType.merge), isFalse);
    });

    test('merging reloads the sketch: one Point fewer, both lines on the kept Point, the selection cleared', () async {
      await seeded();
      final before = merging.points.length;
      pick(merging, ['b', 'b2']);
      await merging.mergeSelectedPoints();

      expect(merging.errorMessage, isNull);
      expect(merging.points.length, before - 1);
      expect(merging.points.containsKey('b2'), isFalse);
      expect(merging.lines['line-1']!.endPointId, 'b');
      expect(merging.lines['line-2']!.startPointId, 'b');
      expect(merging.selectionSet, isEmpty);
      expect(merging.ribbonVisible, isFalse);
    });

    test('the Point with more constraints is the one that stays, and it is the one ringed', () async {
      await seeded();
      pick(merging, ['b2', 'b']); // b2 first, but b carries the Horizontal
      expect(merging.mergeKeepPointId, 'b');
      await merging.mergeSelectedPoints();
      expect(merging.lines['line-2']!.startPointId, 'b');
    });

    test('undo restores both Points and the original line ends', () async {
      await seeded();
      pick(merging, ['b', 'b2']);
      await merging.mergeSelectedPoints();
      expect(merging.points.containsKey('b2'), isFalse);

      await merging.undo();

      expect(mergeBackend.restoreCount, 1);
      expect(merging.points.containsKey('b2'), isTrue);
      expect(merging.lines['line-2']!.startPointId, 'b2');
      expect(merging.lines['line-1']!.endPointId, 'b');
    });

    test('draw, merge, undo, undo: the older undo entry runs after the merge was undone', () async {
      await seeded();
      merging.selectDrawTool(SketchTool.point);
      await merging.handleCanvasTap(90, 90);
      final drawn = merging.points.keys.where((id) => id.startsWith('point-')).single;
      merging.exitToSelectMode();
      pick(merging, ['b', 'b2']);
      await merging.mergeSelectedPoints();

      await merging.undo(); // the merge
      await merging.undo(); // the drawn Point

      expect(merging.errorMessage, isNull);
      expect(merging.points.containsKey(drawn), isFalse);
      expect(merging.points.containsKey('b2'), isTrue);
    });

    test('a refusal shows the server\'s words and changes nothing', () async {
      await seeded();
      mergeBackend.mergeRefusal = {
        'type': 'merge_refused',
        'reason': 'dimension_between',
        'message': 'A dimension holds these points 12 apart. Delete it first.',
        'ids': ['x'],
      };
      pick(merging, ['b', 'b2']);
      final pointsBefore = merging.points.length;
      await merging.mergeSelectedPoints();

      expect(merging.errorMessage, contains('A dimension holds these points 12 apart'));
      expect(merging.points.length, pointsBefore);
      expect(merging.points.containsKey('b2'), isTrue);
      expect(mergeBackend.restoreCount, 0);
    });

    test('a selected Coincident glyph offers Merge for its two Points', () async {
      await seeded();
      mergeBackend.constraints['coincident-1'] = {'id': 'coincident-1', 'type': 'coincident', 'point_a_id': 'b', 'point_b_id': 'b2'};
      final client = MockClient((request) async => mergeBackend.handle(request));
      final fresh = SketchController(api: SketchApiClient(httpClient: client));
      await fresh.adoptSketch('sketch-m');

      fresh.selectConstraint('coincident-1');
      expect(fresh.canApplyConstraint(ConstraintOptionType.merge), isTrue);
      await fresh.applyConstraintOption(ConstraintOptionType.merge);

      expect(fresh.points.containsKey('b2'), isFalse);
      expect(fresh.constraints.containsKey('coincident-1'), isFalse, reason: 'the merge removed the Coincident it came from');
    });

    test('pick cycling: a second tap on a selected Point adds the Point stacked under it', () async {
      await seeded();
      await merging.handleCanvasTap(20, 10, 2.0);
      expect(merging.selectionSet.length, 1);
      final first = merging.selectionSet.single.id;
      expect(first, anyOf('b', 'b2'));

      await merging.handleCanvasTap(20, 10, 2.0);

      expect(merging.selectionSet.map((s) => s.id).toSet(), {'b', 'b2'});
      expect(merging.canApplyConstraint(ConstraintOptionType.merge), isTrue);
    });

    test('pick cycling does not fire away from a stack: a tap on a lone selected Point leaves the selection alone', () async {
      await seeded();
      await merging.handleCanvasTap(60, 60, 2.0);
      expect(merging.selectionSet.single.id, 'lone');
      await merging.handleCanvasTap(60, 60, 2.0);
      expect(merging.selectionSet.single.id, 'lone');
    });
  });

  // --- Part A of docs/bug-report-2026-11-18-plan.md: one dimension previewed at the cursor, chosen in a drawer, dropped by a click ------

  group('dimension preview at the cursor (bug report 2026-11-18, part A)', () {
    Future<void> drawLine(double x1, double y1, double x2, double y2) async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(x1, y1);
      await controller.handleCanvasTap(x2, y2);
      controller.finishChain();
    }

    Future<void> drawPoint(double x, double y) async {
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(x, y);
    }

    Future<void> drawCircle(double cx, double cy, double r) async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(cx, cy);
      await controller.handleCanvasTap(cx + r, cy);
    }

    List<String> optionKeys() => controller.pendingDimensionOptions.map((g) => g.key).toList();

    test('one line: Length (default), Horizontal length, Vertical length; the cursor does not change the kind', () async {
      await drawLine(2, 2, 12, 7);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(10, 6); // on the line, away from its midpoint

      // Part D added the angle to horizontal.
      expect(optionKeys(), ['length', 'h', 'v', 'horizontalAngle']);
      expect(controller.pendingDimensionKind, GhostKind.length);
      expect(controller.ghosts.length, 1);
      controller.moveCursorToSketchPoint(7, 30); // above the line's box: a point pair would go horizontal, a line does not
      expect(controller.pendingDimensionKey, 'length');
      expect(
        controller.pendingDimensionOptions.map((g) => g.displayLabel),
        ['Length', 'Horizontal length', 'Vertical length', 'Angle to horizontal'],
      );
    });

    test('the preview is laid out from the cursor by the label-drag rules, and follows it', () async {
      await drawLine(2, 2, 12, 7);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(10, 6);

      controller.moveCursorToSketchPoint(4, 12);
      final first = controller.pendingPlacementFromCursor();
      expect(first, LabelDragResolver.linear(a: (2, 2), b: (12, 7), p: (4, 12)));
      controller.moveCursorToSketchPoint(9, -3);
      expect(controller.pendingPlacementFromCursor(), isNot(first));

      // The overlay item the 3D view draws carries that placement, and a "?" for the value.
      final item = controller.dimensionGhostOverlayItems().whereType<ConstraintLinearDimensionItem>().single;
      expect(item.text, '?');
      expect(item.sketchLocalOffsetDistance, controller.pendingPlacementFromCursor()!.offset);
      expect(item.sketchLocalAlongOffset, controller.pendingPlacementFromCursor()!.along);
    });

    test('horizontal / vertical length of a line: the drawer picks it, it stays, and confirm saves orientation and placement', () async {
      await drawLine(2, 2, 12, 7);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(10, 6);

      expect(controller.selectPendingDimensionKind('h'), isTrue);
      expect(controller.pendingDimensionKind, GhostKind.horizontal);
      controller.moveCursorToSketchPoint(7, -9);
      expect(controller.pendingDimensionKey, 'h');
      expect(controller.pendingPlacementFromCursor(), LabelDragResolver.linear(a: (2, 2), b: (12, 7), orientation: 'horizontal', p: (7, -9)));

      await controller.handleCanvasTap(7, -9); // empty space: drops it
      expect(controller.activeGhostKey, 'h');
      await controller.confirmGhostValue('h', 12.0);

      final saved = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(saved.orientation, 'horizontal');
      expect(saved.distance, 12.0);
      final placement = controller.labelPlacementFor(saved.id)!;
      expect(placement, LabelDragResolver.linear(a: (2, 2), b: (12, 7), orientation: 'horizontal', p: (7, -9)));
      await Future<void>.delayed(Duration.zero);
      expect(backend.labelWrites.single['id'], saved.id);
      expect(backend.labelWrites.single['offset'], placement.offset);
    });

    test('a circle: Diameter first (the default), then Radius', () async {
      await drawCircle(0, 0, 10);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(10 * math.cos(math.pi / 4), 10 * math.sin(math.pi / 4));

      expect(optionKeys(), ['diameter', 'radius']);
      expect(controller.pendingDimensionKind, GhostKind.diameter);
      // The preview is a radial dimension placed by the radial rule.
      controller.moveCursorToSketchPoint(-20, 5);
      final placement = controller.pendingPlacementFromCursor()!;
      expect(placement.angle, isNotNull);
      expect(placement.leg, isNotNull);
      final item = controller.dimensionGhostOverlayItems().whereType<ConstraintRadialDimensionItem>().single;
      expect(item.isDiameter, isTrue);
      expect(item.text, '⌀?');

      await controller.handleCanvasTap(-20, 5);
      await controller.confirmGhostValue('diameter', 40.0);
      final saved = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(saved.distance, 20.0);
      expect(controller.labelPlacementFor(saved.id), placement);
    });

    test('an arc: Radius (the default), then Diameter', () async {
      controller.selectDrawTool(SketchTool.arc);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 0);
      await controller.handleCanvasTap(0, 5);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(5 * math.sqrt(0.5), 5 * math.sqrt(0.5));

      expect(optionKeys(), ['radius', 'diameter', 'arcLength']); // part D added the arc length
      expect(controller.pendingDimensionKind, GhostKind.radius);
    });

    test('two points: the kind follows the cursor (above / below: horizontal, left / right: vertical, else aligned) until the drawer picks', () async {
      await drawPoint(2, 2);
      await drawPoint(12, 7);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(12, 7);

      expect(optionKeys().toSet(), {'linear', 'h', 'v'});
      controller.moveCursorToSketchPoint(7, 20); // above the pair's box
      expect(controller.pendingDimensionKind, GhostKind.horizontal);
      controller.moveCursorToSketchPoint(7, -20); // below
      expect(controller.pendingDimensionKind, GhostKind.horizontal);
      controller.moveCursorToSketchPoint(30, 4); // right of it
      expect(controller.pendingDimensionKind, GhostKind.vertical);
      controller.moveCursorToSketchPoint(-30, 4); // left of it
      expect(controller.pendingDimensionKind, GhostKind.vertical);
      controller.moveCursorToSketchPoint(7, 4); // inside the box
      expect(controller.pendingDimensionKind, GhostKind.linear);
      controller.moveCursorToSketchPoint(30, 30); // a corner region
      expect(controller.pendingDimensionKind, GhostKind.linear);

      expect(controller.pendingKindChosenInDrawer, isFalse);
      controller.selectPendingDimensionKind('v');
      controller.moveCursorToSketchPoint(7, 20); // would be horizontal by the cursor rule; the drawer's choice stays
      expect(controller.pendingDimensionKind, GhostKind.vertical);
    });

    test('dropping freezes the kind and placement: later cursor moves do not change them, and confirm uses the frozen kind', () async {
      await drawPoint(2, 2);
      await drawPoint(12, 7);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(12, 7);

      controller.moveCursorToSketchPoint(7, 20);
      final atDrop = controller.pendingPlacementFromCursor();
      await controller.handleCanvasTap(7, 20); // empty space
      expect(controller.activeGhostKey, 'h');
      expect(controller.pendingDimensionKind, GhostKind.horizontal);

      controller.moveCursorToSketchPoint(50, 4); // would be vertical now
      expect(controller.pendingDimensionKind, GhostKind.horizontal);
      expect(controller.ghostPlacement(controller.pendingDimensionGhost!), atDrop);

      await controller.confirmGhostValue('h', 10.0);
      final saved = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(saved.orientation, 'horizontal');
      expect(controller.labelPlacementFor(saved.id), atDrop);
      expect(controller.ghosts, isEmpty);
    });

    test('a click on another entity changes the pick instead of dropping', () async {
      await drawPoint(2, 2);
      await drawPoint(12, 7);
      await drawPoint(20, 3);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(12, 7);
      expect(controller.pendingDimensionGhost, isNotNull);

      // A third point changes the pick (part D: three Points make a three-point angle), it does not drop.
      await controller.handleCanvasTap(20, 3);
      expect(controller.activeGhostKey, isNull);
      expect(controller.dimensionSelection, hasLength(3));
      expect(controller.pendingDimensionKey, 'pointAngle');
      expect(controller.constraints.values.whereType<DistanceConstraintDto>(), isEmpty);
    });

    test('Esc / right-click / back: an open editor goes back to the preview, then the preview back to picking', () async {
      await drawPoint(2, 2);
      await drawPoint(12, 7);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(12, 7);
      controller.moveCursorToSketchPoint(7, 20);
      await controller.handleCanvasTap(7, 20);
      expect(controller.activeGhostKey, isNotNull);

      expect(controller.cancelDimensionStep(), isTrue);
      expect(controller.activeGhostKey, isNull);
      expect(controller.pendingDimensionGhost, isNotNull); // the preview is back

      expect(controller.cancelDimensionStep(), isTrue);
      expect(controller.dimensionSelection, isEmpty);
      expect(controller.ghosts, isEmpty);
      expect(controller.mode, SketchMode.dimension); // still in the tool

      expect(controller.cancelDimensionStep(), isFalse); // nothing left to cancel
    });

    test('a tap on empty space with nothing picked still leaves the tool, and with no preview still clears the pick', () async {
      await drawPoint(2, 2);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2); // a lone point: nothing to dimension
      expect(controller.dimensionSelection, hasLength(1));
      expect(controller.pendingDimensionOptions, isEmpty);
      await controller.handleCanvasTap(40, 40);
      expect(controller.dimensionSelection, isEmpty);
      await controller.handleCanvasTap(40, 40);
      expect(controller.mode, SketchMode.select);
    });

    test('point + line: Perpendicular is the default (a PointLineDistanceConstraint), then Horizontal, Vertical, Aligned to the nearer end', () async {
      await drawLine(0, 10, 20, 10);
      await drawPoint(8, 3);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 3);
      await controller.handleCanvasTap(4, 10.05); // on the line, off its midpoint

      expect(optionKeys(), ['perpendicular', 'h', 'v', 'linear']);
      expect(controller.pendingDimensionKind, GhostKind.pointLine);
      controller.moveCursorToSketchPoint(14, 6);
      expect(controller.pendingDimensionKind, GhostKind.pointLine); // the cursor does not change it
      final ghost = controller.pendingDimensionGhost!;
      expect(controller.currentGhostValue(ghost), closeTo(7.0, 1e-9));
      expect(controller.pendingPlacementFromCursor(), LabelDragResolver.linear(a: (8, 3), b: (8, 10), p: (14, 6)));

      await controller.handleCanvasTap(14, 6);
      expect(controller.activeGhostKey, 'perpendicular');
      await controller.confirmGhostValue('perpendicular', 5.0);

      final saved = controller.constraints.values.whereType<PointLineDistanceConstraintDto>().single;
      expect(saved.distance, 5.0);
      expect(controller.labelPlacementFor(saved.id), LabelDragResolver.linear(a: (8, 3), b: (8, 10), p: (14, 6)));
      expect(controller.constraints.values.whereType<DistanceConstraintDto>().where((c) => !c.provisional), isEmpty);
    });

    test('point + line: the Horizontal option measures to the line\'s nearer end', () async {
      await drawLine(0, 10, 20, 10);
      await drawPoint(8, 3);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 3);
      await controller.handleCanvasTap(4, 10.05);
      final lineStart = controller.points.values.firstWhere((p) => p.x == 0 && p.y == 10);

      controller.selectPendingDimensionKind('h');
      final ghost = controller.pendingDimensionGhost!;
      expect(ghost.kind, GhostKind.horizontal);
      expect(ghost.pointBId, lineStart.id);
      expect(controller.currentGhostValue(ghost), closeTo(8.0, 1e-9));
    });

    test('a point that is an end of the line offers no dimension to it', () async {
      await drawLine(0, 10, 20, 10);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(20, 10); // the line's end point
      await controller.handleCanvasTap(4, 10.05); // the line
      expect(controller.pendingDimensionOptions, isEmpty);
    });

    test('two parallel lines: Distance; two other lines: Angle', () async {
      await drawLine(0, 0, 10, 0);
      await drawLine(0, 6, 10, 6);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(8, 0.05);
      await controller.handleCanvasTap(8, 6.05);
      expect(optionKeys(), ['lineDistance']);
      expect(controller.pendingDimensionKind, GhostKind.lineDistance);
      controller.moveCursorToSketchPoint(5, 3);
      final ghost = controller.pendingDimensionGhost!;
      expect(
        controller.pendingPlacementFromCursor(),
        LabelDragResolver.lineDistance(line1Start: (0, 0), line1End: (10, 0), line2Start: (0, 6), p: (5, 3)),
      );
      expect(controller.ghostAsConstraint(ghost), isA<LineDistanceConstraintDto>());
    });

    test('point + circle: the centre distance, by cursor (Aligned / Horizontal / Vertical), to the centre Point', () async {
      await drawCircle(20, 20, 4);
      await drawPoint(2, 2);
      final circle = controller.circles.values.single;
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(20 + 4 * math.cos(math.pi / 4), 20 + 4 * math.sin(math.pi / 4)); // on the rim, off the cardinals

      // Part D added the minimum and maximum distances (offered after the centre distances, chosen in the drawer).
      expect(optionKeys().toSet(), {'linear', 'h', 'v', 'minDistance', 'maxDistance'});
      expect(controller.pendingDimensionGhost!.pointBId, circle.centerPointId);
      controller.moveCursorToSketchPoint(10, 40); // above the box of the point and the centre
      expect(controller.pendingDimensionKind, GhostKind.horizontal);
      await controller.handleCanvasTap(10, 40);
      await controller.confirmGhostValue('h', 18.0);
      final saved = controller.constraints.values.whereType<DistanceConstraintDto>().where((c) => !c.provisional && c.orientation == 'horizontal').single;
      expect({saved.pointAId, saved.pointBId}, contains(circle.centerPointId));
      expect(saved.distance, 18.0);
    });

    test('two circles: the centre distance by cursor', () async {
      await drawCircle(0, 0, 3);
      await drawCircle(30, 10, 4);
      final centres = controller.circles.values.map((c) => c.centerPointId).toSet();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(3 * math.cos(math.pi / 4), 3 * math.sin(math.pi / 4));
      await controller.handleCanvasTap(30 + 4 * math.cos(math.pi / 4), 10 + 4 * math.sin(math.pi / 4));

      expect(optionKeys().toSet(), {'linear', 'h', 'v', 'minDistance', 'maxDistance'}); // part D added the gap and the overall size
      final ghost = controller.pendingDimensionGhost!;
      expect({ghost.pointAId, ghost.pointBId}, centres);
      controller.moveCursorToSketchPoint(15, 5); // inside the centres' box
      expect(controller.pendingDimensionKind, GhostKind.linear);
    });

    test('line + circle: the perpendicular distance from the centre (a PointLineDistanceConstraint on the centre)', () async {
      await drawLine(0, 0, 40, 0);
      await drawCircle(20, 15, 4);
      final circle = controller.circles.values.single;
      controller.enterDimensionMode();
      await controller.handleCanvasTap(5, 0.05);
      await controller.handleCanvasTap(20 + 4 * math.cos(math.pi / 4), 15 + 4 * math.sin(math.pi / 4));

      // Part D added the tangent-side and far-side distances.
      expect(optionKeys(), ['perpendicular', 'tangentDistance', 'farDistance']);
      expect(controller.pendingDimensionOptions.first.displayLabel, 'Perpendicular from centre');
      expect(controller.pendingDimensionKey, 'perpendicular'); // still the default
      expect(controller.currentGhostValue(controller.pendingDimensionGhost!), closeTo(15.0, 1e-9));
      controller.moveCursorToSketchPoint(30, 8);
      await controller.handleCanvasTap(30, 8);
      await controller.confirmGhostValue('perpendicular', 12.0);
      final saved = controller.constraints.values.whereType<PointLineDistanceConstraintDto>().single;
      expect(saved.pointId, circle.centerPointId);
      expect(saved.distance, 12.0);
    });

    test('the ribbon chips still jump straight to the editor, with no dropped placement', () async {
      await drawCircle(0, 0, 10);
      final circleId = controller.circles.keys.single;
      await controller.addRadiusDimensionFor(SketchSelection(kind: SelectionKind.circle, id: circleId), diameter: true);
      expect(controller.activeGhostKey, 'diameter');
      await controller.confirmGhostValue('diameter', 30.0);
      final saved = controller.constraints.values.whereType<DistanceConstraintDto>().single;
      expect(saved.distance, 15.0);
      expect(controller.labelPlacementFor(saved.id), isNull);
    });

    test('an ellipse: Major radius first, then the other axis; the preview is a tip-to-tip length like the confirmed one', () async {
      controller.selectDrawTool(SketchTool.ellipse);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 0);
      await controller.handleCanvasTap(5, 4);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(10 * math.cos(math.pi / 4), 4 * math.sin(math.pi / 4)); // on the boundary

      expect(optionKeys(), ['majorradius', 'majordiameter', 'minorradius', 'minordiameter']);
      expect(controller.pendingDimensionOptions.map((g) => g.displayLabel), ['Major radius', 'Major diameter', 'Minor radius', 'Minor diameter']);
      controller.moveCursorToSketchPoint(0, -15);
      final item = controller.dimensionGhostOverlayItems().whereType<ConstraintLinearDimensionItem>().single;
      expect(item.sketchLocalOffsetDistance, isNotNull);
      await controller.handleCanvasTap(0, -15);
      await controller.confirmGhostValue('majorradius', 12.0);
      expect(controller.errorMessage, isNull);
    });
  });


  // Bug report 2026-11-18 part D: the new dimension types through the dimension tool (offered for the pick, previewed, dropped,
  // confirmed into the constraint, label placed and drawn).
  group('part D dimension types', () {
    Future<String> drawQuarterArc() async {
      controller.selectDrawTool(SketchTool.arc);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(5, 0);
      await controller.handleCanvasTap(0, 5);
      return controller.arcs.keys.single;
    }

    test('an arc offers Arc length after Radius and Diameter; confirming makes an arc_length constraint where it was dropped', () async {
      final arcId = await drawQuarterArc();
      controller.enterDimensionMode();
      final onRim = 5 * math.sqrt(0.5);
      await controller.handleCanvasTap(onRim, onRim);
      expect(controller.pendingDimensionOptions.map((g) => g.displayLabel), ['Radius', 'Diameter', 'Arc length']);
      expect(controller.selectPendingDimensionKind('arcLength'), isTrue);
      final ghost = controller.pendingDimensionGhost!;
      expect(ghost.kind, GhostKind.typed);
      // The preview's value is the arc's length now: a quarter of a radius-5 circle.
      expect(controller.currentGhostValue(ghost), closeTo(5 * math.pi / 2, 1e-9));
      final preview = controller.ghostAsConstraint(ghost);
      expect(preview, isA<ArcLengthConstraintDto>());
      // The preview is laid out in the 3D overlay as well (the flat canvas paints the same layout).
      expect(controller.dimensionGhostOverlayItems().whereType<ConstraintLaidOutDimensionItem>(), hasLength(1));

      // Drop it outside the arc, then confirm.
      controller.cursorX = 6;
      controller.cursorY = 6;
      expect(controller.dropPendingDimension(), isTrue);
      final dropped = controller.ghostPlacement(controller.pendingDimensionGhost!);
      expect(dropped?.leg, closeTo(6 * math.sqrt(2) - 5, 1e-9));
      await controller.confirmGhostValue('arcLength', 6.0);

      expect(controller.errorMessage, isNull);
      final made = controller.constraints.values.whereType<ArcLengthConstraintDto>().single;
      expect(made.arcId, arcId);
      expect(made.length, 6.0);
      expect(controller.labelPlacementFor(made.id)?.leg, closeTo(dropped!.leg!, 1e-9));
      final posted = backend.requestLog.where((r) => r.startsWith('POST') && r.endsWith('/constraints'));
      expect(posted, isNotEmpty);
      // Drawn as a laid-out dimension with its value, and its value is editable from the ribbon.
      final item = controller.constraintOverlayItems().whereType<ConstraintLaidOutDimensionItem>().single;
      expect(item.text, '⌒6.00');
      controller.selectConstraint(made.id);
      expect(controller.selectedConstraintValue, 6.0);
      expect(controller.selectedConstraintIsAngle, isFalse);
    });

    test('a second Arc length on the same arc edits the first instead of adding one', () async {
      await drawQuarterArc();
      controller.enterDimensionMode();
      final onRim = 5 * math.sqrt(0.5);
      await controller.handleCanvasTap(onRim, onRim);
      controller.selectPendingDimensionKind('arcLength');
      await controller.confirmGhostValue('arcLength', 6.0);
      controller.enterDimensionMode();
      await controller.handleCanvasTap(onRim, onRim);
      controller.selectPendingDimensionKind('arcLength');
      await controller.confirmGhostValue('arcLength', 7.0);
      final all = controller.constraints.values.whereType<ArcLengthConstraintDto>();
      expect(all, hasLength(1));
      expect(all.single.length, 7.0);
    });

    test('deleting the arc takes its arc length with it', () async {
      final arcId = await drawQuarterArc();
      controller.enterDimensionMode();
      final onRim = 5 * math.sqrt(0.5);
      await controller.handleCanvasTap(onRim, onRim);
      controller.selectPendingDimensionKind('arcLength');
      await controller.confirmGhostValue('arcLength', 6.0);
      final made = controller.constraints.values.whereType<ArcLengthConstraintDto>().single;
      final arc = controller.arcs[arcId]!;
      final cascade = controller.computeDeleteCascade([SketchSelection(kind: SelectionKind.point, id: arc.endPointId)]);
      expect(cascade.constraints, contains(made.id));
    });

    test('a line offers Angle to horizontal; the pointer picks the end and the side, the drop freezes them, confirm sends them', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(10, 3);
      controller.exitToSelectMode();
      final lineId = controller.lines.keys.single;
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 0.6); // on the line, away from its midpoint snap
      expect(controller.pendingDimensionOptions.map((g) => g.displayLabel), contains('Angle to horizontal'));
      expect(controller.selectPendingDimensionKind('horizontalAngle'), isTrue);
      final ghost = controller.pendingDimensionGhost!;
      // Near the start, right of it: the angle at the start against +x, about 16.7 degrees.
      controller.cursorX = 3;
      controller.cursorY = -1;
      var preview = controller.ghostAsConstraint(ghost) as HorizontalAngleConstraintDto;
      expect(preview.quadrant, 0);
      expect(controller.currentGhostValue(ghost), closeTo(math.atan2(3, 10) * 180 / math.pi, 1e-9));
      // Near the end, left of it: the angle at the end against -x - the same 16.7, drawn at the other end.
      controller.cursorX = 8;
      controller.cursorY = 5;
      preview = controller.ghostAsConstraint(ghost) as HorizontalAngleConstraintDto;
      expect(preview.quadrant, 3);
      expect(controller.dropPendingDimension(), isTrue);
      // The pointer going elsewhere no longer changes which angle it is.
      controller.cursorX = 12;
      controller.cursorY = 5;
      expect((controller.ghostAsConstraint(ghost) as HorizontalAngleConstraintDto).quadrant, 3);
      await controller.confirmGhostValue('horizontalAngle', 30.0);
      expect(controller.errorMessage, isNull);
      final made = controller.constraints.values.whereType<HorizontalAngleConstraintDto>().single;
      expect(made.lineId, lineId);
      expect(made.quadrant, 3);
      expect(made.angleDegrees, 30.0);
      final item = controller.constraintOverlayItems().whereType<ConstraintLaidOutDimensionItem>().single;
      expect(item.text, '30.0°');
      controller.selectConstraint(made.id);
      expect(controller.selectedConstraintIsAngle, isTrue);
      expect(controller.selectedConstraintValue, 30.0);

      // Dimensioning it again on the other side edits the same constraint, value and quadrant.
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 0.6); // on the line, away from its midpoint snap
      controller.selectPendingDimensionKind('horizontalAngle');
      controller.cursorX = 3;
      controller.cursorY = -1;
      controller.dropPendingDimension();
      await controller.confirmGhostValue('horizontalAngle', 40.0);
      final edited = controller.constraints.values.whereType<HorizontalAngleConstraintDto>().single;
      expect(edited.id, made.id);
      expect(edited.angleDegrees, 40.0);
      expect(edited.quadrant, 0);
    });

    test('three Points picked (vertex first) make a three-point angle; the pointer picks the sector', () async {
      controller.selectDrawTool(SketchTool.point);
      for (final (x, y) in [(2.0, 2.0), (12.0, 2.0), (8.0, 10.0)]) {
        await controller.handleCanvasTap(x, y);
      }
      final ids = controller.points.keys.where((id) => id != controller.originPointId).toList();
      expect(ids, hasLength(3));
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(12, 2);
      expect(controller.dimensionSelection, hasLength(2)); // two Points: the point-pair dimensions
      await controller.handleCanvasTap(8, 10);
      expect(controller.dimensionSelection, hasLength(3));
      expect(controller.pendingDimensionOptions.map((g) => g.displayLabel), ['Angle']);
      final ghost = controller.pendingDimensionGhost!;
      // Inside the angle: quadrant 0, the angle itself (atan2(8, 6), about 53.1 degrees).
      controller.cursorX = 6;
      controller.cursorY = 4;
      expect((controller.ghostAsConstraint(ghost) as PointAngleConstraintDto).quadrant, 0);
      expect(controller.currentGhostValue(ghost), closeTo(math.atan2(8, 6) * 180 / math.pi, 1e-9));
      // Behind the first ray: its supplement.
      controller.cursorX = -2;
      controller.cursorY = 5;
      expect((controller.ghostAsConstraint(ghost) as PointAngleConstraintDto).quadrant, 1);
      expect(controller.currentGhostValue(ghost), closeTo(180 - math.atan2(8, 6) * 180 / math.pi, 1e-9));
      expect(controller.dropPendingDimension(), isTrue);
      await controller.confirmGhostValue('pointAngle', 120.0);
      expect(controller.errorMessage, isNull);
      final made = controller.constraints.values.whereType<PointAngleConstraintDto>().single;
      expect((made.vertexPointId, made.quadrant, made.angleDegrees), (ids[0], 1, 120.0));
      expect(controller.constraintOverlayItems().whereType<ConstraintLaidOutDimensionItem>().single.text, '120.0°');
    });

    test('a third pick that is not a Point (or a fourth) starts the pick again', () async {
      controller.selectDrawTool(SketchTool.point);
      for (final (x, y) in [(2.0, 2.0), (12.0, 2.0), (8.0, 10.0), (20.0, 20.0)]) {
        await controller.handleCanvasTap(x, y);
      }
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(30, 0);
      await controller.handleCanvasTap(40, 0);
      controller.exitToSelectMode();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(12, 2);
      await controller.handleCanvasTap(32, 0); // a line
      expect(controller.dimensionSelection.single.kind, SelectionKind.line);
      await controller.handleCanvasTap(2, 2);
      expect(controller.dimensionSelection, hasLength(2)); // a line and a Point
      await controller.handleCanvasTap(12, 2);
      expect(controller.dimensionSelection.single.kind, SelectionKind.point); // not three Points: the pick starts again
      controller.exitToSelectMode();
      controller.enterDimensionMode();
      for (final (x, y) in [(2.0, 2.0), (12.0, 2.0), (8.0, 10.0), (20.0, 20.0)]) {
        await controller.handleCanvasTap(x, y);
      }
      expect(controller.dimensionSelection, hasLength(1));
    });

    test('a Point and a circle offer the minimum and maximum distances; confirming makes one with its side', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 20);
      await controller.handleCanvasTap(24, 20);
      controller.selectDrawTool(SketchTool.point);
      await controller.handleCanvasTap(2, 2);
      final circle = controller.circles.values.single;
      final pointId = controller.points.values.firstWhere((p) => p.x == 2 && p.y == 2).id;
      controller.enterDimensionMode();
      await controller.handleCanvasTap(2, 2);
      await controller.handleCanvasTap(20 + 4 * math.cos(math.pi / 4), 20 + 4 * math.sin(math.pi / 4));
      final labels = controller.pendingDimensionOptions.map((g) => g.displayLabel).toList();
      expect(labels.sublist(labels.length - 2), ['Minimum distance', 'Maximum distance']);
      expect(controller.selectPendingDimensionKind('maxDistance'), isTrue);
      final ghost = controller.pendingDimensionGhost!;
      final centreGap = math.sqrt(18 * 18 * 2);
      expect(controller.currentGhostValue(ghost), closeTo(centreGap + 4, 1e-9));
      controller.selectPendingDimensionKind('minDistance');
      expect(controller.currentGhostValue(controller.pendingDimensionGhost!), closeTo(centreGap - 4, 1e-9));
      await controller.confirmGhostValue('minDistance', 10.0);
      expect(controller.errorMessage, isNull);
      final made = controller.constraints.values.whereType<PointCircleDistanceConstraintDto>().single;
      expect((made.pointId, made.circleOrArcId, made.side, made.distance), (pointId, circle.id, 'min', 10.0));
      expect(controller.constraintOverlayItems().whereType<ConstraintLaidOutDimensionItem>().single.text, '10.00');
    });

    test('two circles offer the gap and the overall size (the gap only while they do not overlap)', () async {
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(3, 0);
      await controller.handleCanvasTap(30, 10);
      await controller.handleCanvasTap(34, 10);
      final ids = controller.circles.keys.toList();
      controller.enterDimensionMode();
      await controller.handleCanvasTap(3 * math.cos(math.pi / 4), 3 * math.sin(math.pi / 4));
      await controller.handleCanvasTap(30 + 4 * math.cos(math.pi / 4), 10 + 4 * math.sin(math.pi / 4));
      expect(controller.selectPendingDimensionKind('minDistance'), isTrue);
      final apart = math.sqrt(30 * 30 + 10 * 10);
      expect(controller.currentGhostValue(controller.pendingDimensionGhost!), closeTo(apart - 7, 1e-9));
      controller.selectPendingDimensionKind('maxDistance');
      expect(controller.currentGhostValue(controller.pendingDimensionGhost!), closeTo(apart + 7, 1e-9));
      await controller.confirmGhostValue('maxDistance', 40.0);
      expect(controller.errorMessage, isNull);
      final made = controller.constraints.values.whereType<CircleCircleDistanceConstraintDto>().single;
      expect({made.entity1Id, made.entity2Id}, ids.toSet());
      expect((made.side, made.distance), ('max', 40.0));
      expect(controller.constraintOverlayItems().whereType<ConstraintLaidOutDimensionItem>(), hasLength(1));
    });

    test('a line and a circle offer the tangent-side and far-side distances (tangent only while the line misses the circle)', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 0);
      await controller.handleCanvasTap(40, 0);
      controller.selectDrawTool(SketchTool.circle);
      await controller.handleCanvasTap(20, 15);
      await controller.handleCanvasTap(24, 15);
      controller.exitToSelectMode();
      final lineId = controller.lines.keys.single;
      final circle = controller.circles.values.single;
      controller.enterDimensionMode();
      await controller.handleCanvasTap(5, 0.05);
      await controller.handleCanvasTap(20 + 4 * math.cos(math.pi / 4), 15 + 4 * math.sin(math.pi / 4));
      expect(controller.pendingDimensionOptions.map((g) => g.displayLabel),
          ['Perpendicular from centre', 'Tangent distance', 'Far-side distance']);
      controller.selectPendingDimensionKind('tangentDistance');
      expect(controller.currentGhostValue(controller.pendingDimensionGhost!), closeTo(11, 1e-9));
      controller.selectPendingDimensionKind('farDistance');
      expect(controller.currentGhostValue(controller.pendingDimensionGhost!), closeTo(19, 1e-9));
      await controller.confirmGhostValue('farDistance', 25.0);
      expect(controller.errorMessage, isNull);
      final made = controller.constraints.values.whereType<LineCircleDistanceConstraintDto>().single;
      expect((made.lineId, made.circleOrArcId, made.side, made.distance), (lineId, circle.id, 'max', 25.0));
      // Deleting the line takes the dimension with it.
      final cascade = controller.computeDeleteCascade([SketchSelection(kind: SelectionKind.line, id: lineId)]);
      expect(cascade.constraints, contains(made.id));
    });
  });

  group('parity follow-ups F4: names from the backend, the take-back message, and the saved radius / diameter and semi / full choices', () {
    setUp(() => backend.numbering = true);

    /// Three lines in a row, drawn through the tool: the backend numbers them Line 1, 2, 3.
    Future<List<String>> threeLines() async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 5);
      await controller.handleCanvasTap(10, 5);
      controller.finishChain();
      await controller.handleCanvasTap(0, 15);
      await controller.handleCanvasTap(10, 15);
      controller.finishChain();
      await controller.handleCanvasTap(0, 25);
      await controller.handleCanvasTap(10, 25);
      controller.finishChain();
      controller.exitToSelectMode();
      return controller.lines.keys.toList();
    }

    String label(String lineId) => controller.selectionLabel(SketchSelection(kind: SelectionKind.line, id: lineId));

    Future<SketchController> reopen() async {
      final reopened = SketchController(api: SketchApiClient(httpClient: MockClient((request) async => backend.handle(request))));
      backend.sketches[controller.sketchId!] = {'id': controller.sketchId!, 'plane': 'XY', 'origin_point_id': 'origin-1'};
      await reopened.adoptSketch(controller.sketchId!);
      return reopened;
    }

    test('selectionLabel reads the backend number', () async {
      final ids = await threeLines();
      expect(ids.map(label), ['Line 1', 'Line 2', 'Line 3']);
      final pointIds = controller.points.keys.where((id) => id != controller.originPointId).toList();
      expect(controller.selectionLabel(SketchSelection(kind: SelectionKind.point, id: pointIds.first)), 'Point 1');
    });

    test('a delete leaves the others\' names alone (the old position rule renamed Line 3 to Line 2)', () async {
      final ids = await threeLines();
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: ids[1]));
      await controller.deleteSelected();
      expect(controller.lines.keys, [ids[0], ids[2]]);
      expect(label(ids[0]), 'Line 1');
      expect(label(ids[2]), 'Line 3');
    });

    test('a reload keeps the names', () async {
      final ids = await threeLines();
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: ids[0]));
      await controller.deleteSelected();
      final reopened = await reopen();
      expect(reopened.lines.keys, [ids[1], ids[2]]);
      expect([for (final id in reopened.lines.keys) reopened.selectionLabel(SketchSelection(kind: SelectionKind.line, id: id))], ['Line 2', 'Line 3']);
    });

    test('undo of a delete asks for the number the line had, so its name comes back', () async {
      final ids = await threeLines();
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: ids[1]));
      await controller.deleteSelected();
      await controller.undo();
      expect(controller.lines.length, 3);
      final back = controller.lines.keys.firstWhere((id) => !ids.contains(id));
      expect(label(back), 'Line 2');
      expect(label(ids[2]), 'Line 3');
    });

    test('dimensions are D<n>, relations are named by type', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 5);
      await controller.handleCanvasTap(10, 5);
      controller.finishChain();
      controller.exitToSelectMode();
      // A line drawn level gets its Horizontal from the drawing path (the inferred one).
      final relation = controller.constraints.values.whereType<HorizontalConstraintDto>().single;
      expect(controller.selectionLabel(SketchSelection(kind: SelectionKind.constraint, id: relation.id)), 'Horizontal 1');
    });

    test('against a backend that numbers nothing the position rule still names everything', () async {
      backend.numbering = false;
      final ids = await threeLines();
      expect(ids.map(label), ['Line 1', 'Line 2', 'Line 3']);
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: ids[0]));
      await controller.deleteSelected();
      expect(label(ids[1]), 'Line 1'); // the fallback is the position rule: it renumbers, which is why the backend number exists
    });

    test('the take-back message is plain words: the solver\'s developer detail is not shown', () async {
      controller.selectDrawTool(SketchTool.line);
      await controller.handleCanvasTap(0, 5);
      await controller.handleCanvasTap(10, 6);
      controller.finishChain();
      await controller.handleCanvasTap(0, 15);
      await controller.handleCanvasTap(10, 16);
      controller.finishChain();
      controller.exitToSelectMode();
      await controller.handleCanvasTap(8, 5.8);
      await controller.handleCanvasTap(8, 15.8);
      backend.converged = false;
      await controller.addParallelConstraint();
      expect(controller.errorMessage, "The sketch can't satisfy that constraint together with the rest, so it was not added.");
      expect(controller.errorMessage, isNot(contains('(')));
      expect(controller.errorMessage, isNot(contains('blamed')));
    });

    group('the Radius / Diameter choice is saved with the dimension', () {
      Future<String> circleDimension() async {
        controller.selectDrawTool(SketchTool.circle);
        await controller.handleCanvasTap(0, 0);
        await controller.handleCanvasTap(4, 0);
        controller.exitToSelectMode();
        final circle = controller.circles.values.single;
        await controller.addRadiusDimensionFor(SketchSelection(kind: SelectionKind.circle, id: circle.id), diameter: true);
        await controller.confirmGhostValue('diameter', 20.0);
        return controller.constraints.values.whereType<DistanceConstraintDto>().firstWhere((c) => controller.isRadiusDistanceConstraint(c) && !c.provisional).id;
      }

      test('a diameter confirmed from the ghost is written as show diameter, and a reload reads it back', () async {
        final id = await circleDimension();
        await Future<void>.delayed(Duration.zero);
        expect(controller.showsDiameterFor(id), isTrue);
        expect(backend.constraints[id]!['label'], {'show': 'diameter'});
        final reopened = await reopen();
        expect(reopened.showsDiameterFor(id), isTrue);
      });

      test('toggling back to Radius is saved too', () async {
        final id = await circleDimension();
        controller.toggleRadiusDiameterDisplay(id);
        await Future<void>.delayed(Duration.zero);
        expect(controller.showsDiameterFor(id), isFalse);
        expect(backend.constraints[id]!['label'], {'show': 'radius'});
        final reopened = await reopen();
        expect(reopened.showsDiameterFor(id), isFalse);
      });

      test('a moved label keeps the choice (the backend keeps show when a PUT carries only the placement)', () async {
        final id = await circleDimension();
        await Future<void>.delayed(Duration.zero);
        controller.beginLabelDrag(id);
        await controller.updateGrabbedPosition(6.5, 1.4);
        controller.endLabelDrag();
        await Future<void>.delayed(Duration.zero);
        expect((backend.constraints[id]!['label'] as Map)['show'], 'diameter');
        final reopened = await reopen();
        expect(reopened.showsDiameterFor(id), isTrue);
        expect(reopened.labelPlacementFor(id), isNotNull);
      });
    });

    group('an ellipse axis: Show full axis / Show semi-axis', () {
      /// An ellipse with a 40 mm semi major axis and its major-axis dimension confirmed at 40.
      Future<(String, DistanceConstraintDto)> axisDimension() async {
        controller.selectDrawTool(SketchTool.ellipse);
        await controller.handleCanvasTap(0, 0);
        await controller.handleCanvasTap(40, 0);
        await controller.handleCanvasTap(40, 20);
        controller.exitToSelectMode();
        final ellipse = controller.ellipses.values.single;
        final axis = controller.constraints.values.whereType<DistanceConstraintDto>().firstWhere((c) => c.pointAId == ellipse.centerPointId && c.pointBId == ellipse.majorPointId);
        // The user confirms the axis size: the backend clears `provisional` (the fake does not model that PATCH), the client holds the confirmed one.
        backend.constraints[axis.id]!['provisional'] = false;
        final confirmed = DistanceConstraintDto(id: axis.id, pointAId: axis.pointAId, pointBId: axis.pointBId, distance: axis.distance);
        controller.constraints[axis.id] = confirmed;
        controller.selectEntity(SketchSelection(kind: SelectionKind.constraint, id: axis.id));
        return (axis.id, confirmed);
      }

      test('with no saved choice it shows the full axis, tip to tip, twice the stored value', () async {
        final (id, axis) = await axisDimension();
        expect(controller.selectedEllipseAxisConstraintId, id);
        expect(controller.showsFullAxisFor(id), isTrue);
        expect(controller.displayFactorFor(id), 2.0);
        expect(controller.ellipseAxisDisplayValue(axis), 2 * axis.distance);
        final ellipse = controller.ellipses.values.single;
        expect(controller.ellipseAxisForDistanceConstraint(axis), (ellipse.majorPointNegId, ellipse.majorPointId));
      });

      test('Show semi-axis draws centre to tip with the stored value, and the editor reads and writes the stored value', () async {
        final (id, axis) = await axisDimension();
        controller.toggleAxisDisplay(id);
        expect(controller.showsFullAxisFor(id), isFalse);
        expect(controller.displayFactorFor(id), 1.0);
        expect(controller.ellipseAxisDisplayValue(axis), axis.distance);
        final ellipse = controller.ellipses.values.single;
        expect(controller.ellipseAxisForDistanceConstraint(axis), (ellipse.centerPointId, ellipse.majorPointId));
        expect(controller.selectedConstraintValue, axis.distance);
      });

      test('the toggle round-trips: show full, edit 80, stored 40; and a reload keeps the choice', () async {
        final (id, axis) = await axisDimension();
        // Default is the full axis: the editor shows 2 x the stored value, and typing 80 stores 40.
        expect(controller.selectedConstraintValue! * controller.displayFactorFor(id), 2 * axis.distance);
        await controller.updateSelectedConstraintValue(80.0 / controller.displayFactorFor(id));
        expect((backend.constraints[id]!['distance'] as num).toDouble(), 40.0);
        // Semi-axis, then back to the full axis: both are saved; a reload reads the last.
        controller.toggleAxisDisplay(id);
        await Future<void>.delayed(Duration.zero);
        expect(backend.constraints[id]!['label'], {'show': 'semi'});
        final semiReload = await reopen();
        expect(semiReload.showsFullAxisFor(id), isFalse);
        controller.toggleAxisDisplay(id);
        await Future<void>.delayed(Duration.zero);
        expect(backend.constraints[id]!['label'], {'show': 'full'});
        final fullReload = await reopen();
        expect(fullReload.showsFullAxisFor(id), isTrue);
        expect(fullReload.displayFactorFor(id), 2.0);
      });
    });
  });
}

// ---- parity follow-ups F6: the shape-proposal vectors (docs/motion/sketch-projector-spec.md section 13) ----------------
//
// Each case draws one closed-form shape with the app's own tools on the fake backend (as the hybrid-drag tests above do),
// optionally confirms a size or adds a user constraint, grabs one point and drags it through a few targets. Every frame
// records what the controller computed: the proposal for every shape point, the provisional sizes switched on, whether the
// frame was clamped (hybrid), and the positions written back. `DIDSA_SHAPE_VECTORS=write` writes
// docs/motion/sketch-shape-vectors.json; otherwise the regeneration must equal the committed file
// (tools/sketch_vectors/export_shapes.sh [--check]).
class _ShapeCase {
  final String id;
  final String description;

  /// Draws the shape (and anything else), returns the id of the point to grab.
  final Future<String> Function(SketchController c, _FakeBackend b) build;
  final List<(double, double)> targets;
  const _ShapeCase(this.id, this.description, this.build, this.targets);
}

void _shapeProposalVectorsGroup() {
  group('shape proposal vectors (F6)', () {
    late SketchController c;
    late _FakeBackend b;

    Future<void> tap(String tool, List<(double, double)> at) async {
      c.selectDrawTool(SketchTool.values.byName(tool));
      for (final (x, y) in at) {
        await c.handleCanvasTap(x, y);
      }
      c.exitToSelectMode();
    }

    // A confirmed size: the shape's provisional centre-to-point distance, confirmed at its current value.
    void confirm(String a, String bId) {
      final d = c.constraints.values.whereType<DistanceConstraintDto>().firstWhere((d) => d.pointAId == a && d.pointBId == bId);
      c.constraints[d.id] =
          DistanceConstraintDto(id: d.id, pointAId: d.pointAId, pointBId: d.pointBId, distance: d.distance, orientation: d.orientation);
    }

    Future<String> point(double x, double y) async {
      await tap('point', [(x, y)]);
      return c.points.values.firstWhere((p) => p.x == x && p.y == y).id;
    }

    void userDistance(String a, String bId, double value) =>
        c.constraints['user-distance'] = DistanceConstraintDto(id: 'user-distance', pointAId: a, pointBId: bId, distance: value);

    double gap(String a, String bId) {
      final pa = c.points[a]!, pb = c.points[bId]!;
      return math.sqrt(math.pow(pb.x - pa.x, 2) + math.pow(pb.y - pa.y, 2));
    }

    Future<void> circle() => tap('circle', [(40, 20), (50, 20)]);
    Future<void> arc() => tap('arc', [(40, 20), (50, 20), (40, 30)]);
    Future<void> ellipse() => tap('ellipse', [(40, 20), (50, 20), (45, 24)]);
    Future<void> ellipseArc() => tap('ellipseArc', [(20, 20), (30, 20), (25, 24), (20, 24), (10, 20)]);
    Future<void> rectangle() => tap('rectangle', [(10, 10), (30, 25)]);
    Future<void> hexagon() async {
      c.setPolygonSides(6);
      await tap('polygon', [(20, 20), (30, 20)]);
    }

    Future<void> slot() => tap('slot', [(10, 20), (30, 20), (20, 25)]);

    final cases = <_ShapeCase>[
      // ---- circle
      _ShapeCase('circle-centre', 'circle centre: the whole circle translates', (c, b) async {
        await circle();
        return c.circles.values.single.centerPointId;
      }, [(43, 22), (47, 26)]),
      _ShapeCase('circle-cardinal-east', 'circle east point: the centre stays, radius = |dx| from the centre', (c, b) async {
        await circle();
        return c.circles.values.single.cardinalPointIds[1];
      }, [(52, 24), (46, 31)]),
      _ShapeCase('circle-cardinal-north', 'circle north point: radius = |dy| from the centre, the cardinals stay on their axes',
          (c, b) async {
        await circle();
        return c.circles.values.single.cardinalPointIds[0];
      }, [(41, 33), (38, 27)]),
      _ShapeCase('circle-radius-confirmed', 'confirmed radius: a rim drag translates the circle by the hand\'s delta',
          (c, b) async {
        await circle();
        final circle_ = c.circles.values.single;
        confirm(circle_.centerPointId, circle_.radiusPointId);
        return circle_.radiusPointId;
      }, [(52, 24), (55, 18)]),
      _ShapeCase('circle-centre-dimensioned', 'hybrid: the centre is dimensioned 20 from a point and slides round it, radius kept',
          (c, b) async {
        final anchor = await point(60, 20);
        await circle();
        userDistance(c.circles.values.single.centerPointId, anchor, 20);
        return c.circles.values.single.centerPointId;
      }, [(40, 26), (42, 34), (46, 44)]),
      _ShapeCase('circle-centre-dimensioned-to-origin',
          'hybrid: the centre is dimensioned to the (pinned) origin and slides on that ring, radius kept', (c, b) async {
        await circle();
        final centre = c.circles.values.single.centerPointId;
        userDistance(centre, c.originPointId!, gap(centre, c.originPointId!));
        return centre;
      }, [(40, 26), (36, 30), (30, 36)]),
      // ---- arc
      _ShapeCase('arc-centre', 'arc centre: the arc translates', (c, b) async {
        await arc();
        return c.arcs.values.single.centerPointId;
      }, [(42, 23), (45, 27)]),
      _ShapeCase('arc-start', 'arc start: the centre stays, the other end moves radially to the new radius', (c, b) async {
        await arc();
        return c.arcs.values.single.startPointId;
      }, [(53, 22), (50, 28)]),
      _ShapeCase('arc-end-radius-confirmed', 'confirmed radius: an end drag translates the arc by the hand\'s delta', (c, b) async {
        await arc();
        final a = c.arcs.values.single;
        confirm(a.centerPointId, a.startPointId);
        return a.endPointId;
      }, [(42, 33), (37, 35)]),
      _ShapeCase('arc-start-dimensioned', 'hybrid: the start is dimensioned 10 from a point and slides round it, on its circle',
          (c, b) async {
        final anchor = await point(60, 20);
        await arc();
        userDistance(c.arcs.values.single.startPointId, anchor, 10);
        return c.arcs.values.single.startPointId;
      }, [(51, 25), (53, 31), (50, 38)]),
      _ShapeCase('arc-start-dimensioned-to-origin',
          'hybrid: the start is dimensioned to the (pinned) origin; it slides on that ring and the arc follows', (c, b) async {
        await arc();
        final start = c.arcs.values.single.startPointId;
        userDistance(start, c.originPointId!, gap(start, c.originPointId!));
        return start;
      }, [(52, 25), (50, 30)]),
      // ---- ellipse
      _ShapeCase('ellipse-centre', 'ellipse centre: translates', (c, b) async {
        await ellipse();
        return c.ellipses.values.single.centerPointId;
      }, [(42, 21), (44, 25)]),
      _ShapeCase('ellipse-major', 'ellipse major tip: major radius and angle from the hand, minor radius kept', (c, b) async {
        await ellipse();
        return c.ellipses.values.single.majorPointId;
      }, [(52, 23), (47, 30)]),
      _ShapeCase('ellipse-major-neg', 'ellipse negative major tip: the same, mirrored through the centre', (c, b) async {
        await ellipse();
        return c.ellipses.values.single.majorPointNegId;
      }, [(28, 18), (31, 12)]),
      _ShapeCase('ellipse-minor', 'ellipse minor tip: minor radius = the hand\'s distance across the major axis', (c, b) async {
        await ellipse();
        return c.ellipses.values.single.minorPointId;
      }, [(43, 26), (36, 27)]),
      _ShapeCase('ellipse-major-confirmed', 'confirmed major radius: a major drag only turns the ellipse', (c, b) async {
        await ellipse();
        final e = c.ellipses.values.single;
        confirm(e.centerPointId, e.majorPointId);
        return e.majorPointId;
      }, [(52, 26), (44, 33)]),
      _ShapeCase('ellipse-minor-confirmed-refused', 'confirmed minor radius: a minor drag is refused at the grab', (c, b) async {
        await ellipse();
        final e = c.ellipses.values.single;
        confirm(e.centerPointId, e.minorPointId);
        return e.minorPointId;
      }, [(43, 26)]),
      _ShapeCase('ellipse-major-dimensioned', 'hybrid: the major tip is dimensioned 10 from a point, axes stay perpendicular',
          (c, b) async {
        final anchor = await point(60, 20);
        await ellipse();
        userDistance(c.ellipses.values.single.majorPointId, anchor, 10);
        return c.ellipses.values.single.majorPointId;
      }, [(51, 24), (52, 30), (49, 36)]),
      // ---- ellipse arc
      _ShapeCase('ellipse-arc-centre', 'ellipse arc centre: translates', (c, b) async {
        await ellipseArc();
        return c.ellipseArcs.values.single.centerPointId;
      }, [(22, 21), (25, 24)]),
      _ShapeCase('ellipse-arc-major', 'ellipse arc major tip: major radius (never under the minor) and angle; the ends keep their '
          'parametric angles', (c, b) async {
        await ellipseArc();
        return c.ellipseArcs.values.single.majorPointId;
      }, [(33, 23), (22, 3), (23, 22)]),
      _ShapeCase('ellipse-arc-minor', 'ellipse arc minor tip: minor radius across the major axis (never over the major)',
          (c, b) async {
        await ellipseArc();
        return c.ellipseArcs.values.single.minorPointId;
      }, [(24, 26), (20, 40)]),
      _ShapeCase('ellipse-arc-start', 'ellipse arc start: slides along the ellipse to the hand\'s parametric angle', (c, b) async {
        await ellipseArc();
        return c.ellipseArcs.values.single.startPointId;
      }, [(24, 25), (29, 30)]),
      _ShapeCase('ellipse-arc-major-dimensioned', 'hybrid: the major tip is dimensioned 20 from a point', (c, b) async {
        final anchor = await point(50, 20);
        await ellipseArc();
        userDistance(c.ellipseArcs.values.single.majorPointId, anchor, 20);
        return c.ellipseArcs.values.single.majorPointId;
      }, [(31, 24), (32, 30), (29, 36)]),
      // ---- rectangle
      _ShapeCase('rectangle-centre', 'rectangle centre: translates', (c, b) async {
        await rectangle();
        return c.rectangles.values.single.centerPointId!;
      }, [(22, 19), (25, 22)]),
      _ShapeCase('rectangle-corner', 'rectangle corner: the opposite corner stays, the neighbours keep the axes', (c, b) async {
        await rectangle();
        return c.rectangles.values.single.cornerPointIds[0];
      }, [(7, 6), (14, 12)]),
      _ShapeCase('rectangle-corner-dimensioned', 'hybrid: the dragged corner is dimensioned to a point and keeps the distance',
          (c, b) async {
        final anchor = await point(0, 60);
        await rectangle();
        final opposite = c.rectangles.values.single.cornerPointIds[2];
        userDistance(opposite, anchor, gap(opposite, anchor));
        return opposite;
      }, [(34, 30), (38, 36), (44, 40)]),
      // ---- polygon (hexagon)
      _ShapeCase('polygon-centre', 'polygon centre: translates', (c, b) async {
        await hexagon();
        return c.polygons.values.single.centerPointId;
      }, [(23, 21), (26, 25)]),
      _ShapeCase('polygon-vertex', 'polygon vertex: the centre stays, radius and angle from the hand', (c, b) async {
        await hexagon();
        return c.polygons.values.single.vertexPointIds[0];
      }, [(31, 24), (26, 33)]),
      _ShapeCase('polygon-vertex-radius-confirmed', 'confirmed circumradius: a vertex drag only turns the polygon', (c, b) async {
        await hexagon();
        final p = c.polygons.values.single;
        confirm(p.centerPointId, p.vertexPointIds[0]);
        return p.vertexPointIds[0];
      }, [(31, 24), (26, 33)]),
      _ShapeCase('polygon-vertex-edge-horizontal', 'hybrid: an edge is horizontal; the hexagon stays regular and keeps it',
          (c, b) async {
        await hexagon();
        final polygon = c.polygons.values.single;
        final edge = c.lines[polygon.lineIds[1]]!;
        c.constraints['user-horizontal'] =
            HorizontalConstraintDto(id: 'user-horizontal', pointAId: edge.startPointId, pointBId: edge.endPointId, lineId: edge.id);
        return polygon.vertexPointIds[0];
      }, [(31, 24), (32, 28), (30, 33)]),
      // ---- slot
      _ShapeCase('slot-centre', 'slot first centre: that centre follows the hand, the radius is kept, the corners recomputed',
          (c, b) async {
        await slot();
        return c.slots.values.single.center1PointId;
      }, [(8, 23), (12, 14)]),
      _ShapeCase('slot-corner', 'slot corner: the radius is the hand\'s distance from the centre line', (c, b) async {
        await slot();
        return c.slots.values.single.aPointId;
      }, [(11, 28), (19, 22)]),
      _ShapeCase('slot-corner-radius-confirmed-refused', 'confirmed radius: a corner drag is refused at the grab', (c, b) async {
        await slot();
        final s = c.slots.values.single;
        confirm(s.center1PointId, s.aPointId);
        return s.aPointId;
      }, [(11, 28)]),
      _ShapeCase('slot-centre-dimensioned', 'hybrid: the second centre is dimensioned 20 from a point and slides round it',
          (c, b) async {
        final anchor = await point(50, 20);
        await slot();
        userDistance(c.slots.values.single.center2PointId, anchor, 20);
        return c.slots.values.single.center2PointId;
      }, [(34, 22), (36, 28), (32, 36)]),
    ];

    Map<String, dynamic> shapesOf() => {
          for (final (kind, records) in [
            ('circle', b.circles),
            ('arc', b.arcs),
            ('ellipse', b.ellipses),
            ('ellipse_arc', b.ellipseArcs),
            ('rectangle', b.rectangles),
            ('polygon', b.polygons),
            ('slot', b.slots),
          ])
            for (final r in records.values) r['id'] as String: {'kind': kind, ...r},
        };

    Map<String, (double, double)> snapshot() => {for (final e in c.points.entries) e.key: (e.value.x, e.value.y)};

    test('regenerate (or compare with) docs/motion/sketch-shape-vectors.json', () async {
      final out = <Map<String, dynamic>>[];
      for (final sc in cases) {
        // None of these sketches is fully constrained: the fake's default `dof` 0 would make the controller treat a grounded
        // one as solved and refuse every grab (isFullyConstrained).
        b = _FakeBackend()..dof = 1;
        c = SketchController(api: SketchApiClient(httpClient: MockClient((request) async => b.handle(request))));
        await c.ensureSketch();
        final grabbed = await sc.build(c, b);
        final start = snapshot();
        final input = shapeClean({
          'points': shapePointsJson(start),
          'lines': {
            for (final id in (c.lines.keys.toList()..sort())) id: [c.lines[id]!.startPointId, c.lines[id]!.endPointId],
          },
          'constraints': [for (final k in c.constraints.values) constraintToWire(k)],
          'shapes': shapesOf(),
          'grabbed': grabbed,
          'pinned': [if (c.originPointId != null) c.originPointId!],
        }) as Map<String, dynamic>;
        final p = c.points[grabbed]!;
        c.cursorX = p.x;
        c.cursorY = p.y;
        final grab = c.beginPointDrag(grabbed);
        final frames = <Map<String, dynamic>>[];
        if (grab) {
          for (final (tx, ty) in sc.targets) {
            final before = snapshot();
            c.debugLastShapeProposal = null;
            await c.updatePointDrag(tx, ty);
            final after = snapshot();
            final last = c.debugLastShapeProposal;
            final changed = {
              for (final e in after.entries)
                if (before[e.key] != e.value) e.key: e.value,
            };
            final proposal = last?.proposal ?? const <String, (double, double)>{};
            frames.add(shapeClean({
              'target': [tx, ty],
              'expected': {
                'proposal': last == null ? null : shapePointsJson(proposal),
                'provisional': {for (final k in ((last?.provisional.keys.toList() ?? <String>[])..sort())) k: last!.provisional[k]},
                'hybrid': last?.hybrid ?? false,
                'clamp': last == null || !last.hybrid ? 'none' : (changed.isEmpty ? 'rejected' : 'accepted'),
                'result': shapePointsJson({
                  for (final id in {...proposal.keys, ...changed.keys}) id: after[id]!,
                }),
              },
            }) as Map<String, dynamic>);
          }
          await c.endPointDrag();
        }
        out.add({
          'id': sc.id,
          'description': sc.description,
          'tolerance': r10(kShapePointsRelative * math.max(1.0, shapeDiagonal(start.values))),
          'input': input,
          'grab': grab,
          'frames': frames,
        });
      }
      final doc = <String, dynamic>{
        'version': 1,
        'spec': 'docs/motion/sketch-projector-spec.md, section 13',
        'generator': 'client/test/sketch_controller_test.dart, group "shape proposal vectors (F6)" '
            '(tools/sketch_vectors/export_shapes.sh writes; --check verifies)',
        'regenerate_tolerance': kRegenerateTolerance,
        'points_relative_tolerance': kShapePointsRelative,
        'conventions': {
          'point': '[x, y] in sketch units (mm)',
          'input': 'the whole sketch before the grab: points, lines (id -> [start, end]), constraints (backend wire form, '
              'provisional flags included), shapes (id -> the backend\'s shape record plus kind), the grabbed point, pinned '
              '(the origin; locked points would be here too)',
          'grab': 'whether the pre-grab rule lets the point be grabbed (spec 13.5); no frames when false',
          'frame': 'start = input.points with every earlier frame\'s expected.result laid over it; target = where the hand puts '
              'the grabbed point (the cursor delta from the grab added to the point\'s position at the grab)',
          'expected': 'proposal: every shape point the proposal sets (spec 13.2/13.3; null when it makes none); provisional: '
              'the sizes switched on (hybrid frames only, spec 13.4); hybrid: whether the frame is clamped by the projector; '
              'clamp: none | accepted | rejected; result: the positions written back for the proposal\'s points and any point '
              'that moved',
        },
        'cases': out,
      };
      final file = File(kShapeVectorsPath);
      final text = encodeShapeVectors(doc);
      if (Platform.environment['DIDSA_SHAPE_VECTORS'] == 'write') {
        file.writeAsStringSync(text);
        // ignore: avoid_print
        print('wrote $kShapeVectorsPath: ${out.length} cases, ${out.fold<int>(0, (n, c) => n + (c['frames'] as List).length)} frames');
        return;
      }
      expect(file.existsSync(), isTrue, reason: '$kShapeVectorsPath is missing: run tools/sketch_vectors/export_shapes.sh');
      final differences = sketchVectorDifferences(
          jsonDecode(file.readAsStringSync()), shapeVectorsViaJson(doc), kRegenerateTolerance);
      expect(differences, isEmpty, reason: differences.take(20).join('\n'));
    });
  });
}
