import 'dart:convert';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_screen.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/viewport3d/assembly_tree_view.dart';
import 'package:didsa_cad_client/viewport3d/feature_picker_sheet.dart';
import 'package:didsa_cad_client/viewport3d/feature_tree_helpers.dart';
import 'package:didsa_cad_client/viewport3d/fillet_panel.dart';
import 'package:didsa_cad_client/viewport3d/part_screen.dart';
import 'package:didsa_cad_client/viewport3d/selection_context_panel.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:didsa_cad_client/viewport3d/sweep_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import 'fake_sketch_http.dart';
import 'hand.dart' show x, y;
import 'part_hand.dart';
import 'screen_hand.dart';

/// An L of two lines: a and b.
Sketch3DState _bent() => Sketch3DState(
      points: [Sketch3DPoint('p', Vector3(600, 0, 0)), Sketch3DPoint('q', Vector3(600, 300, 0))],
      lines: const [Sketch3DLine('a', originId, 'p'), Sketch3DLine('b', 'p', 'q', construction: true)],
    );

/// A 2D sketch, and the Sweep of it along [line] of `s1`.
List<Map<String, dynamic>> _sweepAlong(String line) => [
      {'type': 'sketch', 'id': 'f2', 'sketch_id': 'k', 'locked': true, 'produces': 'sketch'},
      {
        'type': 'sweep',
        'id': 'f3',
        'sketch_feature_id': 'f2',
        'mode': 'boss',
        'locked': false,
        'produces': 'body',
        'path_refs': [
          {'sketch_3d_feature_id': 's1', 'sketch_3d_line_id': line},
        ],
      },
    ];

/// One Part whose features are 3D sketches, and a 2D sketch and a Sweep that go around with them.
class _Backend {
  final FakeSketchHttp sketches = FakeSketchHttp();
  List<String> apiFeatures = ['sketch_3d'];

  /// The other features, after the 3D sketches.
  List<Map<String, dynamic>> others = [];
  final List<String> writes = [];
  final List<String> notBuilt = [];

  /// The bodies of the calls that made a Create Plane.
  final List<Map<String, dynamic>> planes = [];

  Future<http.Response> handle(http.Request r) async {
    if (await sketches.handle(r) case final answer?) return answer;
    final path = r.url.path;
    if (r.method != 'GET') writes.add('${r.method} $path');
    final features = [for (final id in sketches.sketches.keys) sketches.feature(id), ...others];
    if (path == '/health') return json({'status': 'ok', 'api_features': apiFeatures});
    if (path == '/document/new') return json({'document_id': 'd', 'part_ids': <String>[]}, 201);
    if (path == '/document/parts' || path == '/document/parts/part-1') {
      return json({'id': 'part-1', 'name': 'Part 1', 'feature_ids': [for (final f in features) f['id']], 'occurrence_ids': <String>[]});
    }
    if (path.endsWith('/features') && r.method == 'GET') return json(features);
    if (path.endsWith('/create-plane-features') && r.method == 'POST') {
      final sent = jsonDecode(r.body) as Map<String, dynamic>;
      planes.add(sent);
      final plane = {
        'type': 'create_plane',
        'id': 'plane-1',
        'plane_type': sent['plane_type'],
        'origin': [600, 0, 0],
        'normal': [1, 0, 0],
        'x_axis': [0, 1, 0],
        'y_axis': [0, 0, 1],
        'locked': false,
        'produces': 'plane',
      };
      others.add(plane);
      return json(plane, 201);
    }
    if (path.endsWith('/visibility')) {
      final sent = jsonDecode(r.body) as Map<String, dynamic>;
      return json({'hidden_feature_ids': sent['hidden'] == true ? sent['feature_ids'] : <String>[]});
    }
    if (path.endsWith('/cascade-preview')) return json({'feature_ids': [path.split('/').reversed.elementAt(1)]});
    if (r.method == 'DELETE' && path.endsWith('/cascade')) {
      final id = path.split('/').reversed.elementAt(1);
      sketches.sketches.remove(id);
      return json({'deleted_feature_ids': [id], 'deleted_sketch_ids': <String>[]});
    }
    if (r.method == 'DELETE' && path.startsWith('/document/parts/part-1/features/')) {
      sketches.sketches.remove(path.split('/').last);
      return http.Response('', 204);
    }
    if (r.method == 'PATCH' && path.endsWith('/fillet-features/f3')) return json(others.last);
    if (path.endsWith('/mesh')) {
      notBuilt.addAll(r.url.queryParametersAll['rollback_excluded_feature_ids'] ?? const []);
      return json(<Object>[]);
    }
    if (path == '/sketch/sketches/k') return json({'id': 'k', 'plane': 'XY', 'flip': false, 'rotation_quarter_turns': 0, 'point_count': 0});
    if (path.startsWith('/sketch/sketches/k/profile')) return json({'status': 'closed', 'loops': <Object>[]});
    if (path.startsWith('/sketch/sketches/k/')) return json(<Object>[]);
    return json({'detail': 'not here: $path'}, 404);
  }
}

