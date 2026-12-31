import 'dart:async';

import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/viewport3d/assembly_tree_view.dart';
import 'package:didsa_cad_client/viewport3d/feature_picker_sheet.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import '../sketch3d/fake_sketch_http.dart';
import '../sketch3d/part_hand.dart';
import '../sketch3d/screen_hand.dart' show ScreenHand, findThereIsNoGpu;
import 'fake_fabrications.dart';

/// A U of three lines, a, b and c, and a construction line d.
Sketch3DState _u() => Sketch3DState(
      points: [Sketch3DPoint('p', Vector3(600, 0, 0)), Sketch3DPoint('q', Vector3(600, 300, 0)), Sketch3DPoint('r', Vector3(0, 300, 0))],
      lines: const [
        Sketch3DLine('a', originId, 'p'),
        Sketch3DLine('b', 'p', 'q'),
        Sketch3DLine('c', 'q', 'r'),
        Sketch3DLine('d', originId, 'q', construction: true),
      ],
    );

/// One Part with 3D sketches, a box and fabrications.
class _Backend {
  final FakeSketchHttp sketches = FakeSketchHttp();
  final FakeFabrications frames = FakeFabrications();
  List<String> apiFeatures = ['sketch_3d', 'fabrications'];
  bool box = false;

  /// Features after the frames, and what goes with a feature.
  final List<Map<String, dynamic>> others = [];
  final Map<String, List<String>> going = {};
  final List<String> writes = [];

  /// The next meshes that have a frame in them wait for this, with what they had to say when they were asked.
  Completer<void>? holdMeshes;

  _Backend() {
    frames.linesOf = (id) => [for (final l in sketches.sketches[id]?.state.lines ?? const <Sketch3DLine>[]) if (!l.construction) l.id];
  }

  List<Map<String, dynamic>> get features => [
        for (final id in sketches.sketches.keys) sketches.feature(id),
        for (final id in frames.frames.keys) frames.feature(id),
        ...others,
      ];

  Future<http.Response> handle(http.Request r) async {
    final path = r.url.path;
    if (r.method != 'GET') writes.add('${r.method} $path');
    if (await sketches.handle(r) ?? await frames.handle(r) case final answer?) return answer;
    if (path == '/health') return json({'status': 'ok', 'api_features': apiFeatures});
    if (path == '/document/new') return json({'document_id': 'd', 'part_ids': <String>[]}, 201);
    if (path == '/document/parts' || path == '/document/parts/part-1') {
      return json({'id': 'part-1', 'name': 'Part 1', 'feature_ids': [for (final f in features) f['id']], 'occurrence_ids': <String>[]});
    }
    if (path.endsWith('/features') && r.method == 'GET') return json(features);
    if (r.method == 'DELETE' && path.startsWith('/document/parts/part-1/features/')) {
      if (!path.endsWith('/cascade') && path.split('/').last != features.last['id']) return json({'detail': 'Only the last Feature in a Part can be deleted'}, 400);
      final gone = going[path.split('/')[5]] ?? [path.split('/')[5]];
      gone.forEach(sketches.sketches.remove);
      gone.forEach(frames.frames.remove);
      others.removeWhere((f) => gone.contains(f['id']));
      return path.endsWith('/cascade') ? json({'deleted_feature_ids': gone, 'deleted_sketch_ids': <String>[]}) : http.Response('', 204);
    }
    if (path.endsWith('/cascade-preview')) {
      final id = path.split('/')[5];
      return json({'feature_ids': going[id] ?? [id]});
    }
    if (path.endsWith('/mesh')) {
      final without = {...?r.url.queryParametersAll['rollback_excluded_feature_ids']};
      final answer = json([
        if (box) {'body_id': 'box', 'source': 'computed', 'mesh': boxMeshJson()},
        ...frames.meshes(without: without),
      ]);
      if (holdMeshes case final gate? when frames.meshes(without: without).isNotEmpty) await gate.future;
      return answer;
    }
    return json({'detail': 'not here: $path'}, 404);
  }
}

Finder _key(String key) => find.byKey(ValueKey(key));

