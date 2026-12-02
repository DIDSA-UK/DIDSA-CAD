import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch/sketch_controller.dart';
import 'package:didsa_cad_client/sketch/sketch_screen.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';

/// X8 (F2): the sketcher's Orbit View draws the other placed instances of the assembly around the focused Part (faded, not
/// pickable), with a View-menu switch; and (X3's carried nit b) the mouse grab hands the press point to the drag.
http.Response _handle(http.Request request) {
  if (request.url.path == '/sketch/sketches' && request.method == 'POST') {
    return http.Response(jsonEncode({'id': 'sketch-1', 'plane': 'XY', 'origin_point_id': 'origin-1'}), 201);
  }
  return http.Response('not found: ${request.method} ${request.url.path}', 404);
}

class _GrabRecorder extends SketchController {
  _GrabRecorder() : super(api: SketchApiClient(httpClient: MockClient((request) async => _handle(request))));

  final pointGrabs = <(String, double?, double?)>[];
  final lineGrabs = <(String, double?, double?)>[];
  SelectionKind grabKind = SelectionKind.point;

  @override
  SketchSelection? dragGrabTargetAt(double x, double y, double radius) => SketchSelection(kind: grabKind, id: 'target');

  @override
  bool beginPointDrag(String pointId, {double? originX, double? originY}) {
    pointGrabs.add((pointId, originX, originY));
    return true;
  }

  @override
  bool beginLineDrag(String lineId, {double? originX, double? originY}) {
    lineGrabs.add((lineId, originX, originY));
    return true;
  }
}

Future<void> _open(WidgetTester tester, SketchController controller, {SketchScreen Function(SketchController)? build}) async {
  await controller.ensureSketch();
  await tester.pumpWidget(MaterialApp(home: build?.call(controller) ?? SketchScreen(controller: controller)));
  for (var i = 0; i < 50; i++) {
    if (find.byType(PartViewport).evaluate().isNotEmpty) break;
    await tester.pump(const Duration(milliseconds: 20));
  }
  for (var i = 0; i < 100; i++) {
    if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
    await tester.pump(const Duration(milliseconds: 100));
  }
}

RigidTransformDto _at(double x) => RigidTransformDto(translation: [x, 0, 0], rotationAxis: const [0, 0, 1], rotationAngleDegrees: 0);

final _context = [
  AssemblyOccurrenceInstanceDto(occurrencePath: const [], partId: 'root', worldTransform: _at(0)),
  AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-2'], partId: 'peer', worldTransform: _at(40)),
];
final _geometry = [AssemblyBodyGeometryDto(partId: 'peer', bodies: const [])];

PartViewport _viewport(WidgetTester tester) => tester.widget<PartViewport>(find.byType(PartViewport));

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('an in-context sketch gives its viewport the other instances, view only', (tester) async {
    final controller = SketchController(api: SketchApiClient(httpClient: MockClient((r) async => _handle(r))));
    await _open(
      tester,
      controller,
      build: (c) => SketchScreen(
        controller: c,
        contextInstances: _context,
        contextGeometry: _geometry,
        contextFocusedPath: const ['occ-1'],
      ),
    );
    final viewport = _viewport(tester);
    expect(viewport.assemblyInstances, _context);
    expect(viewport.assemblyGeometry, _geometry);
    expect(viewport.focusedOccurrencePath, ['occ-1']);
    expect(viewport.assemblyContextOnly, isTrue, reason: 'faded and not pickable: the viewport picks nothing of it');
    expect(viewport.focusWorldTransformMatrix, isNull, reason: 'the instances arrive in the focused part\'s own frame');
    expect(tester.takeException(), isNull);
  });

  testWidgets('the View menu\'s "Other components" switch hides them and shows them again', (tester) async {
    final controller = SketchController(api: SketchApiClient(httpClient: MockClient((r) async => _handle(r))));
    await _open(
      tester,
      controller,
      build: (c) => SketchScreen(controller: c, contextInstances: _context, contextGeometry: _geometry, contextFocusedPath: const ['occ-1']),
    );
    await tester.tap(find.byKey(const ValueKey('sketch-visibility-fab')));
    await tester.pump();
    final toggle = find.byKey(const ValueKey('sketch-context-components-switch'));
    expect(toggle, findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);

    await tester.tap(toggle);
    await tester.pump();
    expect(_viewport(tester).assemblyInstances, isEmpty);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);

    await tester.tap(toggle);
    await tester.pump();
    expect(_viewport(tester).assemblyInstances, _context);
  });

  testWidgets('a part alone: no instances, and no switch in the menu', (tester) async {
    final controller = SketchController(api: SketchApiClient(httpClient: MockClient((r) async => _handle(r))));
    await _open(tester, controller);
    expect(_viewport(tester).assemblyInstances, isEmpty);
    await tester.tap(find.byKey(const ValueKey('sketch-visibility-fab')));
    await tester.pump();
    expect(find.byKey(const ValueKey('sketch-context-components-switch')), findsNothing);
  });

  testWidgets('a source that changes while the sketch is open updates the context', (tester) async {
    final controller = SketchController(api: SketchApiClient(httpClient: MockClient((r) async => _handle(r))));
    final source = SketchReferenceSource();
    addTearDown(source.dispose);
    await _open(tester, controller, build: (c) => SketchScreen(controller: c, referenceSource: source));
    expect(_viewport(tester).assemblyInstances, isEmpty);
    source.update(
      bodies: const [],
      otherSketchGeometries: const {},
      contextInstances: _context,
      contextGeometry: _geometry,
      contextFocusedPath: const ['occ-1'],
    );
    await tester.pump();
    expect(_viewport(tester).assemblyInstances, _context);
  });

  // X3's carried nit (b): the Orbit View's mouse grab passes the press point, so the drag starts there, not at the cursor model.
  testWidgets('a mouse grab hands a point or a line the press point as the drag origin', (tester) async {
    final controller = _GrabRecorder();
    await _open(tester, controller);
    controller.moveCursorToSketchPoint(-500, 700);

    final viewport = _viewport(tester);
    expect(viewport.onSketchGrabStart!(vm.Vector3(3, 4, 0), null), isTrue);
    expect(controller.pointGrabs.single.$2, closeTo(3, 1e-9));
    expect(controller.pointGrabs.single.$3, closeTo(4, 1e-9));

    controller.grabKind = SelectionKind.line;
    expect(viewport.onSketchGrabStart!(vm.Vector3(-2, 5, 0), null), isTrue);
    expect(controller.lineGrabs.single.$2, closeTo(-2, 1e-9));
    expect(controller.lineGrabs.single.$3, closeTo(5, 1e-9));
  });
}
