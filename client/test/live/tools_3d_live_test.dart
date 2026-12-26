// The tools of the part view taking the lines and points of a 3D sketch, against a REAL backend. Run as `sketch_3d_live_test.dart`; NOT run
// by CI. The same steps run against a fake server in `sketch3d/tools_3d_test.dart`.
import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../sketch3d/part_hand.dart';
import '../sketch3d/screen_hand.dart' show findThereIsNoGpu;
import '../sketch3d/tools_3d.dart';
import 'live_part.dart';

void main() {
  setUpAll(findThereIsNoGpu);

  void onPart(String name, Future<void> Function(_Live it) body) => testWidgets(name, (tester) async {
        final it = _Live(tester);
        await it.later(LivePart.configure);
        await it.later(it.make);
        await body(it);
      }, skip: liveServer == null);

  for (final tool in editedTools) {
    onPart('${tool.row}, ${tool.field}', (it) async {
      final id = await it.later(() async => (await it.part.post(tool.path, tool.body(it.before)))['id'] as String);
      await it.open();
      await tool.run(it.p, it.sketch, () => it.later(() => it.feature((f) => f['id'] == id)));
    });
  }

  for (final (tool, type) in [('Sweep', 'sweep'), ('Swept Surface', 'swept_surface')]) {
    onPart(tool, (it) async {
      await it.open();
      await sweepAlong(it.p, tool, it.sketch);
      final made = await it.later(() => it.feature((f) => f['type'] == type));
      expect([for (final r in made['path_refs'] as List) r['sketch_3d_line_id']], ['a', 'b', 'c']);
      final box = (await it.later(it.part.bodies)).last.mesh.vertices;
      expect(box.map((v) => v[0]).reduce((a, b) => a > b ? a : b), closeTo(40, 0.01), reason: 'it ends where c does');
      await it.p.editRow('$tool 1');
      expect(find.text('Confirm'), findsOneWidget);
      expect(find.textContaining('3 '), findsWidgets);
    });
  }

  onPart('Plane', (it) async {
    await it.open();
    await planeThrough(it.p, it.sketch);
    final made = await it.later(() => it.feature((f) => f['type'] == 'create_plane' && f['plane_type'] == 'three_points'));
    expect([for (final r in made['point_refs'] as List) r['sketch_3d_ref']['entity_id']], ['p', 'q', 'r']);
    expect((made['normal'] as List).cast<num>().last.abs(), closeTo(1, 1e-9));
  });

  onPart('Fill Surface', (it) async {
    await it.open();
    await fillBetween(it.p, it.sketch);
    final made = await it.later(() => it.feature((f) => f['type'] == 'fill_surface'));
    expect({for (final r in made['boundary_refs'] as List) r['sketch_3d_line_id']}, {'a', 'b', 'd'});
  });

  onPart('the origin of a sketch, and not its X axis', (it) async {
    final id = await it.later(() async => (await it.part.post('features/sketch', {'plane': 'XY'}))['id'] as String);
    await it.open();
    await orientSketch(it.p, 'Sketch 5', it.sketch);
    final made = await it.later(() => it.feature((f) => f['id'] == id));
    expect(made['origin']['point_ref']['sketch_3d_ref']['entity_id'], 'r');
    expect(made['resolved_origin'], [40, 60, 0]);
    // When this is taken, the app can take it too (`_toolTakes3D`).
    final refused = await it.later(() => it.part.tried('PATCH', '/document/parts/${it.part.id}/features/$id/sketch-alignment', {
          'x_axis_ref': {'sketch_3d_feature_id': it.sketch, 'sketch_3d_line_id': 'b'},
        }));
    expect(refused.statusCode, 422);
  });
}

class _Live {
  _Live(this.tester);

  final WidgetTester tester;
  late final PartHand p = PartHand(tester);
  late final http.Client client = http.Client();
  late final LivePart part = LivePart(client);
  late final Before before;
  late final String sketch;

  Future<T> later<T>(Future<T> Function() ask) async => (await tester.runAsync(ask)) as T;

  Future<void> open() => p.open(client, partId: part.id);

  Future<void> make() async {
    await part.start();
    final box = await part.outline(const [(100, 0), (120, 0), (120, 20), (100, 20)]);
    await part.extrude(box.feature, 20);
    const corner = [(0, 0), (-30, 0), (-30, -30), (0, -30)];
    final low = await part.outline(corner);
    final plane = await part.post('create-plane-features', {
      'plane_type': 'offset_face',
      'face_refs': [
        {'fixed_plane': 'XY'},
      ],
      'offset': 50,
    });
    final high = await part.outline(corner, plane: plane['id'] as String);
    await part.outline(const [], circle: (0, 0), radius: 3);
    sketch = (await part.post('sketch-3d-features', {'state': linesForTools().toJson()}))['id'] as String;
    final body = (await part.bodies()).single;
    before = (profile: box.feature, body: body.bodyId, top: _top(body.mesh), low: low.feature, high: high.feature);
  }

  int _top(MeshDto mesh) {
    final i = mesh.normals.indexWhere((n) => n[2] > 0.99);
    return mesh.faceIds[mesh.triangleIndices.indexWhere((t) => t.contains(i))];
  }

  Future<Map<String, dynamic>> feature(bool Function(Map<String, dynamic> f) which) async =>
      (await part.call('GET', '/document/parts/${part.id}/features') as List).cast<Map<String, dynamic>>().singleWhere(which);
}
