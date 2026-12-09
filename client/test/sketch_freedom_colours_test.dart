// Colours and drag gates follow the backend's freedom answer (docs/bug-report-2026-12-03-sketch-dof-plan.md, part 2).
//
// The client no longer counts degrees of freedom. An entity is green when the last solve converged and none of its defining
// Points is in the solve's `free_point_ids` (a Point the solve did not list counts as free); the padlock is
// `hasGeometry && converged && dof == 0 && !dofIsLowerBound`. The three reports run through a fake API that answers with the
// backend's own sets: `test/data/dof_reports/*.json` were recorded from DIDSA-CAD's `analyse_freedom` on the attached files
// (`backend/tests/data/bug_report_2026_12_03/`) and on the rectangle of report 1 (the fixture names its sides and corners).
//
// Not verifiable here: how the colours read on a device.
import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch/projector/sketch_projector.dart' show SketchClampOverride;
import 'package:didsa_cad_client/sketch/sketch_controller.dart';
import 'package:didsa_cad_client/sketch/sketch_canvas.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A fake API: creates the sketch the fixture names, and answers every solve with [solve] (mutable: a test changes it between
/// solves) and the fixture's Points. [solveRequests] records `(path, body)` of every solve the controller sent.
class _Api {
  _Api(this.fixture) : solve = Map<String, dynamic>.of(fixture['solve'] as Map<String, dynamic>);

  final Map<String, dynamic> fixture;
  Map<String, dynamic> solve;
  final List<(String, Map<String, dynamic>)> solveRequests = [];

  http.Response handle(http.Request request) {
    final path = request.url.path;
    final body = request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;
    if (path == '/sketch/sketches' && request.method == 'POST') {
      return _json({'id': 'sketch-1', 'plane': 'XY', 'origin_point_id': fixture['origin_point_id']}, 201);
    }
    if (path.endsWith('/solve') && request.method == 'POST') {
      solveRequests.add((path, body));
      return _json(_solveBody(body), 200);
    }
    if (path.endsWith('/solve-and-refresh') && request.method == 'POST') {
      solveRequests.add((path, body));
      return _json({
        'solve': _solveBody(body),
        'points': fixture['points'],
        'constraints': <Object>[],
        'profile': {'status': 'no_loop', 'detail': 'none', 'profile': null, 'branch_point_ids': <String>[], 'loops': <Object>[]},
      }, 200);
    }
    if (path.endsWith('/points') && request.method == 'GET') {
      return http.Response(jsonEncode(fixture['points']), 200);
    }
    if (path.contains('/points/') && request.method == 'PATCH') {
      return _json({'id': path.split('/').last, 'x': body['x'], 'y': body['y']}, 200);
    }
    return http.Response('not found: ${request.method} $path', 404);
  }

  /// The real backend's answer shape: `freedom: false` returns no `free_point_ids` (the key is null).
  Map<String, dynamic> _solveBody(Map<String, dynamic> request) {
    final answer = Map<String, dynamic>.of(solve);
    if (request['freedom'] == false) answer['free_point_ids'] = null;
    return answer;
  }

  http.Response _json(Map<String, dynamic> body, int status) => http.Response(jsonEncode(body), status);
}

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('test/data/dof_reports/$name.json').readAsStringSync()) as Map<String, dynamic>;

/// A controller holding the fixture's entities, after one solve answered by the fake API.
Future<(SketchController, _Api)> _solved(Map<String, dynamic> fixture, {SketchClampOverride? dragClampOverride}) async {
  final api = _Api(fixture);
  final controller = SketchController(
    api: SketchApiClient(httpClient: MockClient((r) async => api.handle(r))),
    dragClampOverride: dragClampOverride,
  );
  await controller.ensureSketch();
  for (final p in fixture['points'] as List<dynamic>) {
    controller.points[p['id'] as String] = SketchPointView(id: p['id'] as String, x: (p['x'] as num).toDouble(), y: (p['y'] as num).toDouble());
  }
  for (final e in fixture['lines'] as List<dynamic>) {
    controller.lines[e['id'] as String] =
        SketchLineView(id: e['id'] as String, startPointId: e['start'] as String, endPointId: e['end'] as String);
  }
  for (final e in fixture['circles'] as List<dynamic>) {
    controller.circles[e['id'] as String] = SketchCircleView(
      id: e['id'] as String,
      centerPointId: e['center'] as String,
      radiusPointId: e['radius'] as String,
      cardinalPointIds: (e['cardinals'] as List<dynamic>).cast<String>(),
    );
  }
  for (final e in fixture['arcs'] as List<dynamic>) {
    controller.arcs[e['id'] as String] = SketchArcView(
      id: e['id'] as String,
      centerPointId: e['center'] as String,
      startPointId: e['start'] as String,
      endPointId: e['end'] as String,
    );
  }
  await controller.resolve();
  return (controller, api);
}

