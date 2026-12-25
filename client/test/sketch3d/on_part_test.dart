import 'dart:convert';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch/sketch_screen.dart' show SketchReferenceSource;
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
  void both(String name, Sketch3DState? state, Future<void> Function(ScreenHand h, Future<void> Function(Vector3) pick, bool mouse) body, {bool plane = false}) {
    for (final mouse in [false, true]) {
      testWidgets('$name, by ${mouse ? 'mouse and keys' : 'touch'}', (tester) async {
        final h = ScreenHand(tester), api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
        server.add(state);
        if (identical(state, lost)) server.warnings = [{'type': 'lost_reference', 'id': 'gone'}];
        await h.open(api, 'p1', await api.get('p1', 's1'),
            size: mouse ? deskSize : phoneSize, newId: () => 'n${n++}', source: source, planes: () => [if (plane) PartPlane.fromFeature('f7', [250, 230, 50], [0, 1, 0])]);
        await body(h, (p) async {
          if (!mouse) return h.tapOn(p);
          await h.mouseTo(p);
          await h.click();
        }, mouse);
        expect(tester.takeException(), isNull);
        expect(h.session.notice, isEmpty);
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

  both('on a face that was picked to draw on', null, (h, pick, mouse) async {
    // All of the box, and room round it.
    h.session.onFit!(ViewFit(Vector3(250, 100, 50), mouse ? 0.8 : 1.3));
    await h.settle();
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
    await go(h, Vector3(290, 230, 90), mouse);
    await h.answered();
    expect(there().points.single.at.y, closeTo(230, 1e-6));
    expect(there().relations.single.part!.plane!.planeFeatureId, 'f7');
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
}
