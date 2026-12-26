// An edge picked on a body with a rounded corner is the edge the tool works on, in the real PartScreen on a REAL backend. Where three rounded
// edges meet the body has an edge without length: the mesh leaves it out, the server counts it, and the edges after it have two numbers.
// Run as `sketch_3d_live_test.dart`; NOT run by CI. The pick is the viewport's own hit test and callback; a finger on the glass is not tested here.
import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:didsa_cad_client/api/document_api_client.dart' show BodyMeshDto;
import 'package:didsa_cad_client/viewport3d/chamfer_panel.dart';
import 'package:didsa_cad_client/viewport3d/fillet_panel.dart';
import 'package:didsa_cad_client/viewport3d/revolve_panel.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart' show FilledButton, SizedBox, ValueKey;
import 'package:vector_math/vector_math.dart' as vm;

import '../sketch3d/part_hand.dart';
import '../sketch3d/screen_hand.dart' show findThereIsNoGpu;
import 'live_part.dart';

typedef _P = (double, double, double);

/// The upright edge of the pocket that is picked, and its middle.
final Set<_P> _picked = {(60, 0, 10), (60, 0, 20)};

_P _rounded(vm.Vector3 p) => (p.x.roundToDouble() + 0.0, p.y.roundToDouble() + 0.0, p.z.roundToDouble() + 0.0);

/// The ends of edge [id] as they are drawn.
Set<_P> _endsOf(BodyMeshDto body, int id) {
  final drawn = edgeSegmentsForId(body.mesh, id);
  return drawn.isEmpty ? {} : {_rounded(drawn.first.$1), _rounded(drawn.last.$2)};
}

SelectionEntityRef _pick(BodyMeshDto body) {
  // From inside the pocket.
  final from = vm.Vector3(47, -13, 17), to = vm.Vector3(60, 0, 15);
  final hit = hitTestMeshEntities(ray: vm.Ray.originDirection(from, (to - from).normalized()), viewportSize: const Size(800, 900), mesh: body.mesh)!;
  expect(hit.entity.kind, SelectionEntityKind.edge);
  expect(_endsOf(body, hit.entity.id), _picked);
  return SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: body.bodyId, id: hit.entity.id);
}

/// How far [at], an x and y, is from the nearest corner of a triangle of [body] at the height of the pocket.
double _fromPocketWalls(BodyMeshDto body, double x, double y) => [
      for (final v in body.mesh.vertices)
        if (v[2] >= 9.99) math.sqrt(math.pow(v[0] - x, 2) + math.pow(v[1] - y, 2)),
    ].reduce(math.min);

