// An Extrude along a slanted edge and along a Sketch Line, picked in the real PartScreen on a REAL backend, with the volumes checked
// (docs/extrude-worker-briefs.md, session F2). The taps are the viewport's own callback: hitting an edge with a finger is not tested here.
//
//   cd backend && CAD_API_KEY=test-api-key python -m uvicorn app.main:app --port 8123
//   DIDSA_LIVE_URL=http://127.0.0.1:8123 flutter test test/live/extrude_direction_live_test.dart
//
// Skipped unless DIDSA_LIVE_URL is set (DIDSA_LIVE_KEY: another key). It starts a new document on that server.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/viewport3d/extrude_panel.dart';
import 'package:didsa_cad_client/viewport3d/part_screen.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';

final String? _url = Platform.environment['DIDSA_LIVE_URL'];
final String _key = Platform.environment['DIDSA_LIVE_KEY'] ?? 'test-api-key';

void main() {
  if (_url == null) {
    test('Extrude along a picked direction, live (set DIDSA_LIVE_URL)', () {}, skip: true);
    return;
  }

  late http.Client client;

  Future<Map<String, dynamic>> call(String method, String path, [Map<String, dynamic>? body]) async {
    final request = http.Request(method, Uri.parse('$_url$path'))..headers['X-API-Key'] = _key;
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final answer = await http.Response.fromStream(await client.send(request));
    if (answer.statusCode >= 300) fail('$method $path -> ${answer.statusCode} ${answer.body}');
    return jsonDecode(answer.body) as Map<String, dynamic>;
  }

  /// A Sketch on [plane] with lines through [points], given in the world as the two axes of that plane; returns the Feature and its line ids.
  Future<(Map<String, dynamic>, List<String>)> sketch(String part, String plane, List<(double, double, double)> points,
      {bool closed = false}) async {
    final feature = await call('POST', '/document/parts/$part/features/sketch', {'plane': plane});
    final x = (feature['resolved_x_axis'] as List).cast<num>(), y = (feature['resolved_y_axis'] as List).cast<num>();
    final path = '/sketch/sketches/${feature['sketch_id']}';
    final ids = <String>[
      for (final (a, b, c) in points)
        (await call('POST', '$path/points', {'x': a * x[0] + b * x[1] + c * x[2], 'y': a * y[0] + b * y[1] + c * y[2]}))['id'] as String,
    ];
    return (
      feature,
      [
        for (var i = 0; i < (closed ? ids.length : ids.length - 1); i++)
          (await call('POST', '$path/lines', {'start_point_id': ids[i], 'end_point_id': ids[(i + 1) % ids.length]}))['id'] as String,
      ],
    );
  }

  Widget app(String part) => MaterialApp(
        home: PartScreen(
          initialPartId: part,
          documentApi: DocumentApiClient(httpClient: client),
          sketchApiFactory: () => SketchApiClient(httpClient: client),
        ),
      );

  testWidgets('along a slanted edge, then along a sketch line: 10 mm along it, and the right volume', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1000, 1600);
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      HttpOverrides.global = null;
      client = IOClient(HttpClient());
      SharedPreferences.setMockInitialValues({});
      await ApiConfig.save(baseUrl: _url!, apiKey: _key);

      await call('POST', '/document/new', {});
      final part = (await call('POST', '/document/parts', {'name': 'Direction'}))['id'] as String;
      // A wedge whose slanted edges run from (30, y, 0) to (0, y, 40): 8 up for each 10 along them.
      final (wedge, _) = await sketch(part, 'XZ', [(0, 0, 0), (30, 0, 0), (0, 0, 40)], closed: true);
      await call('POST', '/document/parts/$part/extrude-features',
          {'sketch_feature_id': wedge['id'], 'extrude_type': 'boss', 'start_distance': 0.0, 'end_distance': 5.0});
      // A line that rises 6 for each 10 along it.
      final (rising, lines) = await sketch(part, 'XZ', [(0, 0, 0), (40, 0, 30)]);
      // 200 mm2, away from the wedge.
      await sketch(part, 'XY', [(100, 0, 0), (120, 0, 0), (120, 10, 0), (100, 10, 0)], closed: true);

      Future<void> until(bool Function() done, String what) async {
        for (var i = 0; i < 200; i++) {
          if (done()) return;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump(const Duration(milliseconds: 50));
        }
        fail('waited in vain: $what');
      }

      PartViewport view() => tester.widget<PartViewport>(find.byType(PartViewport));
      ExtrudePanel panel() => tester.widget<ExtrudePanel>(find.byType(ExtrudePanel));

      await tester.pumpWidget(app(part));
      await until(() => find.byType(PartViewport).evaluate().isNotEmpty && view().bodies.length == 1, 'the wedge');

      Future<void> extrudeAlong(SelectionEntityRef Function() pick) async {
        await tester.tap(find.byKey(const ValueKey('start-fab')));
        await until(() => find.byKey(const ValueKey('start-tile-Extrude')).evaluate().isNotEmpty, 'the Start menu');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(const ValueKey('start-tile-Extrude')));
        await until(() => find.text('Sketch 3').evaluate().isNotEmpty, 'the sketch picker');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('Sketch 3'));
        await until(() => find.byType(ExtrudePanel).evaluate().isNotEmpty, 'the panel');
        final before = view().bodies.length;
        await until(() => view().bodies.length > before || view().bodies.length == 2, 'the preview');
        panel().onDirectionPickingChanged!(true);
        await until(() => view().bodies.length == 1, 'the Part without this Extrude');
        expect(panel().directionPicking, isTrue);
        view().onSelectionToggle!(pick());
        await until(() => !panel().directionPicking, 'the pick');
        await tester.ensureVisible(find.widgetWithText(FilledButton, 'Confirm'));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
        await until(() => find.byType(ExtrudePanel).evaluate().isEmpty, 'Confirm');
      }

      /// The volume of the new body, and how far it is moved and raised.
      Future<(double, double, double)> made() async {
        await until(() => view().bodies.length == 2, 'the new body');
        final body = view().bodies.last;
        final volumes = (await call('GET', '/document/parts/$part/mass-properties'))['body_volumes'] as Map<String, dynamic>;
        double furthest(int axis) => body.mesh.vertices.map((v) => v[axis]).reduce((a, b) => a > b ? a : b);
        double nearest(int axis) => body.mesh.vertices.map((v) => v[axis]).reduce((a, b) => a < b ? a : b);
        final left = nearest(0) - 100, right = furthest(0) - 120;
        return ((volumes[body.bodyId] as num).toDouble(), left < -1e-6 ? left : right, furthest(2));
      }

      await extrudeAlong(() {
        final mesh = view().bodies.single.mesh;
        final slanted = mesh.edgeIds.toSet().firstWhere((id) {
          final segments = edgeSegmentsForId(mesh, id);
          final along = segments.last.$2 - segments.first.$1;
          return along.x.abs() > 1 && along.z.abs() > 1;
        });
        return SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: view().bodies.single.bodyId, id: slanted);
      });
      final (volume, moved, raised) = await made();
      // ignore: avoid_print
      print('along the edge: volume $volume, moved $moved, raised $raised');
      expect((volume, moved, raised), (closeTo(1600, 1e-3), closeTo(-6, 1e-3), closeTo(8, 1e-3)));

      final extrudes = ((jsonDecode((await client.get(Uri.parse('$_url/document/parts/$part/features'), headers: {'X-API-Key': _key})).body)) as List)
          .cast<Map<String, dynamic>>()
          .where((f) => f['type'] == 'extrude');
      expect((extrudes.last['direction_ref'] as Map)['edge_ref'], isNotNull);
      await client.delete(Uri.parse('$_url/document/parts/$part/features/${extrudes.last['id']}'), headers: {'X-API-Key': _key});
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app(part));
      await until(() => find.byType(PartViewport).evaluate().isNotEmpty && view().bodies.length == 1, 'the wedge again');

      await extrudeAlong(() => SelectionEntityRef(
          kind: SelectionEntityKind.sketchLine, sketchFeatureId: rising['id'] as String, sketchEntityId: lines.single));
      final (volume2, moved2, raised2) = await made();
      // ignore: avoid_print
      print('along the line: volume $volume2, moved $moved2, raised $raised2');
      expect((volume2, moved2, raised2), (closeTo(1200, 1e-3), closeTo(8, 1e-3), closeTo(6, 1e-3)));
      await tester.pumpWidget(const SizedBox());
      await Future<void>.delayed(const Duration(seconds: 1));
    });
  });
}
