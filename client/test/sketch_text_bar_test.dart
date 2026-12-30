import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch/sketch_controller.dart';
import 'package:didsa_cad_client/sketch/sketch_text_bar.dart';

/// 3D-viewport Text tool round (`docs/text-tool-3d-viewport-scope.md`
/// §2.3): [TextValueBar] replaces the old "Edit Text" `AlertDialog` - this
/// covers the widget itself (shown/hidden by [SketchController.
/// textBarTextId], field seeding, the font picker's expand/collapse), the
/// same "layout/rendering, not full network round-trips" scope
/// `resizable_tool_panel_test.dart` already covers for the shared shell -
/// see `sketch_controller_test.dart`'s own "Text resize/position handles"
/// group for the network-backed `setTextProperties` behavior this widget
/// calls into.
void main() {
  SketchController buildController() {
    final mockClient = MockClient((request) async => http.Response('not found', 404));
    final controller = SketchController(api: SketchApiClient(httpClient: mockClient));
    controller.points['anchor-1'] = const SketchPointView(id: 'anchor-1', x: 0, y: 0);
    controller.texts['text-1'] = const SketchTextView(
      id: 'text-1',
      content: 'Hi',
      font: 'Open Sans',
      size: 12.0,
      anchorPointId: 'anchor-1',
      previewContoursRelative: [
        SketchTextContourOffsets(outer: [(0, 0), (24, 0), (24, 12), (0, 12)]),
      ],
    );
    return controller;
  }

  Widget harness(SketchController controller) => MaterialApp(
        home: Scaffold(body: TextValueBar(controller: controller)),
      );

  testWidgets('hidden while textBarTextId is null', (tester) async {
    final controller = buildController();
    await tester.pumpWidget(harness(controller));

    expect(find.byKey(const Key('textValueBarResizableArea')), findsNothing);
  });

  testWidgets('shows the panel seeded with the Text\'s own content/font/size once opened', (tester) async {
    final controller = buildController();
    controller.openTextBar('text-1');

    await tester.pumpWidget(harness(controller));
    await tester.pump();

    expect(find.byKey(const Key('textValueBarResizableArea')), findsOneWidget);
    // Panel title, and separately the content field's own "Text" label -
    // two distinct widgets that happen to render the same string.
    expect(find.text('Text'), findsNWidgets(2));
    expect(find.text('Hi'), findsOneWidget); // content field
    expect(find.text('12.0'), findsOneWidget); // height field, seeded from size
    expect(find.text('Open Sans'), findsOneWidget); // collapsed font picker
  });

  testWidgets('tapping the collapsed font picker expands it to every allowlisted font, each '
      'rendered in its own face', (tester) async {
    final controller = buildController();
    controller.openTextBar('text-1');
    await tester.pumpWidget(harness(controller));
    await tester.pump();

    await tester.tap(find.byKey(const Key('textValueBarFontCollapsed')));
    await tester.pump();

    expect(find.byKey(const Key('textValueBarFontExpanded')), findsOneWidget);
    for (final font in textFontOptions) {
      expect(find.text(font), findsOneWidget);
    }
  });

  testWidgets('re-tapping the current font row collapses the picker again without changing font '
      '(no PATCH needed - a real network call would fail this test\'s always-404 mock)', (tester) async {
    final controller = buildController();
    controller.openTextBar('text-1');
    await tester.pumpWidget(harness(controller));
    await tester.pump();
    await tester.tap(find.byKey(const Key('textValueBarFontCollapsed')));
    await tester.pump();

    await tester.tap(find.widgetWithText(InkWell, 'Open Sans').first);
    await tester.pump();

    expect(find.byKey(const Key('textValueBarFontExpanded')), findsNothing);
    expect(find.byKey(const Key('textValueBarFontCollapsed')), findsOneWidget);
    expect(controller.texts['text-1']!.font, 'Open Sans');
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping Done closes the bar', (tester) async {
    final controller = buildController();
    controller.openTextBar('text-1');
    await tester.pumpWidget(harness(controller));
    await tester.pump();

    await tester.tap(find.text('Done'));
    await tester.pump();
    await tester.pump(); // the postFrameCallback deferral _close uses

    expect(controller.textBarTextId, isNull);
  });

  group('applying', () {
    late List<Map<String, dynamic>> patches;

    /// A server with one Text, which answers after [delay].
    Future<SketchController> serverController({Duration delay = Duration.zero}) async {
      patches = [];
      final text = <String, dynamic>{
        'id': 'text-1',
        'type': 'text',
        'content': 'Hi',
        'font': 'Open Sans',
        'size': 12.0,
        'anchor_point_id': 'anchor-1',
        'rotation_degrees': 0.0,
        'construction': false,
      };
      final client = MockClient((request) async {
        if (request.method == 'PATCH' && delay > Duration.zero) await Future<void>.delayed(delay);
        if (request.method == 'POST') return http.Response(jsonEncode({'id': 'sketch-1', 'plane': 'XY', 'origin_point_id': 'origin'}), 201);
        if (request.method == 'PATCH') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          patches.add(body);
          text.addAll(body);
          return http.Response(jsonEncode(text), 200);
        }
        if (request.url.path.endsWith('/preview')) return http.Response(jsonEncode({'contours': <dynamic>[]}), 200);
        return http.Response('[]', 200);
      });
      final controller = SketchController(api: SketchApiClient(httpClient: client));
      await controller.ensureSketch();
      controller.points['anchor-1'] = const SketchPointView(id: 'anchor-1', x: 0, y: 0);
      controller.texts['text-1'] =
          const SketchTextView(id: 'text-1', content: 'Hi', font: 'Open Sans', size: 12.0, anchorPointId: 'anchor-1');
      controller.openTextBar('text-1');
      return controller;
    }

    const content = Key('textValueBarContentField');
    const height = Key('textValueBarHeightField');

    testWidgets('Done applies what was typed without pressing Enter, as one edit', (tester) async {
      final controller = await serverController();
      await tester.pumpWidget(harness(controller));

      await tester.enterText(find.byKey(content), 'M10');
      await tester.enterText(find.byKey(height), '20');
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      expect(patches, [
        {'content': 'M10', 'size': 20.0},
      ]);
      expect(controller.texts['text-1']!.content, 'M10');
      expect(controller.textBarTextId, isNull);
    });

    testWidgets('Done with a height that is not a number says so and stays open', (tester) async {
      final controller = await serverController();
      await tester.pumpWidget(harness(controller));

      await tester.enterText(find.byKey(height), '1O');
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      expect(find.text('Enter a positive number'), findsOneWidget);
      expect(controller.textBarTextId, 'text-1');
      expect(patches, isEmpty);
    });

    testWidgets('an edit made while another is running waits for it', (tester) async {
      final controller = await serverController(delay: const Duration(milliseconds: 200));
      await tester.pumpWidget(harness(controller));

      await tester.enterText(find.byKey(content), 'M10');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump(const Duration(milliseconds: 50));
      expect(controller.busy, isTrue);
      await tester.enterText(find.byKey(height), '20');
      await tester.tap(find.text('Done'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));

      expect(patches, [
        {'content': 'M10'},
        {'size': 20.0},
      ]);
    });

    testWidgets('a size changed behind the panel is shown in it, and Done does not put the old one back', (tester) async {
      final controller = await serverController();
      await tester.pumpWidget(harness(controller));

      await controller.setTextProperties('text-1', size: 31); // what the resize handle or an undo does
      await tester.pumpAndSettle();
      expect(find.text('31.0'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      expect(patches, [
        {'size': 31.0},
      ]);
      expect(controller.texts['text-1']!.size, 31);
    });

    testWidgets('a size typed and saved, then changed behind the panel, is not put back by Done', (tester) async {
      final controller = await serverController();
      await tester.pumpWidget(harness(controller));

      await tester.enterText(find.byKey(const Key('textValueBarHeightField')), '20');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(controller.texts['text-1']!.size, 20);

      await controller.setTextProperties('text-1', size: 31);
      await tester.pumpAndSettle();
      expect(find.text('31.0'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      expect(patches, [
        {'size': 20.0},
        {'size': 31.0},
      ]);
      expect(controller.texts['text-1']!.size, 31);
    });
  });
}
