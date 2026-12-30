import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch/sketch_canvas.dart';
import 'package:didsa_cad_client/sketch/sketch_controller.dart';

/// Desktop input (`docs/desktop-input-scope.md`): with a mouse, pressing on a
/// sketch entity and dragging moves it and releasing drops it - no Drag
/// toggle, no click-move-click. A touch keeps the toggle.
class _DragRecorder extends SketchController {
  _DragRecorder() : super(api: SketchApiClient(httpClient: MockClient((request) async => http.Response('not found', 404))));

  bool grabbed = false;
  final grabs = <String>[];
  final moves = <(double, double)>[];
  int drops = 0;

  @override
  bool get isEntityGrabbed => grabbed;

  @override
  SketchSelection? dragGrabTargetAt(double x, double y, double radius) =>
      mode == SketchMode.select ? const SketchSelection(kind: SelectionKind.point, id: 'p0') : null;

  @override
  bool beginPointDrag(String pointId, {double? originX, double? originY}) {
    grabs.add(pointId);
    grabbed = true;
    return true;
  }

  @override
  Future<void> updateGrabbedPosition(double x, double y) async => moves.add((x, y));

  @override
  Future<void> dropGrabbedEntity() async {
    drops++;
    grabbed = false;
  }
}

Future<_DragRecorder> _pump(WidgetTester tester) async {
  final controller = _DragRecorder();
  controller.points['p0'] = const SketchPointView(id: 'p0', x: 0, y: 0);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: SizedBox(width: 400, height: 400, child: SketchCanvas(controller: controller))),
    ),
  );
  await tester.pump();
  return controller;
}

/// A selected Text of two "letters" with a gap between, on the real hit-testing; only the drags themselves are recorded.
class _TextDragRecorder extends SketchController {
  _TextDragRecorder() : super(api: SketchApiClient(httpClient: MockClient((request) async => http.Response('not found', 404))));

  final grabs = <String>[];
  int clicks = 0;

  @override
  bool get isUnderConstrained => true;

  @override
  Future<void> handleCanvasTap(double sketchX, double sketchY, [double? hitRadius]) async => clicks++;

  @override
  bool beginPointDrag(String pointId, {double? originX, double? originY}) {
    grabs.add('move $pointId');
    return true;
  }

  @override
  bool beginTextResizeDrag(String textId, double cursorX, double cursorY) {
    grabs.add('resize $textId');
    return true;
  }
}

/// The canvas with that Text selected, its anchor at the sketch's origin, its box 100 by 40 pixels up and to the right.
Future<(_TextDragRecorder, Offset Function(double, double))> _pumpText(WidgetTester tester) async {
  final controller = _TextDragRecorder();
  controller.points['anchor'] = const SketchPointView(id: 'anchor', x: 0, y: 0);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: SizedBox(width: 400, height: 400, child: SketchCanvas(controller: controller))),
    ),
  );
  await tester.pump();
  // Where the sketch's origin is on the screen, and how big a pixel is, as the cursor reports them.
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: Offset.zero);
  await mouse.moveTo(const Offset(200, 200));
  final (x0, y0) = (controller.cursorX, controller.cursorY);
  await mouse.moveTo(const Offset(300, 200));
  final unit = (controller.cursorX - x0) / 100;
  await mouse.removePointer();
  final origin = Offset(200 - x0 / unit, 200 + y0 / unit);
  Offset screen(double right, double up) => origin + Offset(right, -up);

  SketchTextContourOffsets letter(double left) => SketchTextContourOffsets(
        outer: [(left * unit, 0), ((left + 20) * unit, 0), ((left + 20) * unit, 40 * unit), (left * unit, 40 * unit)],
      );
  controller.texts['text'] = SketchTextView(
    id: 'text',
    anchorPointId: 'anchor',
    fields: const TextFields(content: 'I I'),
    outline: SketchTextOutline(
      contours: [letter(0), letter(80)],
      box: [(0, 0), (100 * unit, 0), (100 * unit, 40 * unit), (0, 40 * unit)],
    ),
  );
  controller.selectEntity(const SketchSelection(kind: SelectionKind.text, id: 'text'));
  await tester.pump();
  return (controller, screen);
}

