import 'dart:async';

import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/fabrication/own_sections.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/viewport3d/assembly_tree_view.dart';
import 'package:didsa_cad_client/viewport3d/feature_picker_sheet.dart';
import 'package:didsa_cad_client/viewport3d/mouse_navigation.dart' show SelectClick;
import 'package:didsa_cad_client/viewport3d/part_toolbar.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart' hide Colors;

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

  /// What every 2D sketch of the part has in it.
  Map<String, dynamic> profile = {
    'status': 'closed_loop',
    'detail': '',
    'profile': {'point_ids': <String>[], 'line_ids': <String>[], 'inner_loops': <Object>[]},
  };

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
    if (path.startsWith('/sketch/sketches/') && path.endsWith('/profile')) return json(profile);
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
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await OwnSectionStore.load(); // nothing left over from the test before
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

  /// Taps a member and takes it out with its card.
  Future<void> takeOut(PartHand h, String line) async {
    await h.tapInView('s1', line);
    await press(h, 'member-take-out');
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
    await takeOut(h, 'a');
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
    // The member on the edge has a card like any other.
    await h.pick(edge);
    expect(lit(h), {'edge 2'});
    await press(h, 'member-turn-left');
    final state = FabricationState(server.frames.frames.values.single);
    expect(state.choiceOf(memberIdOf(state.sources.first.id)).turn, 90);
    await press(h, 'member-take-out');
    expect(stored(), ['a', 'c']);
    await press(h, 'fabrication-cancel');
    expect(server.frames.frames, isEmpty);
    expect(h.viewport.bodies.map((b) => b.bodyId), ['box']);
  });

  testWidgets('Whole sketch takes it and gives it back; Undo and Redo, also by keys', (tester) async {
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    expect(stored(), ['whole-[]']);
    expect(lit(h), {'a', 'b', 'c'});
    await takeOut(h, 'b');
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
    await takeOut(h, 'a');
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
    await takeOut(h, 'a');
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
    await takeOut(h, 'a');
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
    await takeOut(h, 'a');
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
    final create = kFeatureGroups[1];
    expect(create.entriesOn((_) => false).map((e) => e.action), isNot(contains(FeaturePickerAction.fabrication)));
    expect(create.entriesOn((f) => f == 'fabrications').map((e) => e.action), contains(FeaturePickerAction.fabrication));
  });

  // --- Joints, members and the cut list (brief E) ---

  String id(String line) => memberIdOf('s1/$line');
  SelectionEntityRef line(String l) => SelectionEntityRef(kind: SelectionEntityKind.sketchLine, sketchFeatureId: 's1', sketchEntityId: l);
  void withCorners() => server.frames.corners = [
        {'ends': ['${id('a')}:b', '${id('b')}:a'], 'at': [600, 0, 0], 'kind': 'mitre', 'order': null},
        {'ends': ['${id('b')}:b', '${id('c')}:a'], 'at': [600, 300, 0], 'kind': 'mitre', 'order': null},
      ];

  testWidgets('a dot at every joint; one with a warning has its own shape; a tap opens its card, Esc and an empty tap close it', (tester) async {
    withCorners();
    server.frames.warnings = [
      {'code': 'odd', 'message': 'This corner is odd', 'member_ids': [id('b'), id('c')], 'ends': ['${id('b')}:b', '${id('c')}:a']},
    ];
    final h = await begin(tester);
    expect(h.viewport.dots, isEmpty);
    await press(h, 'fabrication-whole-sketch');
    expect([for (final d in h.viewport.dots) (d.at.x, d.at.y, d.warning, d.chosen)], [(600, 0, false, false), (600, 300, true, false)]);
    h.viewport.onDotTap!(h.viewport.dots[1].id);
    await h.settle();
    expect(_key('joint-card'), findsOneWidget);
    expect(find.text('This corner is odd'), findsOneWidget);
    expect(h.viewport.dots[1].chosen, isTrue);
    expect(lit(h), {'b', 'c'});
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await h.settle();
    expect(FabricationState(server.frames.frames.values.single).joints.single.kind, 'through');
    expect(_key('joint-card'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await h.settle();
    expect(_key('joint-card'), findsNothing);
    expect(_key('fabrication-panel'), findsOneWidget, reason: 'the frame stays open');
    expect(lit(h), {'a', 'b', 'c'});
    h.viewport.onDotTap!(h.viewport.dots[0].id);
    await h.settle();
    h.viewport.onClearSelection!();
    await h.settle();
    expect(_key('joint-card'), findsNothing);
    await press(h, 'fabrication-undo');
    expect(FabricationState(server.frames.frames.values.single).joints, isEmpty);
    await press(h, 'fabrication-done');
    expect(h.viewport.dots, isEmpty);
  });

  testWidgets('a tap on a member is about it, a box over members about all of them, Ctrl adds and takes away', (tester) async {
    final h = await begin(tester);
    await h.tapInView('s1', 'a');
    await h.tapInView('s1', 'b');
    await h.tapInView('s1', 'a');
    expect(tester.widget<Text>(_key('frame-card-title')).data, 'Member');
    expect(lit(h), {'a'});
    await h.tapInView('s1', 'b');
    expect(lit(h), {'b'});
    expect(h.viewport.previewChosenBodyIds, {'frame-1#${id('b')}'});
    h.viewport.onSelectClick!(SelectClick.toggle);
    await h.tapInView('s1', 'a');
    expect(lit(h), {'a', 'b'});
    await h.tapInView('s1', 'b');
    expect(lit(h), {'a'});
    h.viewport.onSelectClick!(SelectClick.touch);
    h.viewport.onBoxSelect!([line('a'), line('b')]);
    await h.settle();
    expect(tester.widget<Text>(_key('frame-card-title')).data, '2 members');
    await press(h, 'member-turn-left');
    final state = FabricationState(server.frames.frames.values.single);
    expect([state.choiceOf(id('a')).turn, state.choiceOf(id('b')).turn], [90, 90]);
    // A line that is none yet is added, as before.
    await h.tapInView('s1', 'c');
    expect(stored(), ['a', 'b', 'c']);
    expect(_key('member-card'), findsNothing);
    expect(h.viewport.previewChosenBodyIds, isEmpty);
    await press(h, 'fabrication-done');
  });

  testWidgets('a lone member is placed and turned from the panel; with more, all of them', (tester) async {
    final h = await begin(tester);
    OutlinedButton place() => tester.widget<OutlinedButton>(_key('fabrication-place'));
    expect(place().onPressed, isNull, reason: 'nothing to place yet');
    await h.tapInView('s1', 'a');
    await press(h, 'fabrication-place');
    expect(tester.widget<Text>(_key('frame-card-title')).data, 'Member');
    expect(_key('member-place'), findsOneWidget);
    await press(h, 'member-turn-left');
    expect(FabricationState(server.frames.frames.values.single).choiceOf(id('a')).turn, 90);
    await h.tapInView('s1', 'b');
    await press(h, 'fabrication-place');
    expect(tester.widget<Text>(_key('frame-card-title')).data, '2 members');
    await press(h, 'frame-card-close');
    await press(h, 'fabrication-done');
  });

  testWidgets('from the menu of a member in the tree', (tester) async {
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    await press(h, 'fabrication-done');
    await h.showTree();
    Finder row(String text) => find.descendant(of: find.byType(AssemblyTreeView), matching: find.textContaining(text));
    await tester.tap(row('Bodies'));
    await h.settle();
    await tester.tap(row('Fabrication 1').first);
    await h.settle();
    await tester.tap(row('SHS 50x50x3 (2)'));
    await h.settle();
    await press(h, 'tree-bar-more');
    await tester.tap(find.text('Change Member'));
    await h.until(() => _key('member-card').evaluate().isNotEmpty);
    expect(lit(h), {'b'});
    await press(h, 'frame-card-close');
    await press(h, 'fabrication-cancel');
  });

  testWidgets('from what is offered with members selected', (tester) async {
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    await press(h, 'fabrication-done');
    await h.pick(SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'frame-1#${id('b')}', id: 1));
    expect(_key('selection-feature-Change Member'), findsOneWidget);
    await h.pick(SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: 'frame-1#${id('c')}', id: 1));
    await press(h, 'selection-feature-Change Members');
    await h.until(() => _key('member-card').evaluate().isNotEmpty);
    expect(lit(h), {'b', 'c'});
    await press(h, 'frame-card-close');
    await press(h, 'fabrication-cancel');
  });

  testWidgets('the cut list in the tool: rows light up members and the other way round, and it follows a change', (tester) async {
    server.apiFeatures = ['sketch_3d', 'fabrications', 'cut_list'];
    final h = await begin(tester);
    expect(tester.widget<IconButton>(_key('fabrication-cut-list')).onPressed, isNull, reason: 'nothing to cut yet');
    await h.tapInView('s1', 'a');
    await h.tapInView('s1', 'b');
    await press(h, 'fabrication-cut-list');
    await h.until(() => _key('cut-item-1').evaluate().isNotEmpty);
    expect(h.viewport.dots, isEmpty);
    await h.tapInView('s1', 'c');
    expect(stored(), ['a', 'b'], reason: 'a tap adds nothing while the list is read');
    await h.tapInView('s1', 'b');
    expect(tester.widget<Material>(find.ancestor(of: _key('cut-item-1'), matching: find.byType(Material)).first).color, isNot(Colors.transparent));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await h.settle();
    expect(find.text('1 × SHS 50x50x3'), findsOneWidget);
    await press(h, 'frame-card-close');
    await press(h, 'fabrication-done');
  });

  testWidgets('the cut list of the part, from the Start menu', (tester) async {
    server.apiFeatures = ['sketch_3d', 'fabrications', 'cut_list'];
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    await press(h, 'fabrication-done');
    await h.start();
    await press(h, 'ribbon-tab-evaluate');
    await press(h, 'start-tile-Cut list');
    await h.until(() => _key('cut-item-1').evaluate().isNotEmpty);
    expect(_key('start-fab'), findsNothing, reason: 'as with any panel');
    await tester.tap(_key('cut-item-1'));
    await h.settle();
    expect({for (final e in h.viewport.selectedEntities) (e.kind, e.bodyId)},
        {for (final l in ['a', 'b', 'c']) (SelectionEntityKind.body, 'frame-1#${id(l)}')});
    h.viewport.onClearSelection!();
    await h.settle();
    expect(h.viewport.selectedEntities, isEmpty);
    await h.pick(SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'frame-1#${id('b')}', id: 1));
    expect(h.viewport.selectedEntities, hasLength(3));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await h.settle();
    expect(_key('cut-list-panel'), findsNothing);
    expect(h.viewport.selectedEntities, isEmpty);
    expect(_key('start-fab'), findsOneWidget);
  });

  testWidgets('another tool takes the place of the cut list, with its own taps', (tester) async {
    server.apiFeatures = ['sketch_3d', 'fabrications', 'cut_list'];
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    await press(h, 'fabrication-done');
    final usual = h.viewport.selectionFilter;
    Future<void> evaluate(String tile) async {
      await h.start();
      await press(h, 'ribbon-tab-evaluate');
      await press(h, 'start-tile-$tile');
    }

    await evaluate('Cut list');
    await h.until(() => _key('cut-item-1').evaluate().isNotEmpty);
    expect(h.viewport.selectionFilter, isNot(usual));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await h.settle();
    expect(h.viewport.selectionFilter, usual);
    await evaluate('Measure');
    final measuring = h.viewport.selectionFilter;
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await h.settle();
    // On a wide screen the ribbon stays in reach while the list is open.
    await evaluate('Cut list');
    await h.until(() => _key('cut-item-1').evaluate().isNotEmpty);
    await h.onDesktop();
    if (_key('ribbon-Measure').evaluate().isEmpty) await press(h, 'ribbon-tab-evaluate');
    await press(h, 'ribbon-Measure');
    expect(_key('cut-list-panel'), findsNothing);
    expect(h.viewport.selectionFilter, measuring);
    final face = SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'frame-1#${id('b')}', id: 1);
    await h.pick(face);
    expect(h.viewport.selectedEntities, {face});
  });

  testWidgets('the gap of the whole frame', (tester) async {
    withCorners();
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    await press(h, 'fabrication-gap');
    await tester.enterText(find.descendant(of: _key('fabrication-gap-box'), matching: find.byType(TextField)), '1.5');
    await press(h, 'fabrication-gap-ok');
    expect(FabricationState(server.frames.frames.values.single).gap, 1.5);
    expect(find.text('Gap 1.5'), findsOneWidget);
    await press(h, 'fabrication-done');
  });

  testWidgets('Select Other takes its first tap back: the line, or the card', (tester) async {
    final h = await begin(tester);
    await h.tapInView('s1', 'a');
    h.viewport.onSelectOtherRequested!(const [], Offset.zero, undoToggle: line('a'));
    await h.settle();
    expect(lit(h), isEmpty);
    expect(tester.widget<IconButton>(_key('fabrication-undo')).onPressed, isNull);
    await h.tapInView('s1', 'b'); // Only closes the list of others.
    await h.tapInView('s1', 'b');
    await h.tapInView('s1', 'c');
    await h.tapInView('s1', 'b');
    await h.tapInView('s1', 'c');
    h.viewport.onSelectOtherRequested!(const [], Offset.zero, undoToggle: line('c'));
    await h.settle();
    expect(lit(h), {'b'});
    expect(stored(), ['b', 'c']);
    await press(h, 'frame-card-close');
    await h.tapInView('s1', 'c'); // Closes the list of others.
    await press(h, 'fabrication-undo');
    expect(stored(), ['b']);
    await h.tapInView('s1', 'c');
    h.viewport.onSelectOtherRequested!(const [], Offset.zero, undoToggle: line('c'));
    await h.settle();
    expect(stored(), ['b']);
    expect(server.frames.frames.values.single['members'], isNot(contains(memberIdOf('s1/c'))));
    await press(h, 'fabrication-done');
  });

  testWidgets('a part is unsaved while the server lacks what was asked for', (tester) async {
    final h = await begin(tester);
    bool unsaved() => tester.widget<PartToolbar>(find.byType(PartToolbar, skipOffstage: false)).hasUnsavedChanges;
    expect(unsaved(), isFalse);
    server.frames.before = (call) async => http.Response('gone', 502);
    await h.tapInView('s1', 'a');
    expect(server.frames.frames, isEmpty);
    expect(unsaved(), isTrue);
    await press(h, 'fabrication-cancel');
    expect(unsaved(), isFalse);
  });

  testWidgets('the gap that is in the box is the one that is taken', (tester) async {
    final h = await begin(tester);
    await press(h, 'fabrication-whole-sketch');
    final box = find.descendant(of: _key('fabrication-gap-box'), matching: find.byType(TextField));
    for (final (typed, gap) in [(['2'], 2.0), (['', '2'], 2.0), (['5', '2'], 2.0), (['5', ''], 0.0)]) {
      await press(h, 'fabrication-gap');
      for (final t in typed) {
        await tester.enterText(box, t);
        await tester.pump();
      }
      await press(h, 'fabrication-gap-ok');
      expect(FabricationState(server.frames.frames.values.single).gap, gap, reason: '$typed');
    }
    await press(h, 'fabrication-done');
  });

  // --- Sections of the user's own (brief F) ---

  /// The menu of a closed 2D sketch in the tree.
  Future<PartHand> sketchMenu(WidgetTester tester) async {
    server.others.add({'type': 'sketch', 'id': 'sk1', 'sketch_id': 'k1', 'locked': false, 'produces': 'none'});
    final h = await open(tester);
    await h.showTree();
    await tester.tap(find.descendant(of: find.byType(AssemblyTreeView), matching: find.text('Sketch 1')));
    await h.settle();
    await press(h, 'tree-bar-more');
    return h;
  }

  testWidgets('use as a section: the closed sketch is shown, named and kept, and the part is not changed', (tester) async {
    server.apiFeatures = ['sketch_3d', 'fabrications', 'sections.own'];
    final h = await sketchMenu(tester);
    await tester.ensureVisible(find.text('Use as a section'));
    await h.settle();
    await tester.tap(find.text('Use as a section'));
    await h.until(() => _key('keep-sizes').evaluate().isNotEmpty);
    expect(server.frames.drawn.single.$2, {'part_id': 'part-1', 'sketch_feature_id': 'sk1'});
    expect(tester.widget<Text>(_key('keep-sizes')).data, contains('Overall 30 wide, 20 high'));
    expect(_key('keep-checked'), findsNothing, reason: 'no AI drew it');
    await tester.enterText(_key('keep-name'), 'Cover strip');
    await h.settle();
    await press(h, 'keep-yes');
    expect(find.text('"Cover strip" is kept in My sections'), findsOneWidget);
    final kept = OwnSectionStore.all.single;
    expect([kept.name, kept.material!.name, kept.aiUnchecked], ['Cover strip', 'S235JRH Steel', false]);
    expect(server.writes.where((w) => !w.contains('/document/sections/') && !w.endsWith('/document/new')), everyElement(endsWith('/document/parts')));
    // And a fabrication takes it like any other: a copy, with its outline.
    await h.start();
    await press(h, 'ribbon-tab-features');
    await tester.ensureVisible(_key('start-tile-Fabrication'));
    await h.settle();
    await press(h, 'start-tile-Fabrication');
    await h.until(() => _key('section-own-${kept.id}').evaluate().isNotEmpty);
    await press(h, 'section-own-${kept.id}');
    await h.until(() => _key('section-drawing').evaluate().isNotEmpty);
    await press(h, 'section-use');
    await h.tapInView('s1', 'a');
    final section = FabricationState(server.frames.frames.values.single).sections.single.choice.section;
    expect([section.source, section.name, section.family], ['own', 'Cover strip', 'My sections']);
    expect(section.outline, kept.outline);
  });

  testWidgets('a sketch the server can not make a section of says why', (tester) async {
    server.apiFeatures = ['sketch_3d', 'fabrications', 'sections.own'];
    server.frames.noSection = 'The sketch has several separate shapes. A section is one shape, with holes in it or none.';
    final h = await sketchMenu(tester);
    await tester.ensureVisible(find.text('Use as a section'));
    await h.settle();
    await tester.tap(find.text('Use as a section'));
    await h.until(() => find.text(server.frames.noSection!).evaluate().isNotEmpty);
    expect(_key('keep-yes'), findsNothing);
    expect(OwnSectionStore.all, isEmpty);
  });

  testWidgets('an open sketch can not be used as a section, and an old server is not offered it', (tester) async {
    server.apiFeatures = ['sketch_3d', 'fabrications', 'sections.own'];
    server.profile = {'status': 'open', 'detail': 'open'};
    final h = await sketchMenu(tester);
    await tester.ensureVisible(find.text('Use as a section'));
    await h.settle();
    await tester.tap(find.text('Use as a section'), warnIfMissed: false);
    await h.settle();
    expect(server.frames.drawn, isEmpty);
    expect(find.text('Use as a section'), findsOneWidget, reason: 'the menu is still there');
  });

  testWidgets('an old server: a sketch has no "Use as a section"', (tester) async {
    await sketchMenu(tester);
    expect(find.text('Sketch Orientation'), findsOneWidget);
    expect(find.text('Use as a section'), findsNothing);
  });
}
