// The tools of the part view taking the lines and points of a 3D sketch. `live/tools_3d_live_test.dart` does the same on a real server.
import 'dart:convert';

import 'package:didsa_cad_client/sketch3d/sketch_3d_screen.dart';
import 'package:didsa_cad_client/viewport3d/mouse_navigation.dart' show SelectClick;
import 'package:flutter/foundation.dart' show ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import 'box_mesh.dart';
import 'fake_sketch_http.dart';
import 'part_hand.dart';
import 'screen_hand.dart';
import 'tools_3d.dart';

const Before _before = (profile: 'k1', body: 'f2', top: 5, low: 'k3', high: 'k5');

/// Keeps what it is sent, and gives it back.
class _Server {
  final FakeSketchHttp sketches = FakeSketchHttp()..add(linesForTools());
  final List<Map<String, dynamic>> before = [
    _sketch('k1'),
    {'type': 'extrude', 'id': 'f2', 'sketch_feature_id': 'k1', 'extrude_type': 'boss', 'start_distance': 0, 'end_distance': 20, 'locked': true, 'produces': 'body'},
    _sketch('k3'),
    {'type': 'create_plane', 'id': 'f4', 'plane_type': 'offset_face', 'locked': true, 'produces': 'plane', 'face_refs': <Object>[]},
    _sketch('k5'),
    _sketch('k6'),
  ];
  final List<Map<String, dynamic>> after = [];

  /// What was asked and is not here.
  final List<String> missing = [];

  static Map<String, dynamic> _sketch(String id) => {'type': 'sketch', 'id': id, 'sketch_id': 'of-$id', 'locked': true, 'produces': 'sketch'};

  Map<String, dynamic> make(String path, Map<String, dynamic> body) {
    final made = {'type': path.replaceFirst('-features', '').replaceAll('-', '_'), 'id': 't${after.length + 1}', ...body, 'locked': false, 'produces': 'body'};
    after.add(made);
    return made;
  }

  Future<http.Response> handle(http.Request r) async {
    if (await sketches.handle(r) case final answer?) return answer;
    final path = r.url.path;
    final features = [...before, sketches.feature('s1'), ...after];
    final body = r.body.isEmpty ? const <String, dynamic>{} : jsonDecode(r.body) as Map<String, dynamic>;
    if (path == '/health') return json({'status': 'ok', 'api_features': ['sketch_3d']});
    if (path == '/document/parts' || path == '/document/parts/part-1') {
      return json({'id': 'part-1', 'name': 'Part 1', 'feature_ids': [for (final f in features) f['id']], 'occurrence_ids': <String>[]});
    }
    if (path.endsWith('/features') && r.method == 'GET') return json(features);
    if (path.endsWith('/mesh')) {
      final m = boxMesh(Vector3(100, 0, 0), Vector3(120, 20, 20), id: 'f2').mesh;
      return json([
        {
          'body_id': 'f2',
          'source': 'computed',
          'mesh': {
            'vertices': m.vertices,
            'normals': m.normals,
            'triangle_indices': m.triangleIndices,
            'edges': m.edges,
            'face_ids': m.faceIds,
            'edge_ids': m.edgeIds,
            'topology_vertices': m.topologyVertices,
            'topology_vertex_ids': m.topologyVertexIds,
            'face_edge_ids': m.faceEdgeIds,
            'face_is_planar': m.faceIsPlanar,
          },
        },
      ]);
    }
    if (RegExp(r'^/document/parts/part-1/([a-z-]+-features)(?:/([a-z0-9]+))?$').firstMatch(path) case final match?) {
      if (r.method == 'POST') return json(make(match.group(1)!, body), 201);
      if (r.method == 'PATCH') return json(after.singleWhere((f) => f['id'] == match.group(2))..addAll(body));
    }
    if (RegExp(r'^/document/parts/part-1/features/([a-z0-9]+)/sketch-(origin|orientation)$').firstMatch(path) case final match?) {
      return json([...before, ...after].singleWhere((f) => f['id'] == match.group(1))..addAll(body));
    }
    if (RegExp(r'^/sketch/sketches/([^/]+)(/profile)?').firstMatch(path) case final match?) {
      if (match.group(2) != null) {
        return json({'status': 'closed_loop', 'detail': '', 'profile': {'point_ids': <String>[], 'line_ids': <String>[]}});
      }
      if (path.split('/').length == 4) {
        return json({'id': match.group(1), 'origin_point_id': 'o', 'plane': 'XY', 'flip': false, 'rotation_quarter_turns': 0, 'point_count': 0});
      }
      return json(<Object>[]);
    }
    missing.add('${r.method} $path');
    return json({'detail': 'not here: $path'}, 404);
  }
}

