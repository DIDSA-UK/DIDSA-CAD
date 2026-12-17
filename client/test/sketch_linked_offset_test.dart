import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch/offset_preferences.dart';
import 'package:didsa_cad_client/sketch/sketch_canvas.dart';
import 'package:didsa_cad_client/sketch/sketch_context_menu.dart';
import 'package:didsa_cad_client/sketch/sketch_controller.dart';
import 'package:didsa_cad_client/sketch/sketch_offset_bar.dart';
import 'package:didsa_cad_client/sketch/sketch_ribbon.dart';
import 'package:didsa_cad_client/sketch/view_transform.dart';

/// Bug report 2026-12-16 W1b (`docs/bug-report-2026-12-16-plan.md` section W1 item 4): the Flutter side of the linked offset. The backend's
/// rules (W1a) are faked here just far enough to see what the client sends and how it shows the answer: an offset route makes a group when the
/// request says `linked`; the group PATCH moves the members to the new signed distance; DELETE, a member's delete and a member's trim dissolve it;
/// `GET .../export` and `PUT .../state` are the snapshot undo uses.
///
/// The flat canvas is 400 x 400 at the default zoom: the sketch origin is at screen (200, 200) and one unit is 20 px (y up).
const _transform = ViewTransform(pixelsPerUnit: 20, originScreen: Offset(200, 200));

class _FakeBackend {
  int _nextId = 1;
  int _nextNumber = 7;
  Map<String, Map<String, dynamic>> points = {};
  Map<String, Map<String, dynamic>> lines = {};
  Map<String, Map<String, dynamic>> circles = {};
  Map<String, Map<String, dynamic>> groups = {};

  /// Every request as `METHOD path`, and the decoded bodies of the writes, in order.
  final List<String> log = [];
  final List<Map<String, dynamic>> bodies = [];

  /// The bodies of the group PATCHes, in order.
  final List<Map<String, dynamic>> groupPatches = [];

  /// An older backend: no offset-group routes (404) and no `offset_groups` on a solve.
  bool olderBackend = false;

  /// Runs while a `GET .../export` is being answered (the client is waiting on it), and whether that export fails.
  void Function()? onExport;
  bool exportFails = false;

  _FakeBackend() {
    points['origin'] = {'id': 'origin', 'x': 0.0, 'y': 0.0};
    points['s0'] = {'id': 's0', 'x': -4.0, 'y': 0.0};
    points['s1'] = {'id': 's1', 'x': 4.0, 'y': 0.0};
    points['s2'] = {'id': 's2', 'x': 4.0, 'y': -6.0};
    lines['src'] = _line('src', 's0', 's1');
    lines['src2'] = _line('src2', 's1', 's2');
    points['c0'] = {'id': 'c0', 'x': 20.0, 'y': 0.0};
    points['c1'] = {'id': 'c1', 'x': 22.0, 'y': 0.0};
    circles['circle'] = {'id': 'circle', 'center_point_id': 'c0', 'radius_point_id': 'c1', 'radius': 2.0};
  }

  Map<String, dynamic> _line(String id, String a, String b) => {'id': id, 'start_point_id': a, 'end_point_id': b, 'length': 1.0};

  /// The left normal of a Line (start to end), the backend's positive offset side.
  (double, double) _leftNormal(Map<String, dynamic> line) {
    final a = points[line['start_point_id']]!, b = points[line['end_point_id']]!;
    final dx = (b['x'] as double) - (a['x'] as double), dy = (b['y'] as double) - (a['y'] as double);
    final length = (dx * dx + dy * dy);
    final n = length == 0 ? 1.0 : 1 / _sqrt(length);
    return (-dy * n, dx * n);
  }

  static double _sqrt(double v) {
    var x = v;
    for (var i = 0; i < 40; i++) {
      x = 0.5 * (x + v / x);
    }
    return x;
  }

  /// Puts each Line member at [distance] from its source (what the backend's PATCH and solve arrive at for straight members).
  void _place(Map<String, dynamic> group) {
    final distance = group['distance'] as double;
    final sources = (group['source_entity_ids'] as List).cast<String>();
    final members = (group['offset_entity_ids'] as List).cast<String>();
    for (var i = 0; i < members.length; i++) {
      final member = lines[members[i]];
      final source = lines[sources[i]];
      if (member == null || source == null) continue;
      final (nx, ny) = _leftNormal(source);
      for (final (m, s) in [('start_point_id', 'start_point_id'), ('end_point_id', 'end_point_id')]) {
        final sp = points[source[s]]!;
        points[member[m]] = {'id': member[m], 'x': (sp['x'] as double) + nx * distance, 'y': (sp['y'] as double) + ny * distance};
      }
    }
  }