bool _lineGreen(SketchController c, String id) =>
    c.isEntityFullyConstrained([c.lines[id]!.startPointId, c.lines[id]!.endPointId]);

bool _circleGreen(SketchController c, String id) =>
    c.isEntityFullyConstrained([c.circles[id]!.centerPointId, c.circles[id]!.radiusPointId]);

bool _arcGreen(SketchController c, String id) =>
    c.isEntityFullyConstrained([c.arcs[id]!.centerPointId, c.arcs[id]!.startPointId, c.arcs[id]!.endPointId]);

/// A [SketchClampOverride] that finds no placement: the controller then falls back to the network solve for the frame.
Map<String, (double, double)>? _rejectEveryFrame({
  required Map<String, (double, double)> points,
  required List<ConstraintDto> constraints,
  required (String, String) Function(String) lineEndpoints,
  required Set<String> anchors,
  required Set<String> pinned,
  required Map<String, double> provisionalDistances,
}) =>
    null;

void main() {
  group('the three reports, with the backend\'s own sets', () {
    test('report 1: a rectangle from the origin with one line distance: only the left edge is green', () async {
      final fixture = _fixture('rectangle_report');
      final (c, _) = await _solved(fixture);
      final sides = (fixture['sides'] as List<dynamic>).cast<String>(); // bottom, right, top, left
      final corners = (fixture['corners'] as List<dynamic>).cast<String>();

      expect([for (final s in sides) _lineGreen(c, s)], [false, false, false, true],
          reason: 'bottom, right, top and left: only the left edge has both ends pinned (the width is free)');
      expect(c.isPointFullyConstrained(corners[0]), isTrue, reason: 'the corner on the origin');
      expect(c.isPointFullyConstrained(corners[3]), isTrue, reason: 'the top-left corner');
      expect(c.isPointFullyConstrained(corners[1]), isFalse);
      expect(c.isPointFullyConstrained(corners[2]), isFalse);
      expect(c.isFullyConstrained, isFalse, reason: 'dof 1: the width');
      expect(c.isUnderConstrained, isTrue);
    });

    test('report 2: the circle file is not green and not locked: the radius is still free', () async {
      final fixture = _fixture('circle_report');
      final (c, _) = await _solved(fixture);

      expect((fixture['solve'] as Map)['dof'], 1);
      for (final id in c.circles.keys) {
        expect(_circleGreen(c, id), isFalse, reason: 'the radius point is free, so the circle is not green');
        expect(c.isPointPinned(c.circles[id]!.centerPointId), isTrue, reason: 'its centre is on the origin');
      }
      for (final id in c.lines.keys) {
        // The line W to E joins two cardinal points: free (the radius moves them), whatever the count of its constraints says.
        expect(_lineGreen(c, id), isFalse);
      }
      expect(c.isFullyConstrained, isFalse);
    });

    test('report 3: the slot file shows no green edge or arc, and no padlock', () async {
      final fixture = _fixture('slot_report');
      final (c, _) = await _solved(fixture);

      expect((fixture['solve'] as Map)['dof'], 3);
      expect([for (final id in c.lines.keys) _lineGreen(c, id)], everyElement(isFalse));
      expect([for (final id in c.arcs.keys) _arcGreen(c, id)], everyElement(isFalse));
      expect(c.isFullyConstrained, isFalse);
    });
  });

  group('the rules', () {
    Map<String, dynamic> square() => {
          'origin_point_id': 'o',
          'solve': {
            'converged': true,
            'dof': 0,
            'dof_is_lower_bound': false,
            'free_point_ids': <String>[],
            'detail': 'ok',
            'solver_reported_failed_constraint_ids': <String>[],
          },
          'points': [
            for (final p in [('o', 0.0, 0.0), ('a', 10.0, 0.0), ('b', 10.0, 10.0)]) {'id': p.$1, 'x': p.$2, 'y': p.$3},
          ],
          'lines': [
            {'id': 'l0', 'start': 'o', 'end': 'a'},
            {'id': 'l1', 'start': 'a', 'end': 'b'},
          ],
          'circles': <Object>[],
          'arcs': <Object>[],
        };

    test('converged, nothing free, dof 0: green and the padlock', () async {
      final (c, _) = await _solved(square());
      expect(_lineGreen(c, 'l0'), isTrue);
      expect(_lineGreen(c, 'l1'), isTrue);
      expect(c.isFullyConstrained, isTrue);
    });

    test('a solve that did not converge colours nothing green, even with an empty free set', () async {
      final fixture = square();
      (fixture['solve'] as Map<String, dynamic>)['converged'] = false;
      final (c, _) = await _solved(fixture);
      expect(_lineGreen(c, 'l0'), isFalse);
      expect(c.isPointFullyConstrained('a'), isFalse);
      expect(c.isFullyConstrained, isFalse);
    });

    test('a lower-bound count never shows the padlock, and the Points the backend left free stay free', () async {
      final fixture = square();
      (fixture['solve'] as Map<String, dynamic>)
        ..['dof'] = 0
        ..['dof_is_lower_bound'] = true
        ..['free_point_ids'] = ['a', 'b'];
      final (c, _) = await _solved(fixture);
      expect(c.isFullyConstrained, isFalse);
      expect(_lineGreen(c, 'l0'), isFalse);
    });

    test('a Point the last solve did not list counts as free: a line drawn since is not green', () async {
      final (c, _) = await _solved(square());
      expect(_lineGreen(c, 'l1'), isTrue);
      c.points['n'] = const SketchPointView(id: 'n', x: 3, y: 3);
      c.lines['ln'] = const SketchLineView(id: 'ln', startPointId: 'a', endPointId: 'n');
      expect(c.isPointFree('n'), isTrue);
      expect(c.isPointPinned('n'), isFalse);
      expect(_lineGreen(c, 'ln'), isFalse, reason: 'one end is unknown: green never on doubt');
      expect(_lineGreen(c, 'l1'), isTrue, reason: 'the others are unchanged');
    });

    test('before any solve nothing is green and every Point may be grabbed as far as the freedom set goes', () async {
      final fixture = square();
      final api = _Api(fixture);
      final c = SketchController(api: SketchApiClient(httpClient: MockClient((r) async => api.handle(r))));
      await c.ensureSketch();
      c.lines['l0'] = const SketchLineView(id: 'l0', startPointId: 'o', endPointId: 'a');
      expect(c.isEntityFullyConstrained(['o', 'a']), isFalse);
      expect(c.isPointFree('a'), isTrue);
    });

    test('an empty list of defining Points is not green', () async {
      final (c, _) = await _solved(square());
      expect(c.isEntityFullyConstrained(const []), isFalse);
    });

    test('an answer without a free set (an older backend) leaves the last answer unchanged', () async {
      final (c, api) = await _solved(square());
      expect(_lineGreen(c, 'l0'), isTrue);

      api.solve = {...api.solve, 'dof': 3}..remove('free_point_ids')..remove('dof_is_lower_bound');
      await c.resolve();
      expect(_lineGreen(c, 'l0'), isTrue, reason: 'the colours keep the last set');
      expect(c.isFullyConstrained, isFalse, reason: 'the padlock follows the newest count');

      // The same for an answer that carries an explicit null (a `freedom: false` solve).
      api.solve = {...api.solve, 'free_point_ids': null, 'dof': 0};
      await c.resolve();
      expect(_lineGreen(c, 'l0'), isTrue);
      expect(c.isFullyConstrained, isTrue);
    });

    test('a new answer replaces the set: a Point that became free is not green', () async {
      final (c, api) = await _solved(square());
      api.solve = {...api.solve, 'dof': 1, 'free_point_ids': ['b']};
      await c.resolve();
      expect(_lineGreen(c, 'l0'), isTrue);
      expect(_lineGreen(c, 'l1'), isFalse);
      expect(c.isPointPinned('a'), isTrue);
      expect(c.isPointPinned('b'), isFalse);
    });

    test('the DTO reads the two new fields, and an answer without them as before', () {
      final withFields = SolveResultDto.fromJson({
        'converged': true,
        'dof': 2,
        'detail': 'ok',
        'dof_is_lower_bound': true,
        'free_point_ids': ['a', 'b'],
      });
      expect(withFields.dofIsLowerBound, isTrue);
      expect(withFields.freePointIds, ['a', 'b']);

      final old = SolveResultDto.fromJson({'converged': true, 'dof': 0, 'detail': 'ok'});
      expect(old.dofIsLowerBound, isFalse);
      expect(old.freePointIds, isNull);

      final optedOut = SolveResultDto.fromJson({'converged': true, 'dof': 0, 'detail': 'ok', 'free_point_ids': null});
      expect(optedOut.freePointIds, isNull);
    });
  });

  group('drag gates follow the free set', () {
    test('a pinned Point is refused, a free one is grabbed (the rectangle report)', () async {
      final fixture = _fixture('rectangle_report');
      final (c, _) = await _solved(fixture);
      final corners = (fixture['corners'] as List<dynamic>).cast<String>();
      // The corner on the origin and the top-left corner are pinned (the height and the verticals); the right-hand ones are free.
      expect(c.beginPointDrag(corners[3]), isFalse);
      expect(c.beginPointDrag(corners[2]), isTrue);
    });

    test('a line is refused when either end is pinned', () async {
      final fixture = _fixture('rectangle_report');
      final (c, _) = await _solved(fixture);
      final sides = (fixture['sides'] as List<dynamic>).cast<String>();
      expect(c.beginLineDrag(sides[3]), isFalse, reason: 'the left edge: both ends pinned');
      expect(c.beginLineDrag(sides[2]), isFalse, reason: 'the top edge has the pinned top-left corner');
    });

    test('an arc centred on the origin (radius confirmed, start and end still free): the centre must not drag', () async {
      final fixture = {
        'origin_point_id': 'o',
        'solve': {
          'converged': true,
          'dof': 2,
          'dof_is_lower_bound': false,
          'free_point_ids': ['s', 'e'], // the centre's own displacement is zero: it is not free
          'detail': 'ok',
          'solver_reported_failed_constraint_ids': <String>[],
        },
        'points': [
          for (final p in [('o', 0.0, 0.0), ('c', 0.0, 0.0), ('s', 10.0, 0.0), ('e', 0.0, 10.0)]) {'id': p.$1, 'x': p.$2, 'y': p.$3},
        ],
        'lines': <Object>[],
        'circles': <Object>[],
        'arcs': [
          {'id': 'arc', 'center': 'c', 'start': 's', 'end': 'e'},
        ],
      };
      final (c, _) = await _solved(fixture);
      expect(c.isPointPinned('c'), isTrue);
      expect(c.isPointPinned('s'), isFalse);
      expect(c.beginPointDrag('c'), isFalse, reason: 'the centre is pinned by the backend\'s set, whatever the cluster holds');
      expect(_arcGreen(c, 'arc'), isFalse, reason: 'its ends are still free');
      expect(c.isFullyConstrained, isFalse);
    });
  });

  group('the throttled mid-drag solve', () {
    test('sends freedom: false and keeps the last colours and padlock', () async {
      final fixture = _fixture('rectangle_report');
      // The local drag engine rejects every frame, so each frame falls back to the throttled network solve this test is about.
      final (c, api) = await _solved(fixture, dragClampOverride: _rejectEveryFrame);
      final corners = (fixture['corners'] as List<dynamic>).cast<String>();
      final greenBefore = c.isPointFullyConstrained(corners[3]);
      final dofBefore = c.isUnderConstrained;
      api.solveRequests.clear();

      final p = c.points[corners[2]]!;
      c.cursorX = p.x;
      c.cursorY = p.y;
      expect(c.beginPointDrag(corners[2]), isTrue);
      await c.updatePointDrag(p.x + 3, p.y + 2);
      await pumpEventQueue();

      final midDrag = api.solveRequests.where((r) => r.$1.endsWith('/solve')).toList();
      expect(midDrag, isNotEmpty, reason: 'the fallback fired the throttled mid-drag solve');
      for (final (_, body) in midDrag) {
        expect(body['freedom'], isFalse, reason: 'the mid-drag solve opts out of the freedom analysis');
      }
      expect(c.isPointFullyConstrained(corners[3]), greenBefore, reason: 'the answer carried no set: the colours stay');
      expect(c.isUnderConstrained, dofBefore);
    });

    test('the API client sends no body for a plain solve, and freedom: false only when asked', () async {
      final bodies = <String>[];
      final api = SketchApiClient(httpClient: MockClient((r) async {
        bodies.add(r.body);
        return http.Response(jsonEncode({'converged': true, 'dof': 0, 'detail': 'ok'}), 200);
      }));
      await api.solve('s');
      await api.solve('s', anchorPointIds: ['a']);
      await api.solve('s', anchorPointIds: ['a'], freedom: false);
      await api.solve('s', freedom: false);
      expect(bodies[0], isEmpty);
      expect(jsonDecode(bodies[1]), {'anchor_point_ids': ['a']});
      expect(jsonDecode(bodies[2]), {'anchor_point_ids': ['a'], 'freedom': false});
      expect(jsonDecode(bodies[3]), {'anchor_point_ids': <String>[], 'freedom': false});
    });
  });

  group('the canvas paints what the controller says', () {
    const green = Color(0xFF2E7D32); // SketchCanvas._fullyConstrainedColor
    const plain = Color(0xFF000000); // an unconstrained line on the default (light) canvas

    Future<void> pumpCanvas(WidgetTester tester, SketchController c) async {
      await tester.pumpWidget(MaterialApp(home: SizedBox(width: 800, height: 600, child: SketchCanvas(controller: c))));
      await tester.pump();
    }

    final sketchPainter = find.byWidgetPredicate((w) => w is CustomPaint && '${w.painter.runtimeType}' == '_SketchPainter');

    testWidgets('report 1: only the left edge is painted green', (tester) async {
      final c = (await tester.runAsync(() => _solved(_fixture('rectangle_report'))))!.$1;
      await pumpCanvas(tester, c);
      expect(sketchPainter, findsOneWidget);
      // The fixture's rectangle is 40 x 25 mm from the origin, drawn bottom, right, top, left (40 mm is 800 px here): only the
      // left edge, whose two ends the backend pins, is green; the other three each have a free right-hand corner.
      expect(
        tester.renderObject(sketchPainter),
        paints
          ..line(p1: const Offset(400, 300), p2: const Offset(1200, 300), color: plain)
          ..line(p1: const Offset(1200, 300), p2: const Offset(1200, -200), color: plain)
          ..line(p1: const Offset(1200, -200), p2: const Offset(400, -200), color: plain)
          ..line(p1: const Offset(400, -200), p2: const Offset(400, 300), color: green),
      );
    });

    testWidgets('report 3: the slot file draws no green line at all', (tester) async {
      final c = (await tester.runAsync(() => _solved(_fixture('slot_report'))))!.$1;
      await pumpCanvas(tester, c);
      expect(tester.renderObject(sketchPainter), isNot(paints..line(color: green)));
      expect(tester.renderObject(sketchPainter), paints..line(color: plain), reason: 'it does draw its lines, in the plain colour');
    });

    testWidgets('everything pinned and converged: the lines are green', (tester) async {
      final fixture = _fixture('rectangle_report');
      (fixture['solve'] as Map<String, dynamic>)
        ..['dof'] = 0
        ..['free_point_ids'] = <String>[];
      final c = (await tester.runAsync(() => _solved(fixture)))!.$1;
      await pumpCanvas(tester, c);
      expect(tester.renderObject(sketchPainter), paints..line(color: green)..line(color: green)..line(color: green)..line(color: green));
    });
  });
}