void main() {
  setUpAll(findThereIsNoGpu);

  /// [body] on a box of 100 x 60 x 20 with one corner rounded and then a pocket, with [tool] open.
  void onPocket(String name, Future<void> Function(PartHand p, LivePart part, Future<T> Function<T>(Future<T> Function()) later) body, {Future<void> Function(LivePart part)? before}) =>
      testWidgets(name, (tester) async {
        Future<T> later<T>(Future<T> Function() ask) async {
          final got = await tester.runAsync(ask);
          expect(tester.takeException(), isNull);
          return got as T;
        }

        await later(LivePart.configure);
        final (mine, screens) = await later(() async => (http.Client(), http.Client()));
        final part = LivePart(mine);
        await later(() async {
          await part.start();
          final box = await part.outline(const [(0, -20), (100, -20), (100, 40), (0, 40)]);
          await part.extrude(box.feature, 20);
          final whole = (await part.bodies()).single;
          final atCorner = [for (final id in whole.mesh.edgeIds.toSet()) if (_endsOf(whole, id).contains((100.0, 40.0, 20.0))) id];
          expect(atCorner, hasLength(3));
          await part.post('fillet-features', {
            'edge_refs': [for (final id in atCorner) {'body_id': whole.bodyId, 'shape_type': 'edge', 'index': id}],
            'radius': 3,
          });
          final pocket = await part.outline(const [(40, -20 + 5), (60, -15), (60, 0), (40, 0)]);
          await part.post('extrude-features', {
            'sketch_feature_id': pocket.feature,
            'extrude_type': 'cut',
            'start_distance': 10,
            'end_distance': 30,
            'target_body_ids': [whole.bodyId],
          });
          await before?.call(part);
        });
        final p = PartHand(tester);
        await p.open(screens, partId: part.id);
        await p.until(() => p.viewport.bodies.isNotEmpty);
        await body(p, part, later);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        // Or a timer of the screen is still waiting.
        await p.settle();
        mine.close();
      }, skip: liveServer == null);

  Future<void> startTool(PartHand p, String tool) async {
    // It does nothing while the part is still loading.
    final tile = find.byKey(ValueKey('start-tile-$tool'));
    for (var i = 0; i < 10 && tile.evaluate().isEmpty; i++) {
      await p.start();
    }
    await p.tester.ensureVisible(tile);
    await p.tester.tap(tile);
    await p.settle();
  }

  Future<void> confirm(PartHand p, Type panel) async {
    await p.tester.ensureVisible(find.widgetWithText(FilledButton, 'Confirm'));
    await p.tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
    await p.until(() => find.byType(panel).evaluate().isEmpty);
    await p.settle();
  }

  /// The edge that is shown as picked.
  Set<_P> shownPicked(PartHand p) {
    final picked = p.viewport.selectedEntities.singleWhere((e) => e.kind == SelectionEntityKind.edge);
    return _endsOf(p.viewport.bodies.firstWhere((b) => b.bodyId == picked.bodyId), picked.id);
  }

  for (final (tool, panel) in const [('Fillet', FilletPanel), ('Chamfer', ChamferPanel)]) {
    onPocket('$tool: the edge picked is the edge it works on, also when opened again', (p, part, later) async {
      await startTool(p, tool);
      await p.until(() => find.byType(panel).evaluate().isNotEmpty);
      expect(_fromPocketWalls(p.viewport.bodies.single, 60, 0), lessThan(1e-6));
      p.viewport.onSelectionToggle!(_pick(p.viewport.bodies.single));
      await p.settle();
      expect(shownPicked(p), _picked);
      // Before that nothing is made.
      await p.until(() => p.viewport.bodies.isNotEmpty);
      await confirm(p, panel);
      final made = (await later(part.bodies)).single;
      expect(_fromPocketWalls(made, 60, 0), greaterThan(0.4), reason: 'that corner of the pocket is gone: 1 mm each way, or round it');
      for (final (x, y) in const [(40.0, 0.0), (40.0, -15.0), (60.0, -15.0)]) {
        expect(_fromPocketWalls(made, x, y), lessThan(1e-6), reason: 'the corner at $x, $y is as it was');
      }

      await p.editRow('$tool ${tool == 'Fillet' ? 2 : 1}');
      await p.until(() => find.byType(panel).evaluate().isNotEmpty);
      await p.until(() => _fromPocketWalls(p.viewport.bodies.single, 60, 0) < 1e-6);
      expect(shownPicked(p), _picked);
    });
  }

  onPocket('Revolve: it goes round the edge picked, also when opened again', (p, part, later) async {
    await startTool(p, 'Revolve');
    await p.until(() => find.text('Sketch 3').evaluate().isNotEmpty);
    for (var i = 0; i < 20 && find.byType(RevolvePanel).evaluate().isEmpty; i++) {
      await p.tester.tap(find.text('Sketch 3').last, warnIfMissed: false);
      await p.settle();
    }
    p.viewport.onSelectionToggle!(_pick(p.viewport.bodies.single));
    await p.settle();
    await confirm(p, RevolvePanel);
    final rings = (await later(part.bodies)).where((b) => b.mesh.vertices.every((v) => v[2] > 25));
    expect(rings, hasLength(1), reason: 'a level ring over the box');
    final ring = rings.single;
    final away = [for (final v in ring.mesh.vertices) math.sqrt(math.pow(v[0] - 60, 2) + math.pow(v[1], 2))];
    expect(away.reduce(math.min), closeTo(50, 1e-3));
    expect(away.reduce(math.max), closeTo(60, 1e-3));

    await p.editRow('Revolve 1');
    await p.until(() => find.byType(RevolvePanel).evaluate().isNotEmpty);
    expect(shownPicked(p), _picked);
  }, before: (part) async {
    // On the plane of the edge, 50 to 60 mm from it and above the box.
    final made = await part.post('features/sketch', {'plane': 'XZ'}) as Map<String, dynamic>, k = '/sketch/sketches/${made['sketch_id']}';
    final x = (made['resolved_x_axis'] as List).cast<num>(), y = (made['resolved_y_axis'] as List).cast<num>();
    final points = <String>[
      for (final (a, c) in const [(110, 30), (120, 30), (120, 40), (110, 40)])
        (await part.call('POST', '$k/points', {'x': a * x[0] + c * x[2], 'y': a * y[0] + c * y[2]}))['id'] as String,
    ];
    for (var i = 0; i < 4; i++) {
      await part.call('POST', '$k/lines', {'start_point_id': points[i], 'end_point_id': points[(i + 1) % 4]});
    }
  });
}
