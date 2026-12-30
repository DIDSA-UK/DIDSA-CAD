import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch/sketch_controller.dart';
import 'package:didsa_cad_client/sketch/sketch_text_bar.dart';

/// [TextValueBar], the Text tool's panel, against a small server holding one Text: every field, the live preview, Done, Cancel and
/// refusals. The handles and the resize drag are in `sketch_controller_test.dart`.
class _Server {
  Map<String, dynamic> text = {
    'id': 'text-1',
    'type': 'text',
    'content': 'Hi',
    'font': 'Open Sans',
    'bold': false,
    'italic': false,
    'size': 12.0,
    'align': 'left',
    'vertical_align': 'baseline',
    'letter_spacing': 0.0,
    'line_spacing': 1.0,
    'mirrored': false,
    'anchor_point_id': 'anchor-1',
    'rotation_degrees': 0.0,
    'construction': false,
  };

  final List<Map<String, dynamic>> patches = [];
  final List<Map<String, dynamic>> previews = [];
  Duration patchDelay = Duration.zero;

  /// The next preview does not get through.
  bool previewFails = false;

  /// When set, each preview waits for the next of these.
  List<Completer<void>>? previewGates;

  static const fonts = [
    {'name': 'Open Sans', 'group': 'simple', 'bold': true, 'italic': true},
    {'name': 'Aldrich', 'group': 'technical', 'bold': false, 'italic': false},
    {'name': 'Bebas Neue', 'group': 'decorative', 'bold': false, 'italic': false},
  ];

  /// An outline as wide as the content's length times the size, so a test can tell which question an answer was to.
  static Map<String, dynamic> preview(Map<String, dynamic> fields) {
    final width = (fields['content'] as String).length * (fields['size'] as num);
    final corners = [
      [0, 0],
      [width, 0],
      [width, fields['size']],
      [0, fields['size']],
    ];
    return {
      'contours': [
        {'outer': corners, 'holes': <dynamic>[]},
      ],
      'box': corners,
    };
  }

  /// As the real server: characters no font has are refused.
  static http.Response? refusal(Map<String, dynamic> fields) {
    if (!(fields['content'] as String? ?? '').contains('日')) return null;
    return _json({
      'detail': {
        'type': 'text_unsupported_characters',
        'characters': ['日'],
        'message': 'This font has no 日.',
      },
    }, 422);
  }

  static http.Response _json(Object body, int status) =>
      http.Response.bytes(utf8.encode(jsonEncode(body)), status, headers: {'content-type': 'application/json; charset=utf-8'});

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path;
    if (path == '/sketch/text-fonts') return _json(fonts, 200);
    if (path.endsWith('/texts/preview')) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      previews.add(body);
      if (previewGates != null) {
        final gate = Completer<void>();
        previewGates!.add(gate);
        await gate.future;
      }
      if (previewFails) {
        previewFails = false;
        return _json({'detail': 'no network'}, 503);
      }
      return refusal(body) ?? _json(preview(body), 200);
    }
    if (request.method == 'PATCH') {
      if (patchDelay > Duration.zero) await Future<void>.delayed(patchDelay);
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final refused = refusal(body);
      if (refused != null) return refused;
      patches.add(body);
      text.addAll(body);
      return _json(text, 200);
    }
    if (request.method == 'POST' && path == '/sketch/sketches') {
      return _json({'id': 'sketch-1', 'plane': 'XY', 'origin_point_id': 'origin'}, 201);
    }
    if (path.endsWith('/preview')) return _json(preview(text), 200);
    return _json(<dynamic>[], 200);
  }
}

