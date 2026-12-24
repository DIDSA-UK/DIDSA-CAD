// The small pictures of the ways up: the nearest surface is in front, and a very detailed or thinned part is still a solid shape.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/ways_up_sheet.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_slicer.dart';
import 'support/waits.dart';

void main() {
  Placement stand(Float32List mesh) => Placement(tilt: kUpright, foot: footprintOf([mesh], kUpright), x: 100, y: 100);

  /// The part of the picture that is painted, and the shades in it.
  Future<(double, Set<int>)> look(Float32List mesh, Placement at) async {
    final pixels = Uint32List.sublistView(await PictureOf(at).draw(mesh));
    final painted = pixels.where((p) => p != 0);
    return (painted.length / pixels.length, painted.toSet());
  }

  test('a box shows three sides, and nothing from behind', () async {
    final box = boxPositions(30, 20, 10);
    final (share, shades) = await look(box, stand(box));
    expect(share, greaterThan(0.3));
    expect(shades, hasLength(3));
  });

  test('200,000 small triangles, or every second one, look as solid as a box', () async {
    // A dome 40 mm across.
    const around = 500, up = 200;
    List<double> at(int i, int j) {
      final a = 2 * math.pi * i / around, h = math.pi / 2 * j / up;
      return [20 * math.cos(h) * math.cos(a), 20 * math.cos(h) * math.sin(a), 20 * math.sin(h)];
    }

    final all = <double>[
      for (var j = 0; j < up; j++)
        for (var i = 0; i < around; i++) ...[...at(i, j), ...at(i + 1, j), ...at(i + 1, j + 1), ...at(i, j), ...at(i + 1, j + 1), ...at(i, j + 1)],
    ];
    final dome = Float32List.fromList(all);
    final thinned = Float32List.fromList([for (var t = 0; t < dome.length ~/ 9; t += 2) ...dome.sublist(t * 9, t * 9 + 9)]);
    final place = stand(dome);
    final (full, _) = await look(dome, place);
    final (some, _) = await look(thinned, place);
    expect(full, greaterThan(0.2));
    expect(some / full, greaterThan(0.95));
  });

  testWidgets('the picture arrives on the screen', (tester) async {
    final box = boxPositions(30, 20, 10), edge = GlobalKey();
    await tester.pumpWidget(Center(child: SizedBox(width: 200, height: 106, child: RepaintBoundary(key: edge, child: PartPicture(positions: box, placement: stand(box))))));
    Future<int> middle() async => (await tester.runAsync(() async {
          final image = await (edge.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage();
          final bytes = (await image.toByteData())!;
          image.dispose();
          return bytes.getUint8((53 * 200 + 100) * 4);
        }))!;
    final watch = Stopwatch()..start();
    while (watch.elapsed < kPatience && await middle() < 100) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(await middle(), greaterThan(100), reason: 'the grey of the part, not the dark behind it');
    await tester.pumpWidget(const SizedBox());
  });

  test('stops when nobody is looking any more', () async {
    var asked = 0;
    final box = boxPositions(30, 20, 10);
    final many = Float32List.fromList([for (var i = 0; i < 10000; i++) ...box]);
    await PictureOf(stand(box)).draw(many, stop: () => ++asked == 1);
    expect(asked, 1);
  });
}