  Map<String, dynamic> _makeGroup(List<String> sources, List<String> members, double distance) {
    final id = 'group-${_nextId++}';
    final group = {
      'id': id,
      'number': _nextNumber++,
      'source_entity_ids': sources,
      'offset_entity_ids': members,
      'distance': distance,
      'side': [for (final _ in members) 1],
      'tangent_point_ids': <String>[],
    };
    groups[id] = group;
    return group;
  }

  void _dissolveTouching(String entityId) {
    groups.removeWhere((_, g) =>
        (g['source_entity_ids'] as List).contains(entityId) || (g['offset_entity_ids'] as List).contains(entityId));
  }

  Map<String, dynamic> _offsetLine(String sourceId, double distance) {
    final source = lines[sourceId]!;
    final (nx, ny) = _leftNormal(source);
    final a = points[source['start_point_id']]!, b = points[source['end_point_id']]!;
    final startId = 'p-${_nextId++}', endId = 'p-${_nextId++}';
    points[startId] = {'id': startId, 'x': (a['x'] as double) + nx * distance, 'y': (a['y'] as double) + ny * distance};
    points[endId] = {'id': endId, 'x': (b['x'] as double) + nx * distance, 'y': (b['y'] as double) + ny * distance};
    final id = 'line-${_nextId++}';
    lines[id] = _line(id, startId, endId);
    return lines[id]!;
  }

  Map<String, dynamic> _snapshot() => jsonDecode(jsonEncode({
        'id': 'sk',
        'points': points,
        'lines': lines,
        'circles': circles,
        'offset_groups': groups,
      })) as Map<String, dynamic>;

  Map<String, dynamic> _state() => {
        'solve': {'converged': true, 'dof': 0, 'detail': 'ok'},
        'points': points.values.toList(),
        'constraints': <dynamic>[],
        'profile': {'status': 'none', 'detail': ''},
        if (!olderBackend) 'offset_groups': groups.values.toList(),
      };