void main() {
  late _Server server;

  Future<SketchController> serverController() async {
    server = _Server();
    final controller = SketchController(api: SketchApiClient(httpClient: MockClient(server.handle)));
    await controller.ensureSketch();
    controller.points['anchor-1'] = const SketchPointView(id: 'anchor-1', x: 0, y: 0);
    controller.texts['text-1'] = SketchTextView.fromDto(TextDto.fromJson(server.text));
    controller.openTextBar('text-1');
    return controller;
  }

  Widget harness(SketchController controller) => MaterialApp(
        home: Scaffold(body: TextValueBar(controller: controller)),
      );

  /// The panel open on a screen tall enough to show all of it.
  Future<SketchController> openPanel(WidgetTester tester, {Size size = const Size(800, 2400)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = await serverController();
    await tester.pumpWidget(harness(controller));
    await tester.pumpAndSettle();
    return controller;
  }

  const content = Key('textValueBarContentField');
  const height = Key('textValueBarHeightField');
  const rotation = Key('textValueBarRotationField');

  /// Past the preview's delay.
  Future<void> waitForPreview(WidgetTester tester) async {
    await tester.pump(SketchController.textPreviewDelay);
    await tester.pumpAndSettle();
  }

  double drawnWidth(SketchController controller) => controller.textBox(controller.texts['text-1']!)![1].$1;

  Future<void> press(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets('hidden while textBarTextId is null', (tester) async {
    final controller = await serverController();
    controller.closeTextBar();
    await tester.pumpWidget(harness(controller));

    expect(find.byKey(const Key('textValueBarResizableArea')), findsNothing);
  });

  testWidgets('shows the panel seeded with the Text\'s own content/font/size once opened', (tester) async {
    await openPanel(tester);

    expect(find.byKey(const Key('textValueBarResizableArea')), findsOneWidget);
    expect(find.text('Hi'), findsOneWidget);
    expect(find.text('12.0'), findsOneWidget);
    expect(find.text('Open Sans'), findsOneWidget);
    expect(server.previews, isEmpty);
  });

  testWidgets('the font picker lists the server\'s fonts in their groups, each in its own face', (tester) async {
    await openPanel(tester);

    await press(tester, find.byKey(const Key('textValueBarFontCollapsed')));

    for (final heading in ['Simple', 'Technical', 'Decorative']) {
      expect(find.text(heading), findsOneWidget);
    }
    expect(tester.widget<Text>(find.text('Aldrich')).style!.fontFamily, 'Aldrich');
    expect(find.text('Bebas Neue'), findsOneWidget);

    await press(tester, find.text('Open Sans'));

    expect(find.byKey(const Key('textValueBarFontExpanded')), findsNothing);
    expect(server.previews, isEmpty);
  });

  testWidgets('every field is saved by Done, as one edit', (tester) async {
    final controller = await openPanel(tester);

    await tester.enterText(find.byKey(content), 'M10\nx');
    await press(tester, find.byKey(const Key('textValueBarItalic')));
    await press(tester, find.byKey(const Key('textValueBarBold')));
    await tester.enterText(find.byKey(height), '20');
    await press(tester, find.byTooltip('Align centre'));
    await press(tester, find.byKey(const Key('textValueBarVerticalAlign')));
    await press(tester, find.text('Middle').last);
    await press(tester, find.byKey(const Key('textValueBarMore')));
    await tester.enterText(find.byKey(const Key('textValueBarLetterSpacingField')), '-5');
    await tester.enterText(find.byKey(const Key('textValueBarLineSpacingField')), '1.5');
    await tester.enterText(find.byKey(rotation), '45');
    await press(tester, find.byKey(const Key('textValueBarMirrored')));
    await press(tester, find.text('Done'));

    expect(server.patches, [
      {
        'content': 'M10\nx',
        'bold': true,
        'italic': true,
        'size': 20.0,
        'align': 'center',
        'vertical_align': 'middle',
        'letter_spacing': -5.0,
        'line_spacing': 1.5,
        'mirrored': true,
        'rotation_degrees': 45.0,
      },
    ]);
    expect(controller.textBarTextId, isNull);
    expect(controller.undoDepth, 1);
  });

  testWidgets('a font picked is saved, and takes away a bold it does not have', (tester) async {
    await openPanel(tester);

    await press(tester, find.byKey(const Key('textValueBarBold')));
    await press(tester, find.byKey(const Key('textValueBarFontCollapsed')));
    await press(tester, find.text('Aldrich'));
    await press(tester, find.text('Done'));

    expect(server.patches, [
      {'font': 'Aldrich'},
    ]);
  });

  testWidgets('B and I are disabled for a font without them', (tester) async {
    await openPanel(tester);
    IconButton button(String key) => tester.widget<IconButton>(find.byKey(Key(key)));
    expect(button('textValueBarBold').onPressed, isNotNull);

    await press(tester, find.byKey(const Key('textValueBarFontCollapsed')));
    await press(tester, find.text('Aldrich'));

    expect(button('textValueBarBold').onPressed, isNull);
    expect(button('textValueBarItalic').onPressed, isNull);
    await waitForPreview(tester);
  });

  testWidgets('a symbol key puts its sign at the cursor', (tester) async {
    await openPanel(tester);
    await tester.enterText(find.byKey(content), '10mm');
    final field = tester.widget<TextField>(find.byKey(content)).controller!;
    field.selection = const TextSelection.collapsed(offset: 0);

    await tester.tap(find.byKey(const Key('textValueBarSymbol⌀')));
    await tester.pump();

    expect(field.text, '⌀10mm');
    expect(field.selection.baseOffset, 1);
    await waitForPreview(tester);
    expect(server.previews.single['content'], '⌀10mm');
  });

  testWidgets('quick typing asks for one preview, which is drawn and saves nothing', (tester) async {
    final controller = await openPanel(tester);

    for (final typed in ['A', 'AB', 'ABC']) {
      await tester.enterText(find.byKey(content), typed);
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(server.previews, isEmpty);
    await waitForPreview(tester);

    expect(server.previews, hasLength(1));
    expect(server.previews.single['content'], 'ABC');
    expect(server.previews.single['anchor_point_id'], 'anchor-1');
    expect(drawnWidth(controller), 36);
    expect(server.patches, isEmpty);
    expect(controller.texts['text-1']!.content, 'Hi');
  });

  testWidgets('an answer older than the latest question is dropped', (tester) async {
    final controller = await openPanel(tester);
    server.previewGates = [];

    await tester.enterText(find.byKey(content), 'ABCD');
    await tester.pump(SketchController.textPreviewDelay);
    await tester.enterText(find.byKey(content), 'ABCDEF');
    await tester.pump(SketchController.textPreviewDelay);
    expect(server.previews, hasLength(2));

    server.previewGates![1].complete();
    await tester.pumpAndSettle();
    server.previewGates![0].complete();
    await tester.pumpAndSettle();

    expect(drawnWidth(controller), 72);
  });

  testWidgets('Cancel saves nothing and draws what was saved', (tester) async {
    final controller = await openPanel(tester);

    await tester.enterText(find.byKey(content), 'Gone');
    await waitForPreview(tester);
    expect(drawnWidth(controller), 48);
    await press(tester, find.text('Cancel'));

    expect(controller.textBarTextId, isNull);
    expect(server.patches, isEmpty);
    expect(controller.textBox(controller.texts['text-1']!), isNull); // the saved Text had no outline here
  });

  testWidgets('Cancel before the preview is asked asks nothing', (tester) async {
    await openPanel(tester);

    await tester.enterText(find.byKey(content), 'Gone');
    await press(tester, find.text('Cancel'));
    await tester.pump(SketchController.textPreviewDelay);

    expect(server.previews, isEmpty);
    expect(server.patches, isEmpty);
  });

  testWidgets('characters no font has are named under the text field, and Done stays open', (tester) async {
    final controller = await openPanel(tester);

    await tester.enterText(find.byKey(content), '日');
    await waitForPreview(tester);
    expect(find.text('This font has no 日.'), findsOneWidget);
    await press(tester, find.text('Done'));

    expect(controller.textBarTextId, 'text-1');
    expect(find.text('This font has no 日.'), findsOneWidget);
    expect(server.patches, isEmpty);
    expect(controller.errorMessage, isNull);

    await tester.enterText(find.byKey(content), 'ok');
    await waitForPreview(tester);
    expect(find.text('This font has no 日.'), findsNothing);
  });

  testWidgets('Done with a height that is not a number says so and stays open', (tester) async {
    final controller = await openPanel(tester);

    await tester.enterText(find.byKey(height), '1O');
    await press(tester, find.text('Done'));

    expect(find.text('From 0.001 to 100000'), findsOneWidget);
    expect(controller.textBarTextId, 'text-1');
    expect(server.patches, isEmpty);
  });

  testWidgets('emptied content is left as it was', (tester) async {
    await openPanel(tester);

    await tester.enterText(find.byKey(content), '  ');
    await press(tester, find.text('Done'));
    await tester.pump(SketchController.textPreviewDelay);

    expect(server.patches, isEmpty);
    expect(server.previews, isEmpty);
  });

  testWidgets('Done while another edit is running waits for it and does not put its value back', (tester) async {
    final controller = await openPanel(tester);
    server.patchDelay = const Duration(milliseconds: 200);

    unawaited(controller.setTextFields('text-1', {'size': 31.0})); // what a resize drop does
    await tester.pump(const Duration(milliseconds: 50));
    expect(controller.busy, isTrue);
    await tester.enterText(find.byKey(content), 'M10');
    await tester.tap(find.text('Done'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(server.patches, [
      {'size': 31.0},
      {'content': 'M10'},
    ]);
  });

  testWidgets('a size changed behind the panel is shown in it, and Done does not put the old one back', (tester) async {
    final controller = await openPanel(tester);
    await tester.enterText(find.byKey(height), '20');
    await tester.enterText(find.byKey(content), 'M10');
    await waitForPreview(tester);

    await controller.setTextFields('text-1', {'size': 31.0}); // what the resize handle or an undo does
    await tester.pump(); // the panel takes the new size over, and asks for its preview again
    await waitForPreview(tester);

    expect(find.text('31.0'), findsOneWidget);
    expect(server.previews.last['size'], 31.0);
    expect(server.previews.last['content'], 'M10');
    await press(tester, find.text('Done'));
    expect(server.patches, [
      {'size': 31.0},
      {'content': 'M10'},
    ]);
  });

  testWidgets('opening the panel again on the same text keeps what is not yet saved', (tester) async {
    final controller = await openPanel(tester);
    await tester.enterText(find.byKey(content), 'ABCD');
    await waitForPreview(tester);

    controller.openTextBar('text-1'); // the ribbon's Edit Text
    await tester.pumpAndSettle();

    expect(drawnWidth(controller), 48);
  });

  testWidgets('a preview waits while the anchor is being dragged', (tester) async {
    final controller = await openPanel(tester);
    await tester.enterText(find.byKey(content), 'ABCD');
    expect(controller.beginPointDrag('anchor-1', originX: 0, originY: 0), isTrue);
    await tester.pump(SketchController.textPreviewDelay);
    expect(server.previews, isEmpty);

    await controller.dropGrabbedEntity();
    await waitForPreview(tester);

    expect(server.previews, hasLength(1));
  });

  testWidgets('a preview that did not get through is asked again, even for the same fields', (tester) async {
    await openPanel(tester);
    server.previewFails = true;
    await press(tester, find.byTooltip('Align centre'));
    await waitForPreview(tester);
    expect(find.textContaining('no network'), findsOneWidget);

    await tester.enterText(find.byKey(height), '12'); // the same size: the same fields as before
    await waitForPreview(tester);

    expect(server.previews, hasLength(2));
    expect(find.textContaining('no network'), findsNothing);
  });

  testWidgets('Cancel is off while Done is saving', (tester) async {
    await openPanel(tester);
    server.patchDelay = const Duration(milliseconds: 200);
    await tester.enterText(find.byKey(content), 'M10');
    await tester.tap(find.text('Done'));
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Cancel')).onPressed, isNull);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(server.patches, hasLength(1));
  });

  group('Follow a curve', () {
    const follow = Key('textValueBarFollowCurve');

    Future<SketchController> openWithCurves(WidgetTester tester) async {
      final controller = await openPanel(tester);
      controller.points.addAll({
        for (final (id, x) in [('a', 0.0), ('b', 40.0), ('c', 80.0)]) id: SketchPointView(id: id, x: x, y: 50),
      });
      controller.lines.addAll({
        'ab': const SketchLineView(id: 'ab', startPointId: 'a', endPointId: 'b'),
        'bc': const SketchLineView(id: 'bc', startPointId: 'b', endPointId: 'c'),
      });
      return controller;
    }

    testWidgets('curves tapped are drawn, and saved by Done with the rest', (tester) async {
      final controller = await openWithCurves(tester);
      await press(tester, find.byKey(const Key('textValueBarMore')));
      await press(tester, find.byKey(const Key('textValueBarMirrored')));
      expect(find.text('Reversed'), findsNothing);

      await press(tester, find.byKey(follow));
      await controller.handleCanvasTap(20, 50, 2);
      await controller.handleCanvasTap(60, 50, 2);
      await waitForPreview(tester);

      expect(find.text('Follows 2 curves'), findsOneWidget);
      expect(find.byKey(rotation), findsNothing);
      expect(find.byKey(const Key('textValueBarMirrored')), findsNothing);
      expect(server.previews.last, containsPair('path_entity_ids', ['ab', 'bc']));
      expect(server.previews.last, containsPair('mirrored', false));
      expect(server.patches, isEmpty);

      await press(tester, find.byKey(const Key('textValueBarPathReversed')));
      await press(tester, find.byKey(const Key('textValueBarPathSpread')));
      await press(tester, find.text('Done'));

      expect(server.patches.first, {
        'path_entity_ids': ['ab', 'bc'],
        'path_reversed': true,
        'path_spread': true,
      });
      expect(controller.isPickingTextPath, isFalse);
      expect(controller.textBarTextId, isNull);
    });

    testWidgets('what is left in the Rotation field does not hold Done back once the field is gone', (tester) async {
      final controller = await openWithCurves(tester);
      await press(tester, find.byKey(const Key('textValueBarMore')));
      await tester.enterText(find.byKey(rotation), '');
      await press(tester, find.text('Done'));
      expect(controller.textBarTextId, isNotNull, reason: 'the field is shown, and says what is wrong');

      await press(tester, find.byKey(follow));
      await controller.handleCanvasTap(20, 50, 2);
      await waitForPreview(tester);
      expect(find.byKey(rotation), findsNothing);
      await press(tester, find.text('Done'));

      expect(server.patches.first, containsPair('path_entity_ids', ['ab']));
      expect(controller.textBarTextId, isNull);
    });

    testWidgets('taking every curve off makes it straight again', (tester) async {
      final controller = await openWithCurves(tester);
      await press(tester, find.byKey(follow));
      await controller.handleCanvasTap(20, 50, 2);
      await tester.pumpAndSettle();
      await press(tester, find.byKey(const Key('textValueBarPathReversed')));
      await controller.handleCanvasTap(20, 50, 2);
      await tester.pumpAndSettle();

      expect(find.text('Follow a curve'), findsOneWidget);
      expect(find.byKey(const Key('textValueBarPathReversed')), findsNothing);
      await press(tester, find.byKey(follow)); // done choosing
      expect(controller.isPickingTextPath, isFalse);
      await press(tester, find.text('Done'));
      expect(server.patches, isEmpty);
    });

    testWidgets('Cancel ends the choosing and saves nothing', (tester) async {
      final controller = await openWithCurves(tester);
      await press(tester, find.byKey(follow));
      await controller.handleCanvasTap(20, 50, 2);
      await tester.pumpAndSettle();

      await press(tester, find.text('Cancel'));

      expect(controller.isPickingTextPath, isFalse);
      expect(server.patches, isEmpty);
    });

    testWidgets('a curve chosen and then deleted is no choice', (tester) async {
      final controller = await openWithCurves(tester);
      await press(tester, find.byKey(follow));
      await controller.handleCanvasTap(20, 50, 2);
      controller.lines.remove('ab');
      await press(tester, find.byKey(follow));

      expect(find.text('Follow a curve'), findsOneWidget);
      await press(tester, find.text('Done'));
      expect(server.patches, isEmpty);
    });
  });

  testWidgets('fits a phone 360 wide, with More and the fonts open', (tester) async {
    await openPanel(tester, size: const Size(360, 640));
    Future<void> show(Key key) async {
      await tester.ensureVisible(find.byKey(key));
      await tester.pumpAndSettle();
      await press(tester, find.byKey(key));
    }

    await show(const Key('textValueBarMore'));
    await show(const Key('textValueBarFontCollapsed'));

    expect(tester.takeException(), isNull);
  });
}
