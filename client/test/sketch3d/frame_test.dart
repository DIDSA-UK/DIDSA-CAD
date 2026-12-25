import 'package:didsa_cad_client/api/document_api_client.dart' show BodyMeshDto;
import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/didsa_logo_button.dart';
import 'package:didsa_cad_client/sketch/sketch_screen.dart' show SketchReferenceSource;
import 'package:didsa_cad_client/sketch3d/sketch_3d_screen.dart';
import 'package:didsa_cad_client/viewport3d/desktop_chrome.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:didsa_cad_client/viewport3d/sketch_geometry_3d.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_sketch_http.dart';
import 'portal.dart';
import 'screen_hand.dart';

/// The frame of the screen, which is that of the 2D sketcher.
void main() {
  late FakeSketchHttp server;

  setUpAll(findThereIsNoGpu);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server = FakeSketchHttp()..add(portal());
  });

  Future<ScreenHand> open(WidgetTester tester, Size size, {SketchReferenceSource? source, Widget Function(BuildContext, VoidCallback)? tree}) async {
    final h = ScreenHand(tester);
    final api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
    await h.open(api, 'p1', await api.get('p1', 's1'), size: size, source: source, tree: tree);
    return h;
  }

  Widget tree(BuildContext context, VoidCallback onClose) => Material(
        key: const ValueKey('the-tree'),
        child: Column(children: [const TextField(), TextButton(onPressed: onClose, child: const Text('close the tree'))]),
      );

  testWidgets('a phone has the logo, the name, undo and redo, and round buttons', (tester) async {
    final h = await open(tester, phoneSize, tree: tree);
    expect(find.byType(DidsaLogoButton), findsOneWidget);
    expect(find.text('3D Sketch'), findsOneWidget);
    expect(find.byType(DesktopRibbon), findsNothing);
    expect(h.shows('not-held'), isTrue, reason: 'the right leg has no length');
    for (final key in ['tree', 'snap', 'infer', 'close', 'fit']) {
      expect(find.byKey(ValueKey('sketch3d-$key')), findsOneWidget, reason: key);
      expect(tester.widget(find.byKey(ValueKey('sketch3d-$key'))), isA<FloatingActionButton>(), reason: key);
    }
    // Snap and Infer are for drawing.
    await h.press('mode-select');
    expect(h.shows('snap'), isFalse);
    expect(h.shows('select-all'), isTrue);
    await h.press('select-all');
    expect(h.drawing.selection, hasLength(3));
  });

  testWidgets('a desktop has the ribbon and the status bar in place of them', (tester) async {
    final h = await open(tester, deskSize, tree: tree);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.byType(DesktopRibbon), findsOneWidget);
    expect(find.text('Exit Sketch'), findsOneWidget);
    expect(find.textContaining('Under-constrained: 1 way to move'), findsOneWidget);
    await h.press('snap');
    expect(h.drawing.snap, isFalse);
    await h.press('mode-select');
    await h.control(LogicalKeyboardKey.keyA);
    expect(find.textContaining('3 selected'), findsOneWidget);
    await h.press('delete');
    await h.answered();
    expect(h.drawing.state.lines, isEmpty);
    await h.press('close');
    await h.isLeft();
    expect(h.left, Sketch3DLeft.kept);
  });

  for (final size in [phoneSize, deskSize]) {
    testWidgets('the tree opens and closes, and typing in it does not draw, at $size', (tester) async {
      final h = await open(tester, size, tree: tree);
      await h.press('tree');
      expect(find.byKey(const ValueKey('the-tree')), findsOneWidget);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await h.typeKeys('5');
      expect(h.drawing.digits.first, isEmpty);
      await tester.tap(find.text('close the tree'));
      await h.settle();
      expect(find.byKey(const ValueKey('the-tree')), findsNothing);
      // The keys are the drawing's again.
      await h.typeKeys('5');
      expect(h.drawing.digits.first, '5');
    });
  }

  testWidgets('the part can be hidden, and follows what the tree changes', (tester) async {
    PartViewport view() => tester.widget(find.byType(PartViewport));
    const other = {'s0': SketchGeometry3D(lineSegments: [], lineIds: [], points: [], pointIds: [], circlePolygons: [], circleIds: [])};
    final source = SketchReferenceSource(otherSketchGeometries: other);
    final h = await open(tester, phoneSize, source: source);
    expect(view().sketchGeometries, other);
    await h.press('part');
    expect(view().sketchGeometries, isEmpty);
    expect(view().bodiesHidden, isTrue);
    await h.press('part');
    expect(view().sketchGeometries, other);
    source.update(bodies: const <BodyMeshDto>[], otherSketchGeometries: const {});
    await h.settle();
    expect(view().sketchGeometries, isEmpty);
    expect(h.shows('part'), isFalse, reason: 'there is nothing to hide');
  });
}