  http.Response handle(http.Request request) {
    final path = request.url.path;
    final method = request.method;
    log.add('$method $path');
    final body = request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;
    if (method != 'GET') bodies.add(body);
    const base = '/sketch/sketches/sk';

    if (method == 'GET' && path == base) return _json({'id': 'sk', 'plane': 'XY', 'origin_point_id': 'origin'});
    if (method == 'GET' && path == '$base/points') return _json(points.values.toList());
    if (method == 'GET' && path == '$base/lines') return _json(lines.values.toList());
    if (method == 'GET' && path == '$base/circles') return _json(circles.values.toList());
    if (method == 'GET' && path == '$base/offset-groups') {
      return olderBackend ? http.Response('{"detail":"Not Found"}', 404) : _json(groups.values.toList());
    }
    if (method == 'GET' && path == '$base/export') {
      onExport?.call();
      if (exportFails) return http.Response('{"detail":"boom"}', 500);
      return _json(_snapshot());
    }
    if (method == 'PUT' && path == '$base/state') {
      points = (body['points'] as Map).cast<String, Map<String, dynamic>>();
      lines = (body['lines'] as Map).cast<String, Map<String, dynamic>>();
      circles = (body['circles'] as Map).cast<String, Map<String, dynamic>>();
      groups = (body['offset_groups'] as Map).cast<String, Map<String, dynamic>>();
      return _json({'id': 'sk', 'plane': 'XY', 'origin_point_id': 'origin'});
    }
    if (method == 'GET') return _json(<dynamic>[]); // every other list of a sketch this fake does not model is empty
    if (method == 'POST' && path == '$base/solve-and-refresh') return _json(_state());

    final lineOffset = RegExp('^$base/lines/([^/]+)/offset\$').firstMatch(path);
    if (method == 'POST' && lineOffset != null) {
      final distance = (body['distance'] as num).toDouble();
      final line = _offsetLine(lineOffset.group(1)!, distance);
      final group = body['linked'] == false ? null : _makeGroup([lineOffset.group(1)!], [line['id'] as String], distance);
      return _json({
        'line': line,
        'start_point': points[line['start_point_id']],
        'end_point': points[line['end_point_id']],
        'offset_group': group,
      });
    }
    if (method == 'POST' && path == '$base/offset-chain') {
      final distance = (body['distance'] as num).toDouble();
      final sources = (body['entity_ids'] as List).cast<String>();
      final made = [for (final id in sources) _offsetLine(id, distance)];
      final group = body['linked'] == false ? null : _makeGroup(sources, [for (final l in made) l['id'] as String], distance);
      return _json({
        'lines': made,
        'arcs': <dynamic>[],
        'points': [for (final l in made) ...[points[l['start_point_id']], points[l['end_point_id']]]],
        'offset_group': group,
      });
    }
    final circleOffset = RegExp('^$base/circles/([^/]+)/offset\$').firstMatch(path);
    if (method == 'POST' && circleOffset != null) {
      final distance = (body['distance'] as num).toDouble();
      final source = circles[circleOffset.group(1)!]!;
      final centre = points[source['center_point_id']]!;
      final radius = (source['radius'] as double) + distance;
      final rimId = 'p-${_nextId++}';
      points[rimId] = {'id': rimId, 'x': (centre['x'] as double) + radius, 'y': centre['y']};
      final id = 'circle-${_nextId++}';
      circles[id] = {'id': id, 'center_point_id': source['center_point_id'], 'radius_point_id': rimId, 'radius': radius};
      final group = body['linked'] == false ? null : _makeGroup([circleOffset.group(1)!], [id], distance);
      return _json({'circle': circles[id], 'radius_point': points[rimId], 'offset_group': group});
    }
    final groupRoute = RegExp('^$base/offset-groups/([^/]+)\$').firstMatch(path);
    if (groupRoute != null) {
      final group = groups[groupRoute.group(1)!];
      if (group == null) return http.Response('{"detail":"Offset group not found"}', 404);
      if (method == 'PATCH') {
        groupPatches.add(body);
        group['distance'] = (body['distance'] as num).toDouble();
        _place(group);
        return _json({'converged': true, 'dof': 0, 'detail': 'ok'});
      }
      if (method == 'DELETE') {
        groups.remove(group['id']);
        return http.Response('', 204);
      }
    }
    final lineRoute = RegExp('^$base/lines/([^/]+)\$').firstMatch(path);
    if (method == 'DELETE' && lineRoute != null) {
      _dissolveTouching(lineRoute.group(1)!);
      lines.remove(lineRoute.group(1)!);
      return _json({'pruned_point_ids': <String>[]});
    }
    if (method == 'POST' && RegExp('^$base/lines/[^/]+/split-trim\$').hasMatch(path)) {
      return http.Response('{"detail":"nothing to split between"}', 422);
    }
    final trim = RegExp('^$base/lines/([^/]+)/trim\$').firstMatch(path);
    if (method == 'POST' && trim != null) {
      final id = trim.group(1)!;
      _dissolveTouching(id);
      final moved = body['moved_point_id'] as String;
      points[moved] = {...points[moved]!, 'x': (points[moved]!['x'] as double) - 1.0};
      return _json({'line': lines[id], 'moved_point': points[moved], 'created_new_point': false});
    }
    return http.Response('{"detail":"not in this fake: $method $path"}', 404);
  }

  http.Response _json(Object? body, [int status = 200]) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});
}

Future<(SketchController, _FakeBackend)> _open({bool olderBackend = false}) async {
  final backend = _FakeBackend()..olderBackend = olderBackend;
  final controller = SketchController(api: SketchApiClient(httpClient: MockClient((request) async => backend.handle(request))));
  await controller.adoptSketch('sk');
  return (controller, backend);
}

/// A linked offset of the Line `src` ((-4, 0) to (4, 0)) by +3: its member runs (-4, 3) to (4, 3), so its label measures (0, 3) to (0, 0).
Future<String> _offsetSrc(SketchController controller, {double distance = 3}) async {
  await controller.offsetLine('src', distance);
  expect(controller.errorMessage, isNull);
  return controller.offsetGroups.keys.single;
}