Future<void> _mouseDrag(WidgetTester tester, Offset from, Offset by) async {
  final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await gesture.addPointer(location: from);
  await gesture.down(from);
  await tester.pump();
  await gesture.moveBy(by);
  await tester.pump();
  await gesture.up();
  await gesture.removePointer();
  await tester.pump();
}

void main() {
  testWidgets('a mouse drag from the move handle between letters moves the selected Text', (tester) async {
    final (controller, screen) = await _pumpText(tester);

    await _mouseDrag(tester, screen(50, 20), const Offset(40, 0));

    expect(controller.grabs, ['move anchor']);
    expect(controller.clicks, 0); // the drag was not taken for a click too
  });

  testWidgets('a mouse drag from the resize handle resizes the selected Text', (tester) async {
    final (controller, screen) = await _pumpText(tester);

    await _mouseDrag(tester, screen(100, 40), const Offset(40, -16));

    expect(controller.grabs, ['resize text']);
    expect(controller.clicks, 0);
  });

  testWidgets('a mouse click on the move handle between letters is still a click, on release', (tester) async {
    final (controller, screen) = await _pumpText(tester);
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: screen(50, 20));
    await gesture.down(screen(50, 20));
    await tester.pump();
    expect(controller.clicks, 0);

    await gesture.up();
    await tester.pump();

    expect(controller.clicks, 1);
    expect(controller.grabs, isEmpty);
  });

  testWidgets('a mouse press-and-drag picks the entity up, moves it, and the release drops it', (tester) async {
    final controller = await _pump(tester);
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: const Offset(200, 200));
    await gesture.down(const Offset(200, 200));
    await tester.pump();
    expect(controller.grabs, isEmpty, reason: 'a bare press is a select click, not a grab');

    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(controller.grabs, ['p0']);
    expect(controller.moves, isNotEmpty);
    expect(controller.grabbed, isTrue);

    await gesture.up();
    await tester.pump();
    expect(controller.drops, 1);
    expect(controller.grabbed, isFalse);
  });

  testWidgets('a mouse click without movement grabs nothing', (tester) async {
    final controller = await _pump(tester);
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: const Offset(200, 200));
    await gesture.down(const Offset(200, 200));
    await gesture.moveBy(const Offset(2, 1));
    await gesture.up();
    await tester.pump();
    expect(controller.grabs, isEmpty);
    expect(controller.drops, 0);
  });

  testWidgets('with drag mode on, a mouse click does not pick up (click-move-click is touch only)', (tester) async {
    final controller = await _pump(tester);
    controller.toggleDragMode();
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: const Offset(200, 200));
    await gesture.down(const Offset(200, 200));
    await gesture.up();
    await tester.pump();
    expect(controller.grabs, isEmpty);
    expect(controller.grabbed, isFalse);
  });

  testWidgets('with drag mode on, a touch tap still picks up', (tester) async {
    final controller = await _pump(tester);
    controller.toggleDragMode();
    final gesture = await tester.startGesture(const Offset(200, 200), kind: PointerDeviceKind.touch);
    await gesture.up();
    await tester.pump();
    expect(controller.grabs, ['p0']);
    expect(controller.grabbed, isTrue);
  });

  testWidgets('with drag mode on, a touch tap that chooses the curve of a text picks nothing up', (tester) async {
    final controller = await _pump(tester);
    controller.toggleDragMode();
    controller.beginTextPathPick(const [], (_) {});
    final gesture = await tester.startGesture(const Offset(200, 200), kind: PointerDeviceKind.touch);
    await gesture.up();
    await tester.pump();
    expect(controller.grabs, isEmpty);
    expect(controller.grabbed, isFalse);
  });
}
