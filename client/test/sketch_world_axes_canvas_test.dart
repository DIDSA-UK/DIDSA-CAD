// O2 (docs/origin-scope.md section 5.4): the canvas draws a sketch's world axis lines infinite and dashed, in the axis colours,
// and never draws their tips.
//
// A fake API answers the sketch create with `world_axis_lines` (as the real backend's sketch response carries them); the test
// then gives the controller the origin, the two tips and the two locked construction Lines an XY sketch has.
//
// Not verifiable here: how the lines read on a device.
import 'dart:convert';

import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch/sketch_canvas.dart';
import 'package:didsa_cad_client/sketch/sketch_controller.dart';
import 'package:didsa_cad_client/viewport3d/triad.dart' show triadColorX, triadColorY;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response _handle(http.Request request) {
  final path = request.url.path;
  if (path == '/sketch/sketches' && request.method == 'POST') {
    return http.Response(
      jsonEncode({
        'id': 'sketch-1',
        'plane': 'XY',
        'origin_point_id': 'origin',
        'world_axis_lines': {'x': 'x-line', 'y': 'y-line'},
      }),
      201,
    );
  }
  return http.Response('not found: ${request.method} $path', 404);
}

Future<SketchController> _xySketch() async {
  final controller = SketchController(api: SketchApiClient(httpClient: MockClient((r) async => _handle(r))));
  await controller.ensureSketch();
  controller.points
    ..['origin'] = const SketchPointView(id: 'origin', x: 0, y: 0)
    ..['x-tip'] = const SketchPointView(id: 'x-tip', x: 10, y: 0)
    ..['y-tip'] = const SketchPointView(id: 'y-tip', x: 0, y: 10);
  controller.lines
    ..['x-line'] = SketchLineView(id: 'x-line', startPointId: 'origin', endPointId: 'x-tip', construction: true)
    ..['y-line'] = SketchLineView(id: 'y-line', startPointId: 'origin', endPointId: 'y-tip', construction: true);
  return controller;
}

void main() {
  final sketchPainter = find.byWidgetPredicate((w) => w is CustomPaint && '${w.painter.runtimeType}' == '_SketchPainter');

  Future<void> pumpCanvas(WidgetTester tester, SketchController c) async {
    await tester.pumpWidget(MaterialApp(home: SizedBox(width: 800, height: 600, child: SketchCanvas(controller: c))));
    await tester.pump();
  }

  testWidgets('the X and Y axis lines are painted dashed in the axis colours, across the whole canvas', (tester) async {
    final c = (await tester.runAsync(_xySketch))!;
    expect(c.worldAxisLines, {'x': 'x-line', 'y': 'y-line'});
    await pumpCanvas(tester, c);
    expect(sketchPainter, findsOneWidget);
    // The origin is at (400, 300) and 10 mm is 200 px. Dashes in the X colour lie on y = 300 well left of the canvas and well
    // right of the tip (x = 600); dashes in the Y colour lie on x = 400 above the tip (y = 100) and below the canvas.
    bool xDash(Offset p1, Offset p2) => (p1.dy - 300).abs() < 1e-6 && (p2.dy - 300).abs() < 1e-6;
    bool yDash(Offset p1, Offset p2) => (p1.dx - 400).abs() < 1e-6 && (p2.dx - 400).abs() < 1e-6;
    final xSegments = <(Offset, Offset)>[];
    final ySegments = <(Offset, Offset)>[];
    expect(
      tester.renderObject(sketchPainter),
      paints
        ..everything((method, arguments) {
          if (method != #drawLine) return true;
          final p1 = arguments[0] as Offset;
          final p2 = arguments[1] as Offset;
          final paint = arguments[2] as Paint;
          if (paint.color.toARGB32() == triadColorX.toARGB32() && xDash(p1, p2)) xSegments.add((p1, p2));
          if (paint.color.toARGB32() == triadColorY.toARGB32() && yDash(p1, p2)) ySegments.add((p1, p2));
          return true;
        }),
    );
    final xs = [for (final s in xSegments) ...[s.$1.dx, s.$2.dx]];
    final minX = xs.reduce((a, b) => a < b ? a : b);
    final maxX = xs.reduce((a, b) => a > b ? a : b);
    expect(minX, lessThan(0), reason: 'the X axis reaches past the left edge');
    expect(maxX, greaterThan(800), reason: 'and past the right edge, far beyond its tip at 600');
    final ys = [for (final s in ySegments) ...[s.$1.dy, s.$2.dy]];
    expect(ys.reduce((a, b) => a < b ? a : b), lessThan(0));
    expect(ys.reduce((a, b) => a > b ? a : b), greaterThan(600));
    // Dashed: many short segments, not one stroke.
    expect(xSegments.length, greaterThan(20));
    expect(xSegments.every((s) => (s.$2 - s.$1).distance <= 6.0 + 1e-6), isTrue);
  });

  testWidgets('no point marker is painted at a tip (a free Point beside them is)', (tester) async {
    final c = (await tester.runAsync(_xySketch))!;
    c.points['free'] = const SketchPointView(id: 'free', x: 5, y: -5);
    await pumpCanvas(tester, c);
    final tipCentres = [const Offset(600, 300), const Offset(400, 100)];
    const freeCentre = Offset(500, 400);
    var tipMarkers = 0;
    var freeMarkers = 0;
    expect(
      tester.renderObject(sketchPainter),
      paints
        ..everything((method, arguments) {
          if (method == #drawCircle && tipCentres.any((t) => ((arguments[0] as Offset) - t).distance < 1e-6)) tipMarkers++;
          if (method == #drawRect && tipCentres.any((t) => ((arguments[0] as Rect).center - t).distance < 1e-6)) tipMarkers++;
          if (method == #drawCircle && ((arguments[0] as Offset) - freeCentre).distance < 1e-6) freeMarkers++;
          return true;
        }),
    );
    expect(freeMarkers, greaterThan(0), reason: 'the check would see a marker');
    expect(tipMarkers, 0);
  });
}