/// Among the buttons for a selected 3D sketch.
final Finder _edit = find.byKey(const ValueKey('selection-feature-Edit'));

void main() {
  late _Server server;

  setUpAll(findThereIsNoGpu);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server = _Server();
  });

  Future<PartHand> open(WidgetTester tester) async {
    final p = PartHand(tester);
    await p.open(MockClient(server.handle), partId: 'part-1');
    return p;
  }

  const three = 's1';

  for (final tool in editedTools) {
    testWidgets('${tool.row} takes one as its ${tool.field}, and shows it again', (tester) async {
      server.make(tool.path, tool.body(_before));
      final p = await open(tester);
      await tool.run(p, three, () async => server.after.single);
    });
  }

  for (final (tool, type) in [('Sweep', 'sweep'), ('Swept Surface', 'swept_surface')]) {
    testWidgets('$tool along three of them', (tester) async {
      final p = await open(tester);
      await sweepAlong(p, tool, three);
      expect(server.after.single['type'], type);
      expect(server.after.single['path_refs'], [
        for (final id in ['a', 'b', 'c']) {'sketch_3d_feature_id': three, 'sketch_3d_line_id': id},
      ]);
    });
  }

  testWidgets('Plane through three points', (tester) async {
    final p = await open(tester);
    await planeThrough(p, three);
    expect(server.after.single['point_refs'], [
      for (final id in ['p', 'q', 'r'])
        {
          'sketch_3d_ref': {'feature_id': three, 'entity_type': 'point', 'entity_id': id},
        },
    ]);
  });

  testWidgets('Fill Surface between three lines', (tester) async {
    final p = await open(tester);
    await fillBetween(p, three);
    expect(server.after.single['boundary_refs'], [
      for (final id in ['a', 'b', 'd']) {'sketch_3d_feature_id': three, 'sketch_3d_line_id': id},
    ]);
  });

  testWidgets('a 2D sketch takes a point as its origin, and no line as its X axis', (tester) async {
    server.after.add(_Server._sketch('k7'));
    final p = await open(tester);
    await orientSketch(p, 'Sketch 5', three);
    expect(server.after.single['origin'], {
      'point_ref': {
        'sketch_3d_ref': {'feature_id': three, 'entity_type': 'point', 'entity_id': 'r'},
      },
    });
  });

  testWidgets('a tool it is not taken for says so by its name', (tester) async {
    final p = await open(tester);
    await startTool(p, 'Sweep');
    await p.pick(lineOf(three, 'a'));
    expect(find.text('Sweep does not take a line of a 3D sketch here'), findsOneWidget);
    await p.pick(pointOf(three, 'p'));
    expect(find.text('Sweep does not take a point of a 3D sketch here'), findsOneWidget);
    expect(find.byType(Sketch3DScreen), findsNothing);
  });

  testWidgets('after Plane is given up, a tap selects the sketch again', (tester) async {
    final p = await open(tester);
    await startTool(p, 'Plane');
    await p.pick(pointOf(three, 'p'));
    expect(p.viewport.selectedEntities, {pointOf(three, 'p')});
    p.viewport.onClearSelection!();
    await p.settle();
    await p.pick(pointOf(three, 'p'));
    expect(_edit, findsOneWidget, reason: 'the whole sketch is selected');
    expect(find.byType(Sketch3DScreen), findsNothing);
  });

  testWidgets('with a mouse, Ctrl and a click select it and a plain click selects its sketch', (tester) async {
    final p = await open(tester);
    p.viewport.onSelectClick!(SelectClick.toggle);
    await p.pick(pointOf(three, 'p'));
    await p.pick(lineOf(three, 'a'));
    expect(p.viewport.selectedEntities, {pointOf(three, 'p'), lineOf(three, 'a')});
    expect(find.text('Create Plane'), findsOneWidget, reason: 'a line and one of its ends');
    p.viewport.onSelectClick!(SelectClick.replace);
    await p.pick(lineOf(three, 'a'));
    expect(_edit, findsOneWidget, reason: 'the whole sketch is selected');
    expect(find.byType(Sketch3DScreen), findsNothing);
  });

  testWidgets('after Plane, another tool of the menu ends the picking', (tester) async {
    final p = await open(tester);
    await startTool(p, 'Plane');
    await startTool(p, '3D Sketch');
    await ScreenHand(tester).press('cancel');
    await p.settle();
    await p.pick(lineOf(three, 'a'));
    expect(_edit, findsOneWidget, reason: 'the whole sketch is selected');
    expect(find.byType(Sketch3DScreen), findsNothing);
  });

  testWidgets('Plane cancelled: one of its points is swapped for another', (tester) async {
    final p = await open(tester);
    await startTool(p, 'Plane');
    for (final id in ['p', 'q', 'r']) {
      await p.pick(pointOf(three, id));
    }
    await tester.tap(find.text('Create Plane (Three Points)'));
    await p.until(() => find.text('Confirm').evaluate().isNotEmpty);
    await tester.tap(find.text('Cancel'));
    await p.settle();
    await p.pick(pointOf(three, 'r'));
    await p.pick(pointOf(three, 's'));
    expect(p.viewport.selectedEntities, {for (final id in ['p', 'q', 's']) pointOf(three, id)});
  });

  testWidgets('Fill Surface cancelled: one of its lines is swapped for another', (tester) async {
    final p = await open(tester);
    await startTool(p, 'Fill Surface');
    for (final id in ['a', 'b', 'c']) {
      await p.pick(lineOf(three, id));
    }
    await startTool(p, 'Fill Surface');
    await tester.tap(find.text('Cancel'));
    await p.settle();
    await p.pick(lineOf(three, 'c'));
    await p.pick(lineOf(three, 'd'));
    expect(p.viewport.selectedEntities, {for (final id in ['a', 'b', 'd']) lineOf(three, id)});
  });

  testWidgets('Select Other after a tap that let a point go selects it again', (tester) async {
    final p = await open(tester);
    await planeThrough(p, three);
    final points = {for (final id in ['p', 'q', 'r']) pointOf(three, id)};
    expect(p.viewport.selectedEntities, points);
    await p.pick(pointOf(three, 'r'));
    expect(p.viewport.selectedEntities, isNot(contains(pointOf(three, 'r'))));
    p.viewport.onSelectOtherRequested!(const [], Offset.zero, undoToggle: pointOf(three, 'r'));
    await p.settle();
    expect(p.viewport.selectedEntities, points);
  });

  testWidgets('Select Other after a point that was not taken selects nothing', (tester) async {
    final p = await open(tester);
    await startTool(p, 'Fill Surface');
    await p.pick(lineOf(three, 'a'));
    await p.pick(pointOf(three, 'p'));
    expect(find.text('Fill Surface does not take a point of a 3D sketch'), findsOneWidget);
    p.viewport.onSelectOtherRequested!(const [], Offset.zero, undoToggle: pointOf(three, 'p'));
    await p.settle();
    expect(p.viewport.selectedEntities, {lineOf(three, 'a')});
  });

  testWidgets('a round face that a Move Face runs along is not one of the faces it moves', (tester) async {
    final faces = [shapeRef('face', 1, 'f2')], axis = {'face_ref': shapeRef('face', 4, 'f2')};
    server.make('move-face-features', {'face_refs': faces, 'direction_ref': axis, 'direction_distance': 5});
    final p = await open(tester);
    await p.editRow('Move Face 1');
    await tester.ensureVisible(find.text('Confirm'));
    await tester.tap(find.text('Confirm'));
    await p.until(() => find.text('Confirm').evaluate().isEmpty);
    expect(server.after.single['face_refs'], faces);
    expect(server.after.single['direction_ref'], axis);
  });
}