Offset _labelCentre(SketchController controller, String groupId) {
  final label = controller.offsetGroupLabels.singleWhere((l) => l.id == groupId);
  return offsetGroupLabelScreenGeometry(_transform, label.anchorA, label.anchorB)!.labelCenter;
}

Future<void> _pumpCanvasAndRibbon(WidgetTester tester, SketchController controller) async {
  tester.view.physicalSize = const Size(800, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Column(
          // The canvas at the top left, so its screen is the [_transform] above.
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 400, height: 400, child: SketchCanvas(controller: controller)),
            SizedBox(width: 400, height: 300, child: SketchRibbon(controller: controller)),
          ],
        ),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _doubleClick(WidgetTester tester, Offset at) async {
  for (var i = 0; i < 2; i++) {
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: at);
    await gesture.down(at);
    await gesture.up();
    await gesture.removePointer();
    await tester.pump(const Duration(milliseconds: 60));
  }
  await _settle(tester);
}

/// The canvas animates for ever (the cursor), so [WidgetTester.pumpAndSettle] would time out: a few frames are enough for the requests (all in
/// memory) and the ribbon.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _openEntityMenu(WidgetTester tester, SketchController controller) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showSketchEntityContextMenu(context, controller, at: const Offset(200, 150)),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    OffsetPreferences.resetForTest();
  });

  group('DTOs and routes', () {
    test('an offset group reads and writes the backend shape, and a solve without the key has no groups', () {
      final json = {
        'id': 'g',
        'number': 4,
        'source_entity_ids': ['a', 'b'],
        'offset_entity_ids': ['c', 'd'],
        'distance': -2.5,
        'side': [1, -1],
        'tangent_point_ids': ['t'],
      };
      final group = OffsetGroupDto.fromJson(json);
      expect(group.distance, -2.5);
      expect(group.side, [1, -1]);
      expect(group.toJson(), json);
      expect(OffsetGroupDto.fromJson(group.toJson()), group);

      Map<String, dynamic> state([Object? groups]) => {
            'solve': {'converged': true, 'dof': 0, 'detail': ''},
            'points': <dynamic>[],
            'constraints': <dynamic>[],
            'profile': {'status': 'none', 'detail': ''},
            if (groups != null) 'offset_groups': groups,
          };
      expect(SketchStateDto.fromJson(state([json])).offsetGroups.single, group);
      expect(SketchStateDto.fromJson(state()).offsetGroups, isEmpty);
    });

    test('the group PATCH sends the signed distance and the DELETE dissolves; the offset routes send linked', () async {
      final requests = <http.Request>[];
      final api = SketchApiClient(httpClient: MockClient((request) async {
        requests.add(request);
        if (request.method == 'DELETE') return http.Response('', 204);
        return http.Response(jsonEncode({'converged': true, 'dof': 1, 'detail': ''}), 200);
      }));
      final solve = await api.updateOffsetGroupDistance('sk', 'g', -4);
      expect(solve.dof, 1);
      expect(requests.last.method, 'PATCH');
      expect(requests.last.url.path, '/sketch/sketches/sk/offset-groups/g');
      expect(jsonDecode(requests.last.body), {'distance': -4});
      await api.dissolveOffsetGroup('sk', 'g');
      expect(requests.last.method, 'DELETE');
      expect(requests.last.url.path, '/sketch/sketches/sk/offset-groups/g');

      final (controller, backend) = await _open();
      await controller.offsetLine('src', 2, linked: false);
      await controller.offsetChain(['src', 'src2'], 2);
      await controller.offsetCircle('circle', 1);
      final offsetBodies = [
        for (final r in backend.log)
          if (r.startsWith('POST') && r.contains('offset')) r,
      ];
      expect(offsetBodies, ['POST /sketch/sketches/sk/lines/src/offset', 'POST /sketch/sketches/sk/offset-chain', 'POST /sketch/sketches/sk/circles/circle/offset']);
      final linkedFlags = [for (final b in backend.bodies) if (b.containsKey('linked')) b['linked']];
      expect(linkedFlags, [false, true, true]);
    });
  });

  group('the Linked switch', () {
    Future<void> pumpBar(WidgetTester tester, SketchController controller) async {
      controller.enterOffsetMode();
      await controller.handleCanvasTap(2, 0, 0.5);
      controller.finishOffsetChain();
      expect(controller.offsetPreviewTargets, hasLength(1));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(width: 600, height: 500, child: OffsetValueBar(controller: controller)))));
      await tester.pump();
    }

    Future<void> confirm(WidgetTester tester, String distance) async {
      await tester.enterText(find.byType(TextField), distance);
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Offset'));
      await tester.pumpAndSettle();
    }

    testWidgets('is on by default and the offset it makes is linked, with one label', (tester) async {
      final (controller, backend) = await _open();
      await pumpBar(tester, controller);
      final switchTile = tester.widget<Switch>(find.byKey(const Key('offset-linked-switch')));
      expect(switchTile.value, isTrue);
      await confirm(tester, '3');
      await tester.pumpAndSettle();
      expect(backend.bodies.firstWhere((b) => b.containsKey('linked'))['linked'], isTrue);
      expect(controller.offsetGroups, hasLength(1));
      expect(controller.offsetGroupLabels, hasLength(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('turned off, the offset is a plain copy (no group, no label), and it stays off for the next offset and the next run',
        (tester) async {
      final (controller, backend) = await _open();
      await pumpBar(tester, controller);
      await tester.tap(find.byKey(const Key('offset-linked-switch')));
      await tester.pumpAndSettle();
      expect(controller.offsetLinked, isFalse);
      await confirm(tester, '3');
      await tester.pumpAndSettle();
      expect(backend.bodies.firstWhere((b) => b.containsKey('linked'))['linked'], isFalse);
      expect(controller.offsetGroups, isEmpty);
      expect(controller.offsetGroupLabels, isEmpty);

      // The next use of the tool opens with it off.
      await pumpBar(tester, controller);
      expect(tester.widget<Switch>(find.byKey(const Key('offset-linked-switch'))).value, isFalse);

      // And the next run of the app reads it back.
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(OffsetPreferences.linkedPrefKey), isFalse);
      OffsetPreferences.resetForTest();
      expect(OffsetPreferences.linked, isTrue);
      await OffsetPreferences.load();
      expect(OffsetPreferences.linked, isFalse);
    });
  });

  group('the group dimension', () {
    test('a linked chain shows ONE label, at its first member, in both renderers, named by its D number', () async {
      final (controller, _) = await _open();
      await controller.offsetChain(['src', 'src2'], 3);
      final groupId = controller.offsetGroups.keys.single;
      expect(controller.offsetGroups[groupId]!.offsetEntityIds, hasLength(2));

      final labels = controller.offsetGroupLabels;
      expect(labels, hasLength(1));
      // The first member is the offset of `src`, at y = 3: the label measures from its midpoint to the foot on `src`.
      expect(labels.single.anchorA, (0.0, 3.0));
      expect(labels.single.anchorB, (0.0, 0.0));
      expect(labels.single.text, '3.00');

      final overlay = controller.constraintOverlayItems().whereType<ConstraintLinearDimensionItem>().where((i) => i.constraintId == groupId);
      expect(overlay, hasLength(1));
      expect(overlay.single.pointA, (0.0, 3.0));
      expect(overlay.single.text, '3.00');

      final centre = _labelCentre(controller, groupId);
      expect(dimensionLabelAt(controller, _transform, centre, 10), groupId);

      controller.selectConstraint(groupId);
      expect(controller.selectionLabel(controller.selectionSet.single), 'Offset D7');
    });

    test('a Circle member is measured along its radius, from the source rim to its own', () async {
      final (controller, _) = await _open();
      await controller.offsetCircle('circle', 1.5);
      final label = controller.offsetGroupLabels.single;
      expect(label.anchorA.$1, closeTo(23.5, 1e-9));
      expect(label.anchorB.$1, closeTo(22.0, 1e-9));
      expect(label.anchorA.$2, closeTo(0, 1e-9));
      expect(label.text, '1.50');
    });

    testWidgets('a double-tap on the label opens the dimension editor; a size keeps the side, a minus sign flips it, and undo puts it back',
        (tester) async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      await _pumpCanvasAndRibbon(tester, controller);

      await _doubleClick(tester, _labelCentre(controller, groupId));
      await _settle(tester);
      expect(controller.selectionSet.single.kind, SelectionKind.constraint);
      expect(controller.selectionSet.single.id, groupId);
      expect(find.text('Offset distance selected'), findsOneWidget);
      final editor = find.descendant(of: find.byType(SketchRibbon), matching: find.byType(TextField));
      expect(tester.widget<TextField>(editor).controller!.text, '3.00');

      // A size: the members stay on their side.
      await tester.enterText(editor, '5');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      expect(backend.groupPatches.last, {'distance': 5.0});
      expect(controller.offsetGroups[groupId]!.distance, 5.0);
      expect(controller.offsetGroupLabels.single.anchorA, (0.0, 5.0));

      // A minus sign: the members go to the other side of the source.
      controller.selectConstraint(groupId);
      await _settle(tester);
      await tester.enterText(editor, '-2');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      expect(backend.groupPatches.last, {'distance': -2.0});
      final member = backend.lines[controller.offsetGroups[groupId]!.offsetEntityIds.single]!;
      expect(backend.points[member['start_point_id']]!['y'], -2.0);
      expect(controller.offsetGroupLabels.single.anchorA, (0.0, -2.0));
      expect(controller.offsetGroupLabels.single.text, '2.00');

      // Undo PATCHes the old signed distance back.
      await controller.undo();
      expect(backend.groupPatches.last, {'distance': 5.0});
      expect(controller.offsetGroups[groupId]!.distance, 5.0);
      expect(controller.errorMessage, isNull);
      expect(tester.takeException(), isNull);
    });

    test('a group label is not dragged (no saved placement yet), so a grab falls through', () async {
      final (controller, _) = await _open();
      final groupId = await _offsetSrc(controller);
      expect(controller.beginLabelDrag(groupId), isFalse);
      expect(controller.draggingLabelId, isNull);
    });
  });

  group('Dissolve offset', () {
    testWidgets("from the label's menu: the link goes, the geometry stays, and undo brings the link back", (tester) async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;
      controller.selectConstraint(groupId);
      await _openEntityMenu(tester, controller);
      expect(find.text('Dissolve offset'), findsOneWidget);
      await tester.tap(find.text('Dissolve offset'));
      await tester.pumpAndSettle();

      expect(backend.log, contains('DELETE /sketch/sketches/sk/offset-groups/$groupId'));
      expect(backend.log.where((r) => r.contains('/constraints/')), isEmpty, reason: 'the group is not a constraint');
      expect(controller.offsetGroups, isEmpty);
      expect(controller.offsetGroupLabels, isEmpty);
      expect(controller.selectionSet, isEmpty);
      expect(controller.lines.containsKey(memberId), isTrue, reason: 'the geometry stays where it is');
      expect(controller.errorMessage, isNull);

      await controller.undo();
      expect(backend.log.where((r) => r == 'PUT /sketch/sketches/sk/state'), hasLength(1));
      expect(controller.offsetGroups.keys, [groupId]);
      expect(controller.offsetGroupLabels, hasLength(1));
      expect(controller.lines.containsKey(memberId), isTrue);
      expect(controller.errorMessage, isNull);
    });

    testWidgets("from a member's menu and from the ribbon (touch); a source alone does not offer it", (tester) async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;

      controller.selectEntity(const SketchSelection(kind: SelectionKind.line, id: 'src'));
      await _openEntityMenu(tester, controller);
      expect(find.text('Dissolve offset'), findsNothing);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();

      controller.closeRibbon();
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: memberId));
      await _openEntityMenu(tester, controller);
      expect(find.text('Dissolve offset'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();

      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(width: 600, height: 400, child: SketchRibbon(controller: controller)))));
      await tester.pump();
      final chip = find.byTooltip('Keep the geometry where it is and drop its link to the source');
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(backend.log, contains('DELETE /sketch/sketches/sk/offset-groups/$groupId'));
      expect(controller.offsetGroups, isEmpty);
      expect(controller.lines.containsKey(memberId), isTrue);
    });

    test('deleting the label dissolves the offset (the group\'s dimension IS the link) and keeps the geometry', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;
      controller.selectConstraint(groupId);
      await controller.deleteSelected();
      expect(backend.log, contains('DELETE /sketch/sketches/sk/offset-groups/$groupId'));
      expect(backend.log.where((r) => r.startsWith('DELETE /sketch/sketches/sk/lines/')), isEmpty);
      expect(controller.offsetGroups, isEmpty);
      expect(controller.lines.containsKey(memberId), isTrue);
      expect(controller.errorMessage, isNull);
      await controller.undo();
      expect(controller.offsetGroups.keys, [groupId]);
    });
  });

  group('the backend dissolves on a structural edit', () {
    test('trimming a member: the client refreshes, the label and its selection go, and there is no error', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      controller.selectConstraint(groupId);
      controller.closeRibbon();
      controller.selectConstraint(groupId);
      expect(controller.selectionSet, hasLength(1));
      controller.enterTrimMode();
      // On the member, nearer its right end (4, 3) than its left.
      controller.moveCursorToSketchPoint(2, 3);
      await controller.handleCanvasTap(2, 3, 0.5);
      expect(backend.log.where((r) => r.endsWith('/trim')), hasLength(1));
      expect(controller.errorMessage, isNull);
      expect(controller.offsetGroups, isEmpty);
      expect(controller.offsetGroupLabels, isEmpty);
      expect(controller.selectionSet.where((s) => s.id == groupId), isEmpty);
    });

    test('deleting a member: the label goes from both renderers, with no error', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: memberId));
      await controller.deleteSelected();
      expect(backend.log, contains('DELETE /sketch/sketches/sk/lines/$memberId'));
      expect(controller.errorMessage, isNull);
      expect(controller.offsetGroups, isEmpty);
      expect(controller.offsetGroupLabels, isEmpty);
      expect(controller.constraintOverlayItems().where((i) => i.constraintId == groupId), isEmpty);
    });

    test('an older backend without the routes: the sketch still opens and an offset is a plain copy', () async {
      final (controller, _) = await _open(olderBackend: true);
      expect(controller.errorMessage, isNull);
      expect(controller.lines.keys, containsAll(['src', 'src2']));
      expect(controller.offsetGroups, isEmpty);
    });
  });

  group('review fixes (/code-review high on #477)', () {
    testWidgets("a real right click on the label opens the entity menu with Dissolve offset, as the screen wires it", (tester) async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 400,
                height: 400,
                child: Builder(
                  builder: (context) => SketchCanvas(
                    controller: controller,
                    // As `sketch_screen.dart` wires the flat canvas.
                    onContextMenuRequested: (hit, at) => hit == null
                        ? showSketchBackgroundContextMenu(context, controller, at: at)
                        : showSketchEntityContextMenu(context, controller, at: at),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final at = _labelCentre(controller, groupId);
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await gesture.addPointer(location: at);
      await gesture.down(at);
      await gesture.up();
      await _settle(tester);
      expect(controller.selectionSet.single.id, groupId);
      expect(find.text('Dissolve offset'), findsOneWidget);
      await tester.tap(find.text('Dissolve offset'));
      await _settle(tester);
      expect(backend.log, contains('DELETE /sketch/sketches/sk/offset-groups/$groupId'));
      expect(controller.offsetGroups, isEmpty);
    });

    test('undoing a trim of a member brings the link back', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;
      final member = backend.lines[memberId]!;
      final endBefore = Map.of(backend.points[member['end_point_id']]!);
      controller.enterTrimMode();
      controller.moveCursorToSketchPoint(2, 3);
      await controller.handleCanvasTap(2, 3, 0.5);
      expect(controller.offsetGroups, isEmpty);
      await controller.undo();
      expect(controller.errorMessage, isNull);
      expect(backend.log.where((r) => r == 'PUT /sketch/sketches/sk/state'), hasLength(1));
      expect(controller.offsetGroups.keys, [groupId]);
      expect(controller.offsetGroupLabels, hasLength(1));
      expect(backend.points[member['end_point_id']], endBefore, reason: 'the trimmed end is back where it was');
    });

    test('undoing a delete of a member brings the link back', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: memberId));
      await controller.deleteSelected();
      expect(controller.offsetGroups, isEmpty);
      await controller.undo();
      expect(controller.errorMessage, isNull);
      expect(controller.offsetGroups.keys, [groupId]);
      expect(controller.lines.containsKey(memberId), isTrue);
      expect(controller.offsetGroupLabels, hasLength(1));
    });

    test('a trim or delete that dissolves nothing keeps its own undo (no snapshot)', () async {
      final (controller, backend) = await _open();
      await _offsetSrc(controller);
      controller.selectEntity(const SketchSelection(kind: SelectionKind.line, id: 'src2'));
      await controller.deleteSelected();
      expect(controller.offsetGroups, hasLength(1));
      final restoresBefore = backend.log.where((r) => r.startsWith('PUT')).length;
      await controller.undo();
      expect(backend.log.where((r) => r.startsWith('PUT')).length, restoresBefore, reason: 'the delete\'s own undo ran, not a restore');
    });

    test('undoing a distance edit whose group has gone since puts the members back, not nothing', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;
      final startId = backend.lines[memberId]!['start_point_id'] as String;
      await controller.updateOffsetGroupDistance(groupId, 8);
      expect(backend.points[startId]!['y'], 8.0);
      // The group goes by a path whose undo is not this one (here: straight on the server), and the client refreshes.
      backend.groups.clear();
      await controller.resolve();
      expect(controller.offsetGroups, isEmpty);
      await controller.undo();
      expect(controller.errorMessage, isNull);
      expect(backend.points[startId]!['y'], 3.0, reason: 'the members are back at the old distance');
      expect(controller.offsetGroups.keys, [groupId], reason: 'the snapshot from before the edit had the link');
    });
  });

  group('review fixes (/code-review medium on the fix commit)', () {
    test('a trim acts where the user tapped, even if the cursor moves while the snapshot is fetched; nothing else runs meanwhile', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;
      controller.enterTrimMode();
      controller.moveCursorToSketchPoint(2, 3);
      bool? busyDuringExport;
      backend.onExport = () {
        busyDuringExport = controller.busy;
        controller.moveCursorToSketchPoint(30, 30); // hover moves on, onto empty canvas
      };
      await controller.handleCanvasTap(2, 3, 0.5);
      expect(busyDuringExport, isTrue, reason: 'no other action (another tap, an undo) can run while the snapshot is fetched');
      expect(backend.log, contains('POST /sketch/sketches/sk/lines/$memberId/trim'));
      expect(controller.offsetGroups, isEmpty);
    });

    test('Delete deletes what was selected when it was pressed, even if the selection changes while the snapshot is fetched', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      final memberId = controller.offsetGroups[groupId]!.offsetEntityIds.single;
      controller.selectEntity(SketchSelection(kind: SelectionKind.line, id: memberId));
      backend.onExport = () {
        controller.closeRibbon();
        controller.selectEntity(const SketchSelection(kind: SelectionKind.line, id: 'src2'));
      };
      await controller.deleteSelected();
      expect(backend.log, contains('DELETE /sketch/sketches/sk/lines/$memberId'));
      expect(backend.log, isNot(contains('DELETE /sketch/sketches/sk/lines/src2')));
    });

    test('a distance edit goes ahead when the snapshot cannot be fetched', () async {
      final (controller, backend) = await _open();
      final groupId = await _offsetSrc(controller);
      backend.exportFails = true;
      await controller.updateOffsetGroupDistance(groupId, 6);
      expect(controller.errorMessage, isNull);
      expect(backend.groupPatches.last, {'distance': 6.0});
    });

    testWidgets('a right click on a relation glyph, or on a label while labels are hidden, means the geometry under it', (tester) async {
      final (controller, _) = await _open();
      final groupId = await _offsetSrc(controller);
      controller.constraints['h'] = const HorizontalConstraintDto(id: 'h', lineId: 'src', pointAId: 's0', pointBId: 's1');
      final hits = <SketchSelection?>[];
      Future<void> pump({required bool labels}) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 400,
                  height: 400,
                  child: SketchCanvas(controller: controller, constraintLabelsVisible: labels, onContextMenuRequested: (hit, _) => hits.add(hit)),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      Future<void> rightClick(Offset at) async {
        final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
        await gesture.addPointer(location: at);
        await gesture.down(at);
        await gesture.up();
        await gesture.removePointer();
        await tester.pump();
      }

      await pump(labels: true);
      final glyph = dimensionLabelCenterScreen(controller, _transform, 'h')!;
      await rightClick(glyph);
      expect(hits.last?.kind, isNot(SelectionKind.constraint), reason: 'the H glyph is not taken for the menu');

      controller.closeRibbon();
      await pump(labels: false);
      await rightClick(_labelCentre(controller, groupId));
      expect(hits.last?.id, isNot(groupId), reason: 'a hidden label is not taken');
      expect(controller.selectionSet.where((s) => s.id == groupId), isEmpty);
    });
  });
}
