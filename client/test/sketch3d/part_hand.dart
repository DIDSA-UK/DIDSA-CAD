import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/fabrication_api.dart';
import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/viewport3d/assembly_tree_view.dart';
import 'package:didsa_cad_client/viewport3d/part_screen.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

/// A user at the [PartScreen] on a phone.
class PartHand {
  PartHand(this.tester);

  final WidgetTester tester;
  final LayoutModeController _layout = LayoutModeController(preference: LayoutPreference.phone);

  /// On [client]'s server; a new part unless [partId] is there already.
  Future<void> open(http.Client client, {String? partId}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 900);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      builder: (_, child) => LayoutModeScope(controller: _layout, child: child!),
      home: PartScreen(
        initialPartId: partId,
        documentApi: DocumentApiClient(httpClient: client),
        sketchApiFactory: () => SketchApiClient(httpClient: client),
        sketch3DApiFactory: () => Sketch3DApi(httpClient: client),
        fabricationApiFactory: () => FabricationApi(httpClient: client),
      ),
    ));
    await settle();
  }

  /// From here on the screen is a desktop's, with its ribbon.
  Future<void> onDesktop() async {
    tester.view.physicalSize = const Size(1700, 900);
    _layout.preference = LayoutPreference.desktop;
    await settle();
  }

  /// Long enough for the menus and the views, and with a real server for it to answer.
  Future<void> settle() async {
    for (var i = 0; i < 15; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 25 && !done(); i++) {
      await settle();
    }
    expect(done(), isTrue);
  }

  PartViewport get viewport => tester.widget(find.byType(PartViewport).last);

  /// A tap on a line of a sketch. There is no 3D scene in a test to hit it in.
  Future<void> tapInView(String feature, String line) =>
      pick(SelectionEntityRef(kind: SelectionEntityKind.sketchLine, sketchFeatureId: feature, sketchEntityId: line));

  Future<void> pick(SelectionEntityRef entity) async {
    viewport.onSelectionToggle!(entity);
    await settle();
  }

  /// The Start menu.
  Future<void> start() async {
    // It does nothing while the part is still loading.
    await until(() => find.byKey(const ValueKey('start-fab')).evaluate().isNotEmpty);
    for (var i = 0; i < 25 && find.byKey(const ValueKey('ribbon-tab-features')).evaluate().isEmpty; i++) {
      await tester.tap(find.byKey(const ValueKey('start-fab')));
      await settle();
    }
  }

  Finder get tile => find.byKey(const ValueKey('start-tile-3D Sketch'));

  Future<void> showTree() async {
    // It does not open while the part is still loading, and the sketches are there before that is done.
    final tree = find.byKey(const ValueKey('quick-tree-fab'));
    for (var i = 0; i < 25 && tree.evaluate().isEmpty; i++) {
      await tester.longPress(find.byKey(const ValueKey('start-fab')));
      await settle();
    }
    await tester.tap(tree);
    await settle();
  }

  /// In the tree: the row, then Edit.
  Future<void> editRow(String name) async {
    await showTree();
    await tester.tap(find.descendant(of: find.byType(AssemblyTreeView), matching: find.text(name)));
    await settle();
    await tester.tap(find.byKey(const ValueKey('tree-bar-edit')));
    await settle();
  }
}
