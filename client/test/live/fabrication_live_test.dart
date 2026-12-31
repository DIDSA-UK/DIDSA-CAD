// A table drawn in a 3D sketch and turned into a frame, on the real screens against a REAL backend.
//
//   cd backend && CAD_API_KEY=key python -m uvicorn app.main:app --port 8123
//   cd client && DIDSA_LIVE_URL=http://127.0.0.1:8123 DIDSA_LIVE_KEY=key flutter test test/live/fabrication_live_test.dart
//
// Skipped when DIDSA_LIVE_URL is not set; NOT run by CI.
import 'dart:convert';

import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math_64.dart';

import '../sketch3d/hand.dart' show x, y, z;
import '../sketch3d/part_hand.dart';
import '../sketch3d/screen_hand.dart';
import 'live_part.dart';

void main() {
  setUpAll(findThereIsNoGpu);

  testWidgets('a table becomes a frame of eight members, joined', (tester) async {
    await tester.runAsync(LivePart.configure);
    final client = http.Client();
    final part = LivePart(client);
    await tester.runAsync(part.start);
    final h = PartHand(tester);
    Future<void> press(String key) async {
      await tester.tap(find.byKey(ValueKey(key)));
      await h.settle();
    }

    await h.open(client, partId: part.id);
    await h.start();
    await tester.tap(h.tile);
    await h.settle();

    // One leg up and round the top, then the other legs down.
    final s = ScreenHand(tester);
    await s.ready();
    for (final (way, digits) in [(y, '700'), (x, '800'), (-z, '500'), (-x, '800')]) {
      await s.towards(way);
      await s.type(digits);
      await s.press('line');
    }
    await s.swipeTo(Vector3(0, 700, 0));
    await s.tap();
    await s.press('done');
    for (final corner in [Vector3(800, 700, 0), Vector3(800, 700, -500), Vector3(0, 700, -500)]) {
      await s.swipeTo(corner);
      await s.tap();
      await s.towards(-y);
      await s.type('700');
      await s.press('line');
      await s.press('done');
    }
    await s.answered();
    expect(s.session.drawing.state.lines, hasLength(8));
    await s.press('close');
    await h.until(() => h.viewport.sketchGeometries.values.any((g) => g.lineIds.length == 8));
    final sketch = h.viewport.sketchGeometries.keys.single;
    final lines = h.viewport.sketchGeometries.values.single.lineIds;

    await h.start();
    await press('ribbon-tab-features');
    await tester.ensureVisible(find.byKey(const ValueKey('start-tile-Fabrication')));
    await h.settle();
    await press('start-tile-Fabrication');
    await h.until(() => find.byKey(const ValueKey('section-use')).evaluate().isNotEmpty);
    await tester.enterText(find.byKey(const ValueKey('section-search')), '50x50x3');
    await h.settle();
    await press('section-size-shs_cold-SHS 50x50x3');
    await press('section-use');

    bool built(int n) => h.viewport.previewExtraBodies.length == n && find.byKey(const ValueKey('fabrication-working')).evaluate().isEmpty;
    await h.tapInView(sketch, lines[0]);
    await h.tapInView(sketch, lines[1]);
    await h.until(() => built(2));
    // In again as a whole, one leg out and back.
    await press('fabrication-whole-sketch');
    await h.until(() => built(8));
    await h.tapInView(sketch, lines.last);
    await h.until(() => built(7));
    await press('fabrication-undo');
    await h.until(() => built(8));
    expect(h.viewport.selectedEntities.where((e) => e.kind == SelectionEntityKind.sketchLine), hasLength(8));
    await press('fabrication-done');
    await h.until(() => h.viewport.bodies.length == 8 && find.byKey(const ValueKey('fabrication-panel')).evaluate().isEmpty);

    final frame = (await tester.runAsync(() async => [
          for (final f in await part.call('GET', '/document/parts/${part.id}/features') as List)
            if ((f as Map)['type'] == 'fabrication') FabricationAnswer(f as Map<String, dynamic>),
        ]))!
        .single;
    expect(frame.state.sources.single.isWholeSketch, isTrue);
    expect(frame.members, hasLength(8));
    expect(frame.warnings, isEmpty);
    expect((frame.json['joints'] as List), isNotEmpty);
    expect(h.viewport.bodies.map((b) => b.name), everyElement('SHS 50x50x3'));

    // Opened again and cancelled: nothing changed.
    await h.editRow('Fabrication 1');
    await h.until(() => built(8));
    await h.tapInView(sketch, lines[2]);
    await h.until(() => built(7));
    await press('fabrication-cancel');
    await h.until(() => h.viewport.bodies.length == 8);
    final after = (await tester.runAsync(() => part.call('GET', '/document/parts/${part.id}/fabrication-features/${frame.id}')))! as Map<String, dynamic>;
    expect(jsonEncode(FabricationAnswer(after).state.json), jsonEncode(frame.state.json));
    // What is in the preview while a tap is being worked on stays away from the part's own list.
    expect(h.viewport.previewExtraBodies, isEmpty);
    client.close();
  }, skip: liveServer == null);

  testWidgets('lines of a 2D sketch and an edge of a body', (tester) async {
    await tester.runAsync(LivePart.configure);
    final client = http.Client();
    final part = LivePart(client);
    late final ({String feature, String sketch, List<String> lines, String? circle}) base, frame;
    await tester.runAsync(() async {
      await part.start();
      base = await part.outline([(0, 0), (400, 0), (400, 300), (0, 300)]);
      await part.extrude(base.feature, 200);
      frame = await part.outline([(1000, 0), (1600, 0), (1600, 500)], circle: (1300, 100));
    });
    final h = PartHand(tester);
    Future<void> press(String key) async {
      await tester.tap(find.byKey(ValueKey(key)));
      await h.settle();
    }

    await h.open(client, partId: part.id);
    await h.until(() => h.viewport.bodies.length == 1 && h.viewport.sketchGeometries.containsKey(frame.feature));
    await h.start();
    await press('ribbon-tab-features');
    await tester.ensureVisible(find.byKey(const ValueKey('start-tile-Fabrication')));
    await h.settle();
    await press('start-tile-Fabrication');
    await h.until(() => find.byKey(const ValueKey('section-use')).evaluate().isNotEmpty);
    await press('section-use');

    Future<FabricationAnswer> stored() async => FabricationAnswer((await tester.runAsync(() async => [
          for (final f in await part.call('GET', '/document/parts/${part.id}/features') as List)
            if ((f as Map)['type'] == 'fabrication') f as Map<String, dynamic>,
        ]))!
        .single);
    bool built(int n) => h.viewport.previewExtraBodies.length == n && find.byKey(const ValueKey('fabrication-working')).evaluate().isEmpty;
    final body = h.viewport.bodies.single;
    await h.pick(SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: body.bodyId, id: body.mesh.edgeIds.first));
    await h.until(() => built(1));
    await h.tapInView(frame.feature, frame.lines[0]);
    await h.tapInView(frame.feature, frame.lines[1]);
    await h.until(() => built(3));
    expect([for (final s in (await stored()).state.sources) s.lineKey],
        ['edge:${body.bodyId}/${body.mesh.edgeIds.first}', '${frame.sketch}/${frame.lines[0]}', '${frame.sketch}/${frame.lines[1]}']);
    // The edge out, and in again by Undo, which sends its `way` back.
    await h.pick(SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: body.bodyId, id: body.mesh.edgeIds.first));
    await h.until(() => built(2));
    await press('fabrication-undo');
    await h.until(() => built(3));
    expect((await stored()).members, hasLength(3));
    await press('fabrication-done');
    await h.until(() => h.viewport.bodies.length == 4);
    client.close();
  }, skip: liveServer == null);
}