void main() {
  late _Backend server;

  setUpAll(findThereIsNoGpu);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server = _Backend();
  });

  Future<PartHand> open(WidgetTester tester) async {
    final h = PartHand(tester);
    await h.open(MockClient(server.handle));
    return h;
  }

  test('the feature of the list, its name and its picture', () {
    server.sketches.warnings = [
      {'type': 'lost_reference', 'id': 'r'}
    ];
    server.sketches.add(_bent());
    final f = FeatureDto.fromJson(server.sketches.feature('s1'));
    expect(f.sketch3D!.state.lines, hasLength(2));
    expect(f.warnings, [contains('is gone')]);
    expect(f.sketchId, isNull);
    expect(featureDisplayName([f], 0), '3D Sketch 1');
    expect(assemblyTreeFeatureAsset(f.type), endsWith('feature_sketch_3d.svg'));
  });

  testWidgets('the Add menu makes one, and what is drawn stays and shows', (tester) async {
    final p = await open(tester);
    await p.start();
    await tester.tap(p.tile);
    await p.settle();
    final h = ScreenHand(tester);
    await h.ready();
    expect(server.sketches.calls, ['create']);
    await h.towards(x);
    await h.type('600');
    await h.press('line');
    await h.towards(y);
    await h.type('300');
    await h.press('line');
    await h.answered();
    await h.press('close');
    await p.settle();
    expect(find.byType(Sketch3DScreen), findsNothing);
    expect(server.writes.where((w) => w.startsWith('DELETE')), isEmpty);
    expect(p.viewport.sketchGeometries['s1']!.lineSegments, hasLength(2));
  });

  for (final key in ['close', 'cancel']) {
    testWidgets('one with nothing in it goes again on $key', (tester) async {
      final p = await open(tester);
      await p.start();
      await tester.tap(p.tile);
      await p.settle();
      await ScreenHand(tester).press(key);
      await p.settle();
      expect(server.writes, contains('DELETE /document/parts/part-1/features/s1'));
      expect(p.viewport.sketchGeometries, isEmpty);
    });
  }

  testWidgets('a server that does not list it is not asked for one', (tester) async {
    server.apiFeatures = ['spring'];
    final p = await open(tester);
    await p.start();
    expect(find.byKey(const ValueKey('start-tile-New Sketch')), findsOneWidget);
    expect(p.tile, findsNothing);
    final start = kFeatureGroups.first;
    expect(start.entriesOn((_) => false).map((e) => e.action), isNot(contains(FeaturePickerAction.sketch3D)));
    expect(start.entriesOn((f) => f == 'sketch_3d').map((e) => e.action), contains(FeaturePickerAction.sketch3D));
  });

  testWidgets('its lines are in the part view, dashed when for construction', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    final shown = p.viewport.sketchGeometries['s1']!;
    expect(shown.lineIds, ['a', 'b']);
    expect(shown.constructionIds, {'b'});
    expect(shown.lineSegments.last.$2.y, 300);
  });

  const lineA = SelectionEntityRef(kind: SelectionEntityKind.sketchLine, sketchFeatureId: 's1', sketchEntityId: 'a');
  const lineB = SelectionEntityRef(kind: SelectionEntityKind.sketchLine, sketchFeatureId: 's1', sketchEntityId: 'b');

  Finder button(String label) => find.byKey(ValueKey('selection-feature-$label'));

  /// The buttons over the list of what is selected, in their order.
  List<String> offered(WidgetTester tester) => [
        for (final b in tester.widgetList<OutlinedButton>(
            find.descendant(of: find.byType(SelectionContextPanel), matching: find.byType(OutlinedButton))))
          (b.child! as Text).data!,
      ];

  /// Two taps at once.
  Future<void> doubleTap(WidgetTester tester, PartHand p, SelectionEntityRef entity) async {
    p.viewport.onSelectionToggle!(entity);
    await tester.pump(const Duration(milliseconds: 200));
    await p.pick(entity);
  }

  testWidgets('a tap on a line selects the sketch, lit in the view and the tree, and offers what can be done with it', (tester) async {
    server
      ..apiFeatures = ['sketch_3d', 'fabrications', 'plane.square_to_line']
      ..sketches.add(_bent())
      ..sketches.add(_bent());
    final p = await open(tester);
    await p.tapInView('s1', 'a');
    expect(find.byType(Sketch3DScreen), findsNothing);
    expect(p.viewport.selectedEntities, {lineA, lineB}, reason: 'all of it is lit');
    expect(offered(tester), ['Edit', 'Hide', 'Delete', 'Fabrication', 'Create Plane', 'Roll back to here']);
    expect(find.text('3D Sketch 1, line'), findsOneWidget);
    // A tap on another line of it, or on another sketch, selects that instead.
    await p.tapInView('s1', 'b');
    expect(p.viewport.selectedEntities, {lineA, lineB});
    await p.tapInView('s2', 'a');
    expect(p.viewport.selectedEntities.map((e) => e.sketchFeatureId).toSet(), {'s2'});
    expect(find.text('3D Sketch 2, line'), findsOneWidget);
    await p.showTree();
    expect(tester.widget<AssemblyTreeView>(find.byType(AssemblyTreeView).last).model.selectedKey, '#feature:s2');
    expect(button('Edit'), findsOneWidget, reason: 'the same buttons beside the open tree');
  });

  testWidgets('a point selects it too, and the lights are the same set until something changes', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    const q = SelectionEntityRef(kind: SelectionEntityKind.sketchPoint, sketchFeatureId: 's1', sketchEntityId: 'q');
    await p.pick(q);
    final lit = p.viewport.selectedEntities;
    expect(lit, {q, lineA, lineB});
    expect(offered(tester), ['Edit', 'Hide', 'Delete', 'Roll back to here']);
    tester.element(find.byType(PartScreen)).markNeedsBuild();
    await p.settle();
    expect(p.viewport.selectedEntities, same(lit));
  });

  testWidgets('a later tap on the same line, the X of the list, or an empty tap lets it go', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    for (final letGo in [
      () => p.tapInView('s1', 'a'),
      () => tester.tap(find.byTooltip('Remove from selection')),
      () async => p.viewport.onClearSelection!(),
    ]) {
      await p.tapInView('s1', 'a');
      expect(p.viewport.selectedEntities, hasLength(2));
      await letGo();
      await p.settle();
      expect(p.viewport.selectedEntities, isEmpty);
      expect(find.byType(Sketch3DScreen), findsNothing);
      expect(button('Edit'), findsNothing);
    }
  });

  testWidgets('Hide and Show, then Delete', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.tapInView('s1', 'a');
    await tester.tap(button('Hide'));
    await p.settle();
    expect(p.viewport.sketchGeometries, isEmpty);
    expect(p.viewport.selectedHiddenSketchId, 's1');
    await tester.tap(button('Show'));
    await p.settle();
    expect(p.viewport.sketchGeometries, contains('s1'));
    await tester.tap(button('Delete'));
    await p.settle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Delete')));
    await p.settle();
    expect(server.sketches.sketches, isEmpty);
    expect(p.viewport.selectedEntities, isEmpty);
    expect(find.byType(SelectionContextPanel), findsNothing);
  });

  testWidgets('with Plane open and cancelled, a tap on another line still selects', (tester) async {
    server
      ..apiFeatures = ['sketch_3d', 'plane.square_to_line']
      ..sketches.add(_bent())
      ..sketches.add(_bent());
    final p = await open(tester);
    await p.tapInView('s1', 'a');
    await tester.tap(find.text('Create Plane'));
    await p.settle();
    expect(server.planes.single['plane_type'], 'square_to_line');
    await tester.tap(find.text('Cancel').last);
    await p.settle();
    expect(p.viewport.selectedEntities, {lineA, lineB});
    await p.tapInView('s2', 'a');
    expect(p.viewport.selectedEntities.map((e) => e.sketchFeatureId).toSet(), {'s2'});
  });

  const edge = SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: 'x', id: 1);
  const edge2 = SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: 'x', id: 2);

  testWidgets('the next pick of something else replaces the sketch', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.tapInView('s1', 'a');
    await p.pick(edge);
    expect(p.viewport.selectedEntities, {edge});
    expect(button('Edit'), findsNothing);
  });

  testWidgets('Select Other takes its first tap on a sketch back, or the one that left it', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.pick(edge);
    await p.pick(edge2);
    await p.tapInView('s1', 'a');
    expect(p.viewport.selectedEntities, {lineA, lineB});
    p.viewport.onSelectOtherRequested!(const [], Offset.zero, undoToggle: lineA);
    await p.settle();
    expect(p.viewport.selectedEntities, {edge, edge2});
    p.viewport.onSelectionToggle!(edge); // Closes the list.
    await p.settle();

    await p.tapInView('s1', 'a');
    await p.pick(edge);
    p.viewport.onSelectOtherRequested!(const [], Offset.zero, undoToggle: edge);
    await p.settle();
    expect(p.viewport.selectedEntities, {lineA, lineB}, reason: 'the sketch is selected again');
  });

  testWidgets('a tap that selects nothing leaves the sketch selected', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.tapInView('s1', 'a');
    await p.pick(const SelectionEntityRef(kind: SelectionEntityKind.component, occurrenceId: 'x#pattern:1'));
    expect(p.viewport.selectedEntities, {lineA, lineB});
    expect(button('Edit'), findsOneWidget);
  });

  testWidgets('its buttons are not there while New Sketch waits for a plane', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.tapInView('s1', 'a');
    expect(button('Edit'), findsOneWidget);
    await p.start();
    await tester.tap(find.byKey(const ValueKey('start-tile-New Sketch')));
    await p.settle();
    expect(button('Edit'), findsNothing);
  });

  testWidgets('the second tap of a double tap goes through the buttons that the first one brought', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    p.viewport.onSelectionToggle!(lineA);
    await tester.pump(const Duration(milliseconds: 100));
    expect(button('Hide'), findsOneWidget);
    expect(button('Hide').hitTestable(), findsNothing);
    await p.settle();
    expect(button('Hide').hitTestable(), findsOneWidget);
    p.viewport.onSelectionToggle!(lineB);
    await tester.pump(const Duration(milliseconds: 100));
    expect(button('Hide').hitTestable(), findsOneWidget, reason: 'the drawer was there already');
    p.viewport.onClearSelection!();
    await p.settle();
    p.viewport.onSelectionToggle!(lineA);
    p.viewport.onSelectionToggle!(edge);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip('Remove from selection').hitTestable(), findsOneWidget, reason: 'not a double tap any more');
  });

  testWidgets('beside an open tree on a wide screen, the plane is offered too', (tester) async {
    server
      ..apiFeatures = ['sketch_3d', 'plane.square_to_line']
      ..sketches.add(_bent());
    final p = await open(tester);
    tester.view.physicalSize = const Size(1000, 700);
    await p.showTree();
    await p.tapInView('s1', 'a');
    expect(offered(tester), contains('Create Plane'));
  });

  testWidgets('after Fill Surface the taps gather lines, also with the sketch selected before', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.tapInView('s1', 'a');
    await p.start();
    await tester.ensureVisible(find.byKey(const ValueKey('start-tile-Fill Surface')));
    await tester.tap(find.byKey(const ValueKey('start-tile-Fill Surface')));
    await p.settle();
    await p.tapInView('s1', 'a');
    expect(p.viewport.selectedEntities, {lineA});
    expect(button('Edit'), findsNothing);
    await p.tapInView('s1', 'b');
    expect(p.viewport.selectedEntities, {lineA, lineB});
  });

  testWidgets('the features used last are above the groups of the Start menu, once there are any', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.start();
    expect(find.text(kRecentFeaturesTitle), findsNothing);
    await tester.tap(find.byKey(const ValueKey('start-tile-Fillet')));
    await p.settle();
    await tester.tap(find.text('Cancel').last);
    await p.settle();
    await p.start();
    expect(find.text(kRecentFeaturesTitle), findsOneWidget);
    expect(find.byKey(const ValueKey('start-recent-Fillet')), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getStringList('recent_features'), ['fillet']);
  });

  testWidgets('Edit opens the sketch from there', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.tapInView('s1', 'a');
    await tester.tap(button('Edit'));
    await p.settle();
    expect(find.byType(Sketch3DScreen), findsOneWidget);
  });

  testWidgets('a double tap on a line opens the sketch, with the part as it was before it', (tester) async {
    server.sketches
      ..add(_bent())
      ..add(_bent());
    final p = await open(tester);
    await doubleTap(tester, p, lineA);
    final screen = tester.widget<Sketch3DScreen>(find.byType(Sketch3DScreen));
    expect(screen.opened.id, 's1');
    expect(screen.title, '3D Sketch 1');
    expect(server.notBuilt, contains('s2'));
    expect(screen.source!.otherSketchGeometries, isEmpty, reason: 'the later one is not there');
    server.notBuilt.clear();
    await ScreenHand(tester).press('close');
    await p.settle();
    expect(find.byType(Sketch3DScreen), findsNothing);
    expect(p.viewport.sketchGeometries.keys, ['s1', 's2']);
    expect(server.notBuilt.where((id) => id == 's2').length, lessThan(3));
  });

  testWidgets('one that moved with the part is drawn where it is now', (tester) async {
    server.sketches
      ..add(_bent())
      ..add(_bent());
    server.others = [
      {
        'type': 'fillet',
        'id': 'f3',
        'edge_refs': [
          {'body_id': 'b', 'shape_type': 'edge', 'index': 0},
        ],
        'radius': 2.0,
        'locked': false,
        'produces': 'body',
      },
    ];
    final p = await open(tester);
    // As the server does when it finds the part changed.
    server.sketches.sketches['s2']!.state = Sketch3DState(
      points: [Sketch3DPoint('p', Vector3(620, 0, 0))],
      lines: const [Sketch3DLine('a', originId, 'p')],
    );
    // This asks for the features again, and not for the sketches.
    await p.editRow('Fillet 1');
    await tester.tap(find.descendant(of: find.byType(FilletPanel), matching: find.text('Confirm')));
    await p.settle();
    expect(p.viewport.sketchGeometries['s2']!.lineSegments.single.$2.x, 620);
    expect(p.viewport.sketchGeometries['s1']!.lineSegments, hasLength(2));
    expect(p.viewport.framedSketchIds, {'s1', 's2'});
  });

  testWidgets('with Section open, a tap on a line does not open the sketch', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.start();
    await tester.tap(find.byKey(const ValueKey('ribbon-tab-evaluate')));
    await p.settle();
    await tester.tap(find.byKey(const ValueKey('start-tile-Section')));
    await p.settle();
    await p.tapInView('s1', 'a');
    expect(find.byType(Sketch3DScreen), findsNothing);
    expect(find.text('Section does not take a line of a 3D sketch here'), findsOneWidget);
  });

  testWidgets('its row in the tree opens it too', (tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.editRow('3D Sketch 1');
    expect(find.byType(Sketch3DScreen), findsOneWidget);
    await ScreenHand(tester).press('close');
    await p.settle();
    expect(find.byType(Sketch3DScreen), findsNothing);
  });

  testWidgets('a Sweep along a 3D line opens for editing', (tester) async {
    server.sketches.add(_bent());
    server.others = _sweepAlong('a');
    final p = await open(tester);
    await p.editRow('Sweep 1');
    expect(find.byType(SweepPanel), findsOneWidget);
    await p.tapInView('s1', 'b');
    expect(find.byType(Sketch3DScreen), findsNothing);
    expect(find.text('Sweep does not take a line of a 3D sketch here'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Future<PartHand> startPlane(WidgetTester tester) async {
    server.sketches.add(_bent());
    final p = await open(tester);
    await p.start();
    await tester.tap(find.byKey(const ValueKey('start-tile-Plane')));
    await p.settle();
    return p;
  }

  SelectionEntityRef point(String id) => SelectionEntityRef(kind: SelectionEntityKind.sketchPoint, sketchFeatureId: 's1', sketchEntityId: id);

  for (final (name, end, id) in [
    ('its end', point('p'), 'p'),
    ('the Origin it starts at', const SelectionEntityRef(kind: SelectionEntityKind.originPoint), originId),
  ]) {
    testWidgets('after Plane, a 3D line and $name make a plane square to the line there', (tester) async {
      server.apiFeatures = ['sketch_3d', 'plane.sketch_3d_line'];
      final p = await startPlane(tester);
      await p.tapInView('s1', 'a');
      expect(find.byType(Sketch3DScreen), findsNothing);
      await p.pick(end);
      await tester.tap(find.text('Create Plane'));
      await p.settle();
      expect(server.planes.single, {
        'plane_type': 'normal_to_line_at_point',
        'sketch_3d_line_ref': {'feature_id': 's1', 'entity_type': 'line', 'entity_id': 'a'},
        'sketch_3d_point_ref': {'feature_id': 's1', 'entity_type': 'point', 'entity_id': id},
      });
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a server that cannot make that plane is not asked, and the app says so', (tester) async {
    final p = await startPlane(tester);
    await p.tapInView('s1', 'a');
    await p.pick(point('p'));
    await tester.tap(find.text('Create Plane'));
    await p.settle();
    expect(server.planes, isEmpty);
    expect(find.textContaining('cannot make a plane on a 3D sketch'), findsOneWidget);
  });
}
