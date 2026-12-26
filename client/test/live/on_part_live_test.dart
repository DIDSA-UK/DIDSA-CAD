// Drawing on a part, on the real screen, against a REAL backend. Run as `sketch_3d_live_test.dart`; NOT run by CI.
import 'package:didsa_cad_client/api/document_api_client.dart' show BodyMeshDto;
import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch/sketch_screen.dart' show SketchReferenceSource;
import 'package:didsa_cad_client/sketch3d/part_shapes.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:didsa_cad_client/sketch3d/view_fit.dart' show ViewFit;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:vector_math/vector_math_64.dart';

import '../sketch3d/hand.dart' show near, z;
import '../sketch3d/screen_hand.dart';
import 'live_part.dart';

void main() {
  setUpAll(findThereIsNoGpu);

  for (final mouse in [false, true]) {
    /// [body] on a new part. It gets `later`, which is `tester.runAsync` that waits for the real server.
    void onPart(String name, Future<void> Function(_Work w) body) => testWidgets('$name, by ${mouse ? 'mouse' : 'touch'}', (tester) async {
          final w = _Work(tester, mouse);
          await w.later(LivePart.configure);
          await w.later(w.part.start);
          await body(w);
          expect(w.h.session.notice, isEmpty);
          w.api.close();
        }, skip: liveServer == null);

    onPart('a line from a corner stays on it when the box is made taller', (w) async {
      final outline = await w.later(() => w.part.outline(const [(0, 0), (300, 0), (300, 200), (0, 200)]));
      final box = await w.later(() => w.part.extrude(outline.feature, 100));
      await w.open(middle: Vector3(200, 100, 150), mmPerPixel: 1.6);
      final corner = Vector3(300, 200, 100);
      await w.go(corner);
      await w.h.towards(z, 60);
      await w.h.type('300');
      await w.h.press('line');
      await w.h.answered();
      var s = w.shown;
      expect(s.placeOf(s.lines.single.a), near(corner));
      expect(s.placeOf(s.lines.single.b), near(corner + z * 300));

      await w.later(() => w.part.call('PATCH', '/document/parts/${w.part.id}/extrude-features/$box', {'end_distance': 170}));
      final got = await w.there();
      s = got.state;
      expect(got.solved, isTrue);
      expect(got.warnings, isEmpty);
      expect(s.placeOf(s.lines.single.a), near(Vector3(300, 200, 170)));
      expect(s.placeOf(s.lines.single.b), near(Vector3(300, 200, 470)));
    });

    onPart('a line from the middle of an edge after a corner where three rounded edges meet', (w) async {
      final outline = await w.later(() => w.part.outline(const [(0, 0), (300, 0), (300, 200), (0, 200)]));
      final box = await w.later(() => w.part.extrude(outline.feature, 100));
      final corner = Vector3(300, 200, 100);
      await w.later(() async {
        final body = (await w.part.bodies()).single;
        final at = [
          for (final e in PartShapes([body]).edges)
            if (e.a.distanceTo(corner) < 1e-6 || e.b.distanceTo(corner) < 1e-6) e.ref.toJson(),
        ];
        expect(at, hasLength(3));
        await w.part.post('fillet-features', {'edge_refs': at, 'radius': 20});
      });
      await w.open(middle: Vector3(200, 100, 150), mmPerPixel: 1.6);
      // Where the round along the top goes over into the side: the last edge of all, and its number in the mesh is one too low.
      final middle = Vector3(140, 200, 80);
      await w.go(middle);
      await w.h.towards(z, 60);
      await w.h.type('300');
      await w.h.press('line');
      await w.h.answered();
      expect(w.shown.placeOf(w.shown.lines.single.a), near(middle));
      final follows = w.shown.relations.singleWhere((r) => r.part != null).part!;
      expect(follows.edgeMiddle, isNotNull);

      // It is that edge at the server too: it goes along when the box is made taller.
      await w.later(() => w.part.call('PATCH', '/document/parts/${w.part.id}/extrude-features/$box', {'end_distance': 170}));
      final got = await w.there();
      expect(got.warnings, isEmpty);
      expect(got.state.placeOf(got.state.lines.single.a), near(middle + z * 70));
    });

    onPart('a line on a sloping face', (w) async {
      // The side from (300, 0) to (200, 200) slopes.
      final outline = await w.later(() => w.part.outline(const [(0, 0), (300, 0), (200, 200), (0, 200)]));
      await w.later(() => w.part.extrude(outline.feature, 100));
      final a = Vector3(300, 0, 0), out = Vector3(2, 1, 0).normalized();
      Vector3 on(double share, double z) => Vector3(300 - 100 * share, 200 * share, z);
      await w.open(middle: Vector3(200, 100, 50), mmPerPixel: 0.9);
      await w.h.press('plane');
      await w.h.press('plane-pick');
      await w.pick(on(0.5, 50));
      expect(w.h.drawing.plane!.ref!.faceRef, isNotNull);
      expect(w.h.drawing.plane!.normal.dot(out).abs(), closeTo(1, 1e-9));
      await w.go(on(0.3, 30));
      await w.go(on(0.7, 72));
      await w.h.answered();
      final got = await w.there(), s = got.state;
      expect(got.solved, isTrue);
      expect(s.lines, hasLength(1));
      expect(s.relations.where((r) => r.kind == 'in_plane'), hasLength(2));
      for (final p in s.points) {
        expect((p.at - a).dot(out), closeTo(0, 1e-6));
      }
    });

    onPart('what was followed goes, and it is put on something else', (w) async {
      final outline = await w.later(() => w.part.outline(const [(0, 0), (300, 0), (300, 200), (0, 200)], circle: (150, 100), radius: 40));
      await w.later(() => w.part.extrude(outline.feature, 100));
      await w.open(middle: Vector3(150, 100, 100), mmPerPixel: 1.1);
      final centre = Vector3(150, 100, 100);
      await w.go(centre);
      await w.h.towards(z, 60);
      await w.h.type('150');
      await w.h.press('line');
      await w.h.answered();
      expect(w.shown.placeOf(w.shown.lines.single.a), near(centre));
      final kept = w.shown.relations.firstWhere((r) => r.part != null);
      await w.close();

      // The hole is filled.
      await w.later(() => w.part.call('DELETE', '/sketch/sketches/${outline.sketch}/circles/${outline.circle}'));
      final lost = await w.there();
      expect(lost.warnings.map((x) => (x.type, x.id)), [('lost_reference', kept.id)]);
      expect(lost.state.placeOf(lost.state.lines.single.a), near(centre), reason: 'it stays where it was');

      await w.open(middle: Vector3(200, 100, 150), mmPerPixel: 1.3);
      expect(w.h.session.blamed, {kept.id});
      await w.h.press('mode-select');
      await w.h.choose('On the centre of a round edge');
      // Select showed all of the sketch, which is not all of the box.
      await w.look(Vector3(200, 100, 150), 1.3);
      final corner = Vector3(300, 200, 100);
      await w.pick(corner);
      await w.h.tester.tap(find.byWidgetPredicate((k) => '${k.key}'.contains('sketch3d-add-follow')));
      await w.h.settle();
      await w.h.answered();
      final got = await w.there();
      expect(got.warnings, isEmpty);
      expect(got.state.placeOf(got.state.lines.single.a), near(corner));
      expect(got.state.placeOf(got.state.lines.single.b), near(corner + z * 150));
    });

    onPart('one relation or distance takes the place of another', (w) async {
      final outline = await w.later(() => w.part.outline(const [(0, 0), (300, 0), (300, 200), (0, 200)]));
      await w.later(() => w.part.extrude(outline.feature, 100));
      final low = Vector3(300, 0, 100), high = Vector3(300, 200, 100), onTop = Vector3(150, 100, 100), front = Vector3(300, 60, 40);
      // High up in the view: the bar of what is selected is at the bottom.
      final view = (middle: Vector3(200, -20, 100), mmPerPixel: 1.6);
      Future<void> select(String thing) async {
        w.h.drawing.selection = {thing};
        await w.look(view.middle, view.mmPerPixel);
      }

      Future<void> add(String kind) async {
        await w.h.tester.tap(find.byWidgetPredicate((k) => '${k.key}'.contains('sketch3d-add-$kind')));
        await w.h.settle();
        if (kind == 'to_plane') await w.h.press('size-set');
        await w.h.answered();
        expect(w.h.session.notice, isEmpty);
      }

      await w.open(middle: view.middle, mmPerPixel: view.mmPerPixel);
      // A point without a line, and a line's end: both on one corner, then on another.
      final made = await w.later(() => w.api.edit(w.part.id, w.sketch!, [
            addPoint('alone', Vector3(400, 60, 60)),
            addPoint('a', Vector3(200, 60, 180)),
            addPoint('b', Vector3(120, 150, 220)),
            addLine('l', 'a', 'b'),
          ]));
      expect(made.state.lines, hasLength(1));
      await w.close();
      await w.open(middle: view.middle, mmPerPixel: view.mmPerPixel);
      await w.h.press('mode-select');
      for (final point in ['alone', 'a']) {
        await select(point);
        await w.pick(low);
        await add('follow');
        expect(w.shown.placeOf(point), near(low));
        await select(w.shown.relations.firstWhere((r) => r.points.contains(point)).id);
        await w.pick(high);
        await add('follow');
        expect(w.shown.relations.where((r) => r.points.contains(point)), hasLength(1));
        expect(w.shown.placeOf(point), near(high), reason: point);
        for (var n = 0; n < 2; n++) {
          await w.h.press('undo');
          await w.h.answered();
        }
        expect(w.shown.relations, isEmpty);
      }
      await select('a');
      await w.pick(onTop);
      await add('to_plane');
      await select(w.shown.sizes.single.id);
      // Close by, or a finger is on a corner too.
      await w.look(front - Vector3(0, 40, 0), 0.6);
      await w.pick(front);
      await add('to_plane');
      expect(w.shown.sizes.single.value, closeTo(80, 1e-6), reason: 'the value goes along');
      final a = (await w.there()).state.placeOf('a')!;
      expect((a.x - 300).abs(), closeTo(80, 1e-6));
    });
  }
}

