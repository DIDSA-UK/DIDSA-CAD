import 'dart:convert';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch/sketch_screen.dart' show SketchReferenceSource;
import 'package:didsa_cad_client/sketch3d/drawing.dart' show DrawTool;
import 'package:didsa_cad_client/sketch3d/part_shapes.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/view_fit.dart' show ViewFit;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import 'box_mesh.dart';
import 'fake_sketch_http.dart';
import 'hand.dart' show near, y;
import 'screen_hand.dart';

/// Drawing on, from and to a box, with a finger on a phone and with a mouse and keys on a desktop.
void main() {
  late FakeSketchHttp server;
  late SketchReferenceSource source;
  final box = boxMesh(Vector3(100, 0, 0), Vector3(400, 200, 100)), corner = Vector3(400, 200, 100);
  var n = 0;

  /// Its point p was on a corner that is gone.
  final lost = Sketch3DState(
    points: [Sketch3DPoint('p', Vector3(150, 300, 160)), Sketch3DPoint('q', Vector3(330, 380, 40))],
    lines: const [Sketch3DLine('l', 'p', 'q')],
    relations: [Sketch3DRelation.fromJson({'id': 'gone', 'kind': 'follow', 'points': ['p'], 'part': {'vertex': shapeRef('vertex', 70)}})],
  );

  setUpAll(findThereIsNoGpu);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    source = SketchReferenceSource(bodies: [box]);
    server = FakeSketchHttp()
      ..parts = {...partsOfBox(box), jsonEncode(shapeRef('vertex', 70)): [Vector3(150, 300, 160)], '{"plane_feature_id":"f7"}': [Vector3(250, 230, 50), y]};
  });
  tearDown(() => expect(server.broken, isNull));

  /// [state] on the box, drawn on by finger and by mouse. [pick] taps or clicks right on a place.
  void both(String name, Sketch3DState? state, Future<void> Function(ScreenHand h, Future<void> Function(Vector3) pick, bool mouse) body, {bool plane = false, bool bodies = true}) {
    for (final mouse in [false, true]) {
      testWidgets('$name, by ${mouse ? 'mouse and keys' : 'touch'}', (tester) async {
        final h = ScreenHand(tester), api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
        server.add(state);
        if (identical(state, lost)) server.warnings = [{'type': 'lost_reference', 'id': 'gone'}];
        await h.open(api, 'p1', await api.get('p1', 's1'),
            size: mouse ? deskSize : phoneSize, newId: () => 'n${n++}', source: bodies ? source : null, planes: () => [if (plane) PartPlane.fromFeature('f7', [250, 230, 50], [0, 1, 0])]);
        // All of the box, and room round it.
        h.session.onFit!(ViewFit(Vector3(250, 150, 80), mouse ? 0.8 : 1.3));
        await h.settle();
        await body(h, (p) async {
          if (!mouse) return h.tapOn(p);
          await h.mouseTo(p);
          await h.click();
        }, mouse);
        expect(tester.takeException(), isNull);
        if (h.left == null) expect(h.session.notice, isEmpty);
      });
    }
  }

  Sketch3DState there() => server.sketches['s1']!.state;

  /// Puts the cursor on [p], and taps or clicks.
  Future<void> go(ScreenHand h, Vector3 p, bool mouse) async {
    if (mouse) {
      await h.mouseTo(p);
      return h.click();
    }
    // A swipe to where the cursor is would be a tap.
    if ((h.cursor - h.at(p)).distance > 1) await h.swipeTo(p);
    await h.tap();
  }

  both('from a corner, up, and over to an edge', null, (h, pick, mouse) async {
    expect(h.drawing.isDrawing, isFalse, reason: 'on a part a run does not start at the origin by itself');
    mouse ? await h.mouseTo(corner) : await h.swipeTo(corner);
    expect(h.says, contains('start at a corner of the part'));
    await go(h, corner, mouse);
    mouse ? await h.mouseTo(corner + y * 130) : await h.towards(y, 130);
    mouse ? await h.typeKeys('150') : await h.type('150');
    mouse ? await h.strike(LogicalKeyboardKey.enter) : await h.press('line');
    await h.answered();
    final place = Vector3(180, 200, 100);
    mouse ? await h.mouseTo(place) : await h.swipeTo(place);
    expect(h.says, contains('from the end of an edge'));
    expect(h.keeps, 'Will keep: on that edge');
    await go(h, place, mouse);
    await h.answered();
    expect(there().relations.map((r) => r.kind), ['follow', 'same', 'on_edge']);
    expect(there().relations.first.part!.vertex!.index, 7);
    expect(there().placeOf(there().lines[0].b), near(corner + y * 150));
    final at = there().placeOf(there().lines[1].b)!;
    expect((at.y, at.z), (200, 100));
  });

  final beside = Sketch3DState(
    points: [Sketch3DPoint('p', Vector3(250, 300, 50)), Sketch3DPoint('q', Vector3(250, 380, 50)), Sketch3DPoint('r', Vector3(0, 100, 50))],
    lines: const [Sketch3DLine('l', 'p', 'q'), Sketch3DLine('m', 'q', 'r')],
  );
  both('along an axis into a face', beside, (h, pick, mouse) async {
    // The side that can not be seen.
    await go(h, Vector3(0, 100, 50), mouse);
    mouse ? await h.mouseTo(Vector3(98, 100, 50)) : await h.swipeTo(Vector3(98, 100, 50));
    expect(h.says, contains('line along X'));
    expect(h.keeps, isNot(contains('face')));
    await h.press('done');
    await go(h, Vector3(250, 300, 50), mouse);
    final top = Vector3(250, 200, 50);
    mouse ? await h.mouseTo(top) : await h.swipeTo(top);
    expect(h.says, contains('meets a flat face'));
    expect(h.keeps, contains('on that face'));
    await go(h, top, mouse);
    await h.answered();
    expect(there().placeOf(there().lines.last.b), near(top));
    expect(there().relations.where((r) => r.kind == 'in_plane').single.part!.plane!.faceRef!.index, 3);
  });

  both('a box frame from a corner of the part, and Pull while a plane is picked', null, (h, pick, mouse) async {
    expect(h.session.canStart(DrawTool.box), isFalse, reason: 'there is no start yet');
    await go(h, corner, mouse);
    expect(h.session.canStart(DrawTool.box), isTrue);
    await h.press('tool-box');
    for (final d in ['120', '60', '75']) {
      mouse ? await h.typeKeys(d) : await h.type(d);
      mouse ? await h.strike(LogicalKeyboardKey.enter) : await h.press('tool-do');
    }
    await h.answered();
    expect(there().lines, hasLength(12));
    expect(there().relations.first.part!.vertex!.index, 7);
    expect(there().places.map((p) => p.value), contains(near(corner + Vector3(120, 75, -60))));
    await h.press('plane');
    await h.press('plane-pick');
    expect(h.session.pickingPlane, isTrue);
    h.session.startTool(DrawTool.pull);
    await h.settle();
    expect((h.session.pickingPlane, h.session.tool), (false, DrawTool.pull));
    await h.press('tool-cancel');
  });

  both('a tool lets go of what of the part is selected', beside, (h, pick, mouse) async {
    await h.press('mode-select');
    await pick(Vector3(250, 340, 50));
    await pick(corner);
    expect(h.session.toPart, isNotNull);
    expect(h.drawing.selection, {'l'});
    await h.press('tool-mirror');
    expect(h.session.toPart, isNull);
    await h.press('tool-cancel');
    expect(h.drawing.selection, {'l'});
  });

  both('on a face that was picked to draw on', null, (h, pick, mouse) async {
    await h.press('plane');
    await h.press('plane-pick');
    expect(h.says, contains('a flat face or a plane to draw on'));
    // Nothing is there.
    await pick(Vector3(60, 100, 190));
    expect(h.says, startsWith('Nothing there'));
    expect(h.session.pickingPlane, isTrue);
    final on = Vector3(200, 60, 100);
    await pick(on);
    expect(h.session.pickingPlane, isFalse);
    expect(h.drawing.plane!.ref!.faceRef!.index, 5);
    expect(h.drawing.plane!.at, near(Vector3(100, 0, 100)), reason: 'numbers go from its nearest corner');
    expect(find.text('Face'), findsOneWidget);
    // A line on it, by eye.
    await go(h, Vector3(230, 70, 100), mouse);
    await go(h, Vector3(300, 130, 100), mouse);
    await h.answered();
    expect(there().relations.where((r) => r.kind == 'in_plane' && r.part!.plane!.faceRef!.index == 5), hasLength(2));
    for (final p in there().points) {
      expect(p.at.z, closeTo(100, 1e-6));
    }
    // Tab goes on to the three planes.
    if (mouse) {
      await h.strike(LogicalKeyboardKey.tab);
      expect(h.drawing.plane!.ref, isNull);
      expect(find.text('Pick'), findsOneWidget);
    }
  });

  both('on a plane feature', null, (h, pick, mouse) async {
    await h.press('plane');
    await h.press('plane-pick');
    expect(h.session.planesShown, hasLength(1));
    await pick(Vector3(260, 230, 60));
    expect(h.drawing.plane!.ref!.planeFeatureId, 'f7');
    expect(h.session.planesShown, isEmpty);
    await go(h, Vector3(200, 230, 10), mouse);
    await h.answered();
    expect(there().points.single.at.y, closeTo(230, 1e-6));
    expect(there().relations.firstWhere((r) => r.kind == 'in_plane').part!.plane!.planeFeatureId, 'f7');
  }, plane: true);

  /// A line in the air, from p to q.
  Sketch3DState loose() => Sketch3DState(
        points: [Sketch3DPoint('p', Vector3(150, 300, 160)), Sketch3DPoint('q', Vector3(330, 380, 40))],
        lines: const [Sketch3DLine('l', 'p', 'q')],
      );

  both('a point is put on what is tapped of the part', loose(), (h, pick, mouse) async {
    await h.press('mode-select');
    await pick(corner);
    expect(h.session.toPart, isNull, reason: 'nothing of the sketch is selected');
    final p = Vector3(150, 300, 160);
    await pick(p);
    // A corner, an edge, and a face: each takes the place of the last.
    await pick(corner);
    expect(h.says, 'With a corner of the part');
    expect(await h.words('add-'), ['On a corner of the part']);
    await pick(Vector3(320, 200, 100));
    expect(await h.words('add-'), ['On an edge of the part']);
    await pick(Vector3(250, 100, 100));
    expect(h.says, 'With a flat face');
    expect(await h.words('add-'), ['Distance to the part', 'On a plane of the part']);
    mouse ? await h.typeKeys('40') : await h.type('40');
    mouse ? await h.strike(LogicalKeyboardKey.enter) : await h.press('size-set');
    await h.answered();
    expect(there().sizes.single.toJson(), containsPair('value', 40));
    expect(there().placeOf('p')!.z, closeTo(140, 1e-3));
    expect(h.session.toPart, isNull);
    // What was selected of the part goes with what was selected of the sketch.
    await pick(corner);
    expect(h.session.toPart, isNotNull);
    await h.press('select-none');
    expect(h.session.toPart, isNull);
  });

  both('a line and a face', loose(), (h, pick, mouse) async {
    await h.press('mode-select');
    await pick(Vector3(240, 340, 100));
    expect(h.drawing.selection, {'l'});
    await pick(corner);
    expect(h.says, 'With a corner of the part: nothing to add');
    await pick(Vector3(250, 100, 100));
    expect(await h.words('add-'), ['On a plane of the part', 'Parallel to a plane of the part', 'Square to a plane of the part']);
    await h.choose('Parallel to a plane of the part');
    await h.answered();
    expect(there().placeOf('p')!.z, closeTo(there().placeOf('q')!.z, 1e-3));
    expect(there().relations.single.kind, 'beside');
  });

  both('what it followed is gone, and is put on something else', lost, (h, pick, mouse) async {
    await h.press('mode-select');
    expect(h.session.blamed, {'gone'});
    await h.choose('On a corner of the part');
    expect(h.says, startsWith('What this follows of the part is gone'));
    await pick(corner);
    expect(await h.words('add-'), ['On a corner of the part']);
    server.warnings = [];
    await h.tester.tap(find.byWidgetPredicate((w) => '${w.key}'.contains('sketch3d-add-follow')));
    await h.settle();
    await h.answered();
    expect(there().relations.single.part!.vertex!.index, 7);
    expect(there().placeOf('p'), near(corner));
    expect(h.session.blamed, isEmpty);
    await h.press('undo');
    await h.answered();
    expect(there().relations.single.id, 'gone');
  });
  both('a part that is hidden is not caught', null, (h, pick, mouse) async {
    await h.press('part');
    mouse ? await h.mouseTo(corner) : await h.swipeTo(corner);
    expect(h.says, isNot(contains('corner')));
    expect(h.session.canPickPlane, isFalse);
    await h.press('part');
    mouse ? await h.mouseTo(y * 90) : await h.swipeTo(y * 90);
    mouse ? await h.mouseTo(corner) : await h.swipeTo(corner);
    expect(h.says, contains('corner'));
    source.update(bodies: const <BodyMeshDto>[], otherSketchGeometries: const {});
    await h.settle();
    expect(h.says, isNot(contains('corner')));
  });

  both('left while a face is being picked', null, (h, pick, mouse) async {
    await go(h, corner, mouse);
    await h.answered();
    expect(there().points, hasLength(1));
    await h.press('plane');
    await h.press('plane-pick');
    await h.press('close');
    await h.isLeft();
    expect(there().points, isEmpty, reason: 'a point nothing came of is not kept');
  });

  both('a plane feature, and no body yet', null, (h, pick, mouse) async {
    await h.press('plane');
    await h.press('plane-pick');
    await pick(Vector3(260, 230, 60));
    expect(h.drawing.plane!.at!.y, 230);
    expect(h.drawing.isDrawing, isFalse);
    await go(h, Vector3(290, 230, 90), mouse);
    await h.answered();
    expect(there().relations.single.part!.plane!.planeFeatureId, 'f7');
  }, plane: true, bodies: false);

  both('the view stays on the part', null, (h, pick, mouse) async {
    double size() => h.session.view!.mmPerPixel;
    // Far from the origin, which is out of sight.
    h.session.onFit!(ViewFit(corner, 0.5));
    await h.settle();
    final was = size();
    await go(h, corner, mouse);
    await h.answered();
    expect(size(), closeTo(was, 1e-9));
    // A short line does not fill the view.
    await go(h, corner - Vector3(20, 0, 0), mouse);
    await h.answered();
    expect(there().lines, hasLength(1));
    expect(size(), closeTo(was, 1e-9));
    await h.press('fit');
    expect(size(), lessThan(was));
  });

  final far = Sketch3DState(
    points: loose().points,
    lines: loose().lines,
    sizes: [Sketch3DSize.fromJson({'id': 'gone', 'kind': 'to_plane', 'points': ['p'], 'value': 60, 'part': {'plane': {'face_ref': shapeRef('face', 5)}}})],
  );
  both('a distance takes the place of another, and 0 of it does not leave the old one', far, (h, pick, mouse) async {
    await h.press('mode-select');
    h.drawing.selection = {'gone'};
    await h.session.settled;
    await pick(Vector3(400, 100, 50));
    expect(h.session.sizesToAdd.single.value, 60);
    mouse ? await h.typeKeys('0') : await h.type('0');
    mouse ? await h.strike(LogicalKeyboardKey.enter) : await h.press('size-set');
    await h.answered();
    expect(there().sizes.single.id, 'gone');
    await h.press('instead');
    await h.answered();
    expect(there().sizes, isEmpty);
    expect(there().relations.single.kind, 'in_plane');
    expect(there().placeOf('p')!.x, closeTo(400, 1e-3));
    // The new one first: a point nothing holds would go with the old one.
    expect(server.steps.map((s) => s['op']).skip(server.steps.length - 2), ['add_relation', 'delete']);
  });

  both('a distance to a face that is open goes with the point', loose(), (h, pick, mouse) async {
    await h.press('mode-select');
    await pick(Vector3(150, 300, 160));
    await pick(Vector3(250, 100, 100));
    h.session.startSize(h.session.sizesToAdd.single);
    expect(h.session.sizing!.size.value, closeTo(60, 1e-6));
    h.drawing.replaced(Sketch3DState(points: [Sketch3DPoint('p', Vector3(150, 300, 185)), loose().points[1]], lines: loose().lines));
    h.session.set((_) {});
    expect(h.session.sizing!.size.value, closeTo(85, 1e-6));
  });

  both('a plane feature goes through where a walk has come', null, (h, pick, mouse) async {
    mouse ? await h.mouseTo(Vector3(90, 0, 0)) : await h.towards(Vector3(1, 0, 0), 90);
    mouse ? await h.typeKeys('100') : await h.type('100');
    await h.press('walk');
    expect(h.drawing.walked, hasLength(1));
    await h.press('plane');
    await h.press('plane-pick');
    await pick(Vector3(260, 230, 60));
    expect(h.drawing.walked, hasLength(1));
    expect(h.drawing.base, near(Vector3(100, 0, 0)));
  }, plane: true, bodies: false);

  both('an answer does not take a picked plane to the origin', null, (h, pick, mouse) async {
    await h.press('plane');
    await h.press('plane-pick');
    await pick(Vector3(260, 230, 60));
    h.drawing.replaced(Sketch3DState());
    expect(h.drawing.isDrawing, isFalse);
    expect(h.drawing.plane!.at!.y, 230);
  }, plane: true, bodies: false);

  both('one point: the part is shown, and digits do not lose the view', null, (h, pick, mouse) async {
    await go(h, corner, mouse);
    await h.answered();
    final was = h.session.view!.mmPerPixel;
    var part = 0;
    h.session.onFitPart = () => part++;
    await h.press('fit');
    expect(part, 1);
    mouse ? await h.mouseTo(corner + y * 60) : await h.towards(y, 60);
    mouse ? await h.typeKeys('50') : await h.type('50');
    await h.press('fit');
    expect((part, h.session.view!.mmPerPixel), (1, was));
  });
}