void main() {
  late _Backend server;

  setUpAll(findThereIsNoGpu);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server = _Backend()..sketches.add(_u());
  });

  Future<PartHand> open(WidgetTester tester) async {
    final h = PartHand(tester);
    await h.open(MockClient(server.handle));
    return h;
  }

  Future<void> press(PartHand h, String key) async {
    await h.tester.tap(_key(key));
    await h.settle();
  }

  /// Add > Features > Fabrication, and the section that is chosen already.
  Future<PartHand> begin(WidgetTester tester) async {
    final h = await open(tester);
    await h.start();
    await press(h, 'ribbon-tab-features');
    await tester.ensureVisible(_key('start-tile-Fabrication'));
    await h.settle();
    await press(h, 'start-tile-Fabrication');
    await h.until(() => _key('section-use').evaluate().isNotEmpty);
    await press(h, 'section-use');
    expect(_key('fabrication-panel'), findsOneWidget);
    return h;
  }

  String count(WidgetTester tester) => tester.widget<Text>(_key('fabrication-count')).data!;
  List<String> stored() => [
        for (final s in FabricationState(server.frames.frames.values.single).sources)
          s.isWholeSketch ? 'whole-${s.except}' : s.line!.sketch3DLineId ?? 'edge ${s.line!.edgeRef!.index}',
      ];
  Set<String> lit(PartHand h) => {
        for (final e in h.viewport.selectedEntities) e.kind == SelectionEntityKind.edge ? 'edge ${e.id}' : e.sketchEntityId,
      };

  testWidgets('section, lines, members, Done', (tester) async {
    final h = await begin(tester);
    expect(server.writes.where((w) => w.contains('fabrication')), isEmpty);
    await h.tapInView('s1', 'a');
    await h.tapInView('s1', 'b');
    expect(stored(), ['a', 'b']);
    expect(lit(h), {'a', 'b'});
    expect(count(tester), startsWith('2 members'));
    expect(count(tester), endsWith('4.0 kg'));
    expect(h.viewport.previewExtraBodies, hasLength(2));
    expect(h.viewport.bodies, isEmpty, reason: 'a tap goes through a member to its line');
    await h.tapInView('s1', 'a');
    expect(stored(), ['b']);
    expect(h.viewport.previewExtraBodies, hasLength(1));
    await press(h, 'fabrication-done');
    expect(_key('fabrication-panel'), findsNothing);
    expect(h.viewport.previewExtraBodies, isEmpty);
    expect(h.viewport.bodies, hasLength(1));
    expect(h.viewport.selectedEntities, isEmpty);
    expect(server.frames.frames, hasLength(1));
  });

  testWidgets('what can not be a member says why, and does not light up', (tester) async {
    final h = await begin(tester);
    await h.tapInView('s1', 'd');
    expect(tester.widget<Text>(_key('fabrication-hint')).data, contains('construction line'));
    const arc = SelectionEntityRef(kind: SelectionEntityKind.sketchArc, sketchFeatureId: 's1', sketchEntityId: 'x');
    await h.pick(arc);
    expect(tester.widget<Text>(_key('fabrication-hint')).data, contains('An arc can not'));
    expect(server.frames.frames, isEmpty);
    final takes = h.viewport.hoverTakes!;
    expect(takes(arc), isFalse);
    expect(takes(const SelectionEntityRef(kind: SelectionEntityKind.sketchLine, sketchFeatureId: 's1', sketchEntityId: 'a')), isTrue);
    await press(h, 'fabrication-done');
  });

  testWidgets('a straight edge of a body, and a box over it all takes the sketch lines', (tester) async {
    server.box = true;
    final h = await begin(tester);
    const edge = SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: 'box', id: 2);
    await h.pick(edge);
    expect(stored(), ['edge 2']);
    expect(lit(h), {'edge 2'});
    SelectionEntityRef line(String id) => SelectionEntityRef(kind: SelectionEntityKind.sketchLine, sketchFeatureId: 's1', sketchEntityId: id);
    h.viewport.onBoxSelect!([line('a'), line('c'), line('d'), const SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: 'box', id: 3)]);
    await h.settle();
    expect(stored(), ['edge 2', 'a', 'c']);
    await press(h, 'fabrication-cancel');
    expect(server.frames.frames, isEmpty);
    expect(h.viewport.bodies.map((b) => b.bodyId), ['box']);
  });

  testWidgets('Whole sketch takes it and gives it back; Undo and Redo, also by keys', (tester) async {
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    expect(stored(), ['whole-[]']);
    expect(lit(h), {'a', 'b', 'c'});
    await h.tapInView('s1', 'b');
    expect(stored(), ['whole-[b]']);
    await press(h, 'fabrication-undo');
    expect(stored(), ['whole-[]']);
    await press(h, 'fabrication-whole-sketch');
    expect(stored(), isEmpty);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await h.settle();
    expect(stored(), ['whole-[]']);
    await press(h, 'fabrication-redo');
    expect(stored(), isEmpty);
    await press(h, 'fabrication-done');
    expect(server.frames.frames, isEmpty, reason: 'an empty frame is no feature');
  });

  testWidgets('with two sketches, Whole sketch asks which', (tester) async {
    server.sketches.add(_u());
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    expect(server.frames.frames, isEmpty);
    await h.tapInView('s2', 'a');
    expect(FabricationState(server.frames.frames.values.single).sources.single.sketchFeatureId, 's2');
    await h.tapInView('s1', 'a');
    expect(stored(), ['whole-[]', 'a']);
    await press(h, 'fabrication-cancel');
  });

  testWidgets('fast taps on a slow server', (tester) async {
    final h = await begin(tester);
    final gate = Completer<void>();
    server.frames.before = (_) async {
      await gate.future;
      return null;
    };
    await h.tapInView('s1', 'a');
    await h.tapInView('s1', 'b');
    await h.tapInView('s1', 'c');
    expect(lit(h), {'a', 'b', 'c'});
    expect(_key('fabrication-working'), findsOneWidget);
    gate.complete();
    await h.settle();
    expect(server.frames.calls, ['create 1', 'state 3']);
    expect(h.viewport.previewExtraBodies, hasLength(3));
    await press(h, 'fabrication-done');
  });

  testWidgets('one member without a material: no mass is given, rather than one too small', (tester) async {
    final h = await begin(tester);
    server.frames.withoutMaterial = {memberIdOf('s1/b')};
    await h.tapInView('s1', 'a');
    expect(count(tester), endsWith('2.0 kg'));
    await h.tapInView('s1', 'b');
    expect(count(tester), endsWith('mass not known'));
    await press(h, 'fabrication-done');
  });

  testWidgets('another section for the next lines', (tester) async {
    final h = await begin(tester);
    await h.tapInView('s1', 'a');
    await press(h, 'fabrication-section');
    await tester.enterText(_key('section-search'), 'ipe 100');
    await h.settle();
    await press(h, 'section-size-ipe-IPE 100');
    await press(h, 'section-use');
    await h.tapInView('s1', 'b');
    final state = FabricationState(server.frames.frames.values.single);
    expect([for (final s in state.sources) state.sectionByKey(s.section)!.choice.section.name], ['SHS 50x50x3', 'IPE 100']);
    await press(h, 'fabrication-done');
  });

  testWidgets('in the tree: one group of members by their names; opened again, a lost line is taken out', (tester) async {
    var h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    await h.tapInView('s1', 'a');
    await press(h, 'fabrication-done');
    await h.editRow('Fabrication 1');
    await h.until(() => _key('fabrication-panel').evaluate().isNotEmpty);
    expect(lit(h), {'b', 'c'});
    await h.tapInView('s1', 'a');
    expect(stored(), ['whole-[]']);
    await press(h, 'fabrication-cancel');
    expect(stored(), ['whole-[a]'], reason: 'as it was before the edit');

    await h.showTree();
    Finder row(String text) => find.descendant(of: find.byType(AssemblyTreeView), matching: find.textContaining(text));
    expect(row('SHS 50x50x3'), findsNothing, reason: 'the group is shut');
    await tester.tap(row('Bodies'));
    await h.settle();
    await tester.tap(row('Fabrication 1').first);
    await h.settle();
    expect(row('SHS 50x50x3 (1)'), findsOneWidget);
    expect(row('SHS 50x50x3 (2)'), findsOneWidget);
  });

  testWidgets('a line that is gone shows in the panel and can be taken out', (tester) async {
    final h = await begin(tester);
    await h.tapInView('s1', 'a');
    await h.tapInView('s1', 'b');
    server.frames.gone = {'s1/b'};
    await press(h, 'fabrication-done');
    await h.editRow('Fabrication 1');
    await h.until(() => find.text('Take out').evaluate().isNotEmpty);
    await tester.tap(find.text('Take out'));
    await h.settle();
    expect(stored(), ['a']);
    expect(find.text('Take out'), findsNothing);
    await press(h, 'fabrication-done');
  });

  testWidgets('an emptied frame with something after it: Done takes it away, and asks when that goes too', (tester) async {
    final h = await begin(tester);
    await h.tapInView('s1', 'a');
    server.others.add({'type': 'fillet', 'id': 'f9', 'edge_refs': <Object>[], 'radius': 2.0, 'locked': false, 'produces': 'body'});
    server.sketches.add(_u());
    server.going['frame-1'] = ['frame-1', 'f9', 's2'];
    await press(h, 'fabrication-done');
    await h.editRow('Fabrication 1');
    await h.until(() => _key('fabrication-panel').evaluate().isNotEmpty);
    await h.tapInView('s1', 'a');
    await press(h, 'fabrication-done');
    await tester.tap(find.text('Cancel').last);
    await h.settle();
    expect(_key('fabrication-panel'), findsOneWidget);
    expect(server.frames.frames, hasLength(1));
    expect(h.viewport.sketchGeometries.keys, contains('s2'));
    await press(h, 'fabrication-done');
    await tester.tap(find.text('Delete all'));
    await h.until(() => _key('fabrication-panel').evaluate().isEmpty);
    expect(server.frames.frames, isEmpty);
    expect(server.others, isEmpty);
    expect(h.viewport.sketchGeometries.keys, ['s1']);
  });

  testWidgets('an emptied frame that another frame stands on: Done says what that one loses', (tester) async {
    final h = await begin(tester);
    await h.tapInView('s1', 'a');
    final first = FabricationState(server.frames.frames.values.single);
    var n = 0;
    server.frames.frames['frame-2'] = FabricationState.empty
        .withLines([FrameLine.ofEdge(bodyId: 'frame-1#${memberIdOf('s1/a')}', edge: 3), const FrameLine.ofSketch(sketchFeatureId: 's1', lineId: 'b')],
            first.sections.single.choice, () => 'n${n++}')
        .json;
    await press(h, 'fabrication-done');
    await h.editRow('Fabrication 1');
    await h.until(() => _key('fabrication-panel').evaluate().isNotEmpty);
    await h.tapInView('s1', 'a');
    await press(h, 'fabrication-done');
    expect(find.textContaining('Fabrication 2 stays, but loses 1 of its 2 members'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await h.until(() => _key('fabrication-panel').evaluate().isEmpty);
    expect(server.frames.frames.keys, ['frame-2']);
  });

  testWidgets('opened again: meshes that come late do not bring back a member that was tapped out', (tester) async {
    final h = await begin(tester);
    await h.tapInView('s1', 'a');
    await h.tapInView('s1', 'b');
    await press(h, 'fabrication-done');
    final gate = server.holdMeshes = Completer<void>();
    await h.editRow('Fabrication 1');
    await h.until(() => _key('fabrication-panel').evaluate().isNotEmpty);
    server.holdMeshes = null;
    await h.tapInView('s1', 'a');
    expect(h.viewport.previewExtraBodies, hasLength(1));
    gate.complete();
    await h.settle();
    expect(h.viewport.previewExtraBodies, hasLength(1));
  });

  testWidgets('deleting a sketch says what a frame that stays loses', (tester) async {
    server.sketches.add(_u());
    final h = await begin(tester);
    await h.tapInView('s1', 'a');
    await h.tapInView('s2', 'b');
    await h.tapInView('s2', 'c');
    await press(h, 'fabrication-done');
    await h.showTree();
    await tester.tap(find.descendant(of: find.byType(AssemblyTreeView), matching: find.text('3D Sketch 2')));
    await h.settle();
    await press(h, 'tree-bar-more');
    await tester.ensureVisible(find.text('Delete'));
    await tester.tap(find.text('Delete'));
    await h.settle();
    expect(find.textContaining('Fabrication 1 stays, but loses 2 of its 3 members'), findsOneWidget);
  });

  testWidgets('from the menu of a sketch: all of it', (tester) async {
    final h = await open(tester);
    await h.showTree();
    await tester.tap(find.descendant(of: find.byType(AssemblyTreeView), matching: find.text('3D Sketch 1')));
    await h.settle();
    await press(h, 'tree-bar-more');
    await tester.tap(find.text('Fabrication'));
    await h.settle();
    await h.until(() => _key('section-use').evaluate().isNotEmpty);
    await press(h, 'section-use');
    expect(stored(), ['whole-[]']);
    await press(h, 'fabrication-done');
  });

  testWidgets('a sketch that is closed sends back how a new member stands', (tester) async {
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    await press(h, 'fabrication-done');
    server.frames
      ..unsavedUp = {'frame-1'}
      ..calls.clear();
    await h.editRow('3D Sketch 1');
    await ScreenHand(tester).press('close');
    await h.settle();
    await h.until(() => server.frames.calls.isNotEmpty);
    expect(server.frames.calls, ['state 1']);
  });

  testWidgets('an old server: it is not offered, and nothing is asked', (tester) async {
    server.apiFeatures = ['sketch_3d'];
    final h = await open(tester);
    await h.start();
    await press(h, 'ribbon-tab-features');
    expect(_key('start-tile-Fabrication'), findsNothing);
    final sketchBased = kFeatureGroups.first;
    expect(sketchBased.entriesOn((_) => false).map((e) => e.action), isNot(contains(FeaturePickerAction.fabrication)));
    expect(sketchBased.entriesOn((f) => f == 'fabrications').map((e) => e.action), contains(FeaturePickerAction.fabrication));
  });
}