/// A part, and a 3D sketch on it that is drawn by hand.
class _Work {
  _Work(this.tester, this.mouse) : h = ScreenHand(tester);

  final WidgetTester tester;
  final bool mouse;
  final ScreenHand h;
  // Not before [LivePart.configure]: a test's own client answers nothing.
  late final http.Client _client = http.Client();
  late final LivePart part = LivePart(_client);
  late final Sketch3DApi api = Sketch3DApi(httpClient: _client);
  String? sketch;

  Sketch3DState get shown => h.drawing.state;

  Future<T> later<T>(Future<T> Function() ask) async {
    final got = await tester.runAsync(ask);
    expect(tester.takeException(), isNull);
    return got as T;
  }

  Future<Sketch3DAnswer> there() => later(() => api.get(part.id, sketch!));

  Future<void> open({required Vector3 middle, required double mmPerPixel}) async {
    final List<BodyMeshDto> bodies = await later(part.bodies);
    final opened = sketch == null ? await later(() => api.create(part.id)) : await there();
    sketch = opened.id;
    await h.open(api, part.id, opened, size: mouse ? deskSize : phoneSize, source: SketchReferenceSource(bodies: bodies));
    await look(middle, mmPerPixel);
  }

  Future<void> look(Vector3 middle, double mmPerPixel) async {
    h.session.onFit!(ViewFit(middle, mmPerPixel * (mouse ? 0.7 : 1)));
    await h.settle();
  }

  Future<void> close() async {
    await h.press('close');
    await h.isLeft();
  }

  Future<void> pick(Vector3 p) async {
    if (!mouse) return h.tapOn(p);
    await h.mouseTo(p);
    await h.click();
  }

  Future<void> go(Vector3 p) async {
    if (mouse) return pick(p);
    if ((h.cursor - h.at(p)).distance > 1) await h.swipeTo(p);
    await h.tap();
  }
}
