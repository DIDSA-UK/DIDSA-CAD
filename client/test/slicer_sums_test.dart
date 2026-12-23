// The slicer's sums: the plate's grid and camera, units and the file sent, walls, times, names, costs and searching.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:didsa_cad_client/mesh_viewer/mesh_data.dart';
import 'package:didsa_cad_client/slicer/plate_geometry.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_format.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'support/fake_slicer.dart';

List<PlatePoint> _points(List<List<double>> from) => [for (final p in from) (x: p[0], y: p[1])];

double _length(PlateLine l) => math.sqrt(math.pow(l.b.x - l.a.x, 2) + math.pow(l.b.y - l.a.y, 2));

void main() {
  group('the grid', () {
    test('square: every 10 mm, right across, not along the edges', () {
      final lines = plateGrid(_points([[0, 0], [220, 0], [220, 100], [0, 100]]));
      expect(lines.where((l) => l.a.x == l.b.x), hasLength(21));
      expect(lines.where((l) => l.a.y == l.b.y), hasLength(9));
      expect(lines.where((l) => l.a.x == l.b.x).map(_length), everyElement(closeTo(100, 1e-9)));
    });

    test('round: every line ends on the edge', () {
      final lines = plateGrid(_points(circle(100, corners: 72)));
      expect(lines, hasLength(38));
      for (final l in lines) {
        for (final end in [l.a, l.b]) {
          expect(math.sqrt(end.x * end.x + end.y * end.y), inInclusiveRange(99.8, 100.001));
        }
      }
    });

    test('a plate with a bite out of it: lines stop at the bite', () {
      final lines = plateGrid(_points([[0, 0], [100, 0], [100, 100], [60, 100], [60, 50], [40, 50], [40, 100], [0, 100]]));
      final across = lines.where((l) => l.a.y == l.b.y && l.a.y == 80).toList();
      expect(across.map(_length), [40, 40]);
      expect(lines.singleWhere((l) => l.a.x == l.b.x && l.a.x == 50), (a: (x: 50.0, y: 0.0), b: (x: 50.0, y: 50.0)));
    });

    test('a plate that does not start at zero keeps its lines on whole tens', () {
      final lines = plateGrid(_points([[18, 38], [218, 38], [218, 238], [18, 238]]));
      expect(lines.where((l) => l.a.x == l.b.x).map((l) => l.a.x).first, 20);
    });
  });

  group('the view', () {
    const size = Size(400, 500);
    final plate = PlateBounds.of(_points([[0, 0], [220, 0], [220, 220], [0, 220]]));

    test('the whole plate is in the picture, front edge lowest, left on the left, in any shape of window', () {
      for (final size in const [Size(400, 500), Size(360, 200), Size(1000, 700)]) {
        final camera = PlateCamera()..showPlate(plate, 250, size);
        final to = PlateProjector(camera.orbit, size);
        final corners = [for (final p in [[0.0, 0.0], [220.0, 0.0], [220.0, 220.0], [0.0, 220.0]]) to.point(vm.Vector3(p[0], p[1], 0))!];
        for (final c in corners) {
          expect((Offset.zero & size).contains(c), isTrue, reason: '$c in $size');
        }
        final front = (corners[0].dy + corners[1].dy) / 2, back = (corners[2].dy + corners[3].dy) / 2;
        expect(front, greaterThan(back));
        expect(corners[0].dx, lessThan(corners[1].dx));
        final low = to.point(vm.Vector3(110, 110, 0))!, high = to.point(vm.Vector3(110, 110, 50))!;
        expect(high.dy, lessThan(low.dy), reason: 'up is up');
        expect(high.dx, closeTo(low.dx, 1), reason: 'and upright');
      }
    });

    test('it tilts from the edge to straight down and never shows the underside', () {
      final camera = PlateCamera()..showPlate(plate, 250, size);
      camera.turnBy(0, -10000);
      expect(camera.orbit.position.z, greaterThan(0));
      camera.turnBy(300, 10000);
      expect(camera.tilt, PlateCamera.maxTilt);
      expect(camera.orbit.position.x, closeTo(110, 1e-3));
      final to = PlateProjector(camera.orbit, size);
      expect(to.point(vm.Vector3(0, 0, 0)), isNotNull);
      camera.showPlate(plate, 250, size, fromFront: true);
      expect(camera.tilt, lessThan(1));
    });

    test('what is behind the camera is cut away, not folded back in', () {
      final camera = PlateCamera()..showPlate(plate, 250, size);
      camera.turnBy(0, -40);
      camera.orbit.distance = 30;
      final to = PlateProjector(camera.orbit, size);
      final behind = camera.orbit.position + (camera.orbit.position - camera.orbit.target) * 3.0;
      expect(to.point(behind), isNull);
      expect(to.line(behind, behind + vm.Vector3(0, 0, 1)), isNull);
      final cut = to.line(camera.orbit.target, behind);
      expect(cut, isNotNull);
      expect(cut!.$1.dx, closeTo(200, 1));
      expect(to.polygon([behind, behind + vm.Vector3(1, 0, 0), behind + vm.Vector3(0, 1, 0)]), isEmpty);
    });

    test('the height limit shows only when a part gets near it', () {
      expect(showsHeightLimit(100, 250), isFalse);
      expect(showsHeightLimit(210, 250), isTrue);
    });
  });

  group('opening a file', () {
    late Directory folder;
    setUp(() => folder = Directory.systemTemp.createTempSync('slicer-part-'));
    tearDown(() => folder.deleteSync(recursive: true));

    LoadedModel load(String name, List<int> bytes, {ModelUnit? unit, int maxDrawn = 1 << 30}) {
      final extension = name.split('.').last;
      final file = File('${folder.path}/$name')..writeAsBytesSync(bytes);
      return loadModelHere(path: file.path, name: name, extension: extension, unit: unit ?? usualUnit(extension), folder: folder, maxDrawnTriangles: maxDrawn);
    }

    test('the full mesh is sent, however few triangles are drawn', () {
      final many = Float32List.fromList([for (var i = 0; i < 50; i++) ...boxPositions(10, 10, 10, at: [i * 12.0, 0, 0])]);
      final model = load('many.stl', encodeSliceStl(many), maxDrawn: 100);
      expect(model.mesh.triangleCount, lessThanOrEqualTo(100));
      final sent = decodeStl(model.stl.readAsBytesSync());
      expect(sent.triangleCount, 600);
      expect(sent.positions, many);
      expect(model.max.x, 49 * 12 + 10);
    });

    test('STL, OBJ and PLY are taken as millimetres, as they stand', () {
      const obj = 'v 0 0 0\nv 30 0 0\nv 0 20 0\nv 0 0 10\nf 1 3 2\nf 1 2 4\nf 1 4 3\nf 2 3 4\n';
      const ply = 'ply\nformat ascii 1.0\nelement vertex 4\nproperty float x\nproperty float y\nproperty float z\nelement face 4\n'
          'property list uchar int vertex_indices\nend_header\n0 0 0\n30 0 0\n0 20 0\n0 0 10\n3 0 2 1\n3 0 1 3\n3 0 3 2\n3 1 2 3\n';
      for (final model in [load('a.stl', boxStl(30, 20, 10)), load('a.obj', utf8.encode(obj)), load('a.ply', utf8.encode(ply))]) {
        expect(formatSize(model.size), '30 × 20 × 10 mm', reason: model.name);
      }
    });

    test('glTF is in metres with y up: turned upright, not mirrored', () {
      // 0.03 wide, 0.01 up, 0.02 towards the viewer.
      final mesh = DecodedMesh(positions: boxPositions(0.03, 0.01, 0.02), normals: Float32List(108), uvs: Float32List(72));
      final model = load('a.glb', encodeMeshAsGlb(mesh));
      expect(formatSize(model.size), '30 × 20 × 10 mm');
      expect(model.min.z, closeTo(0, 1e-6));
      expect(model.max.y, closeTo(0, 1e-6), reason: "towards the viewer is the front");
      double volume(Float32List p) {
        var sum = 0.0;
        for (var i = 0; i < p.length; i += 9) {
          sum += vm.Vector3(p[i], p[i + 1], p[i + 2]).dot(vm.Vector3(p[i + 3], p[i + 4], p[i + 5]).cross(vm.Vector3(p[i + 6], p[i + 7], p[i + 8]))) / 6;
        }
        return sum;
      }

      expect(volume(decodeStl(model.stl.readAsBytesSync()).positions), closeTo(6000, 0.1));
    });

    test('other units', () {
      expect(load('a.stl', boxStl(2, 1, 1), unit: ModelUnit.inches).size.x, closeTo(50.8, 1e-4));
      expect(load('a.stl', boxStl(0.05, 0.01, 0.01), unit: ModelUnit.metres).size.x, closeTo(50, 1e-4));
    });

    test('which sizes look wrong', () {
      expect(sizeLooksWrong(vm.Vector3(0.06, 0.04, 0.04)), isTrue);
      expect(sizeLooksWrong(vm.Vector3(1, 0.1, 0.1)), isFalse);
      expect(sizeLooksWrong(vm.Vector3(20, 1000, 20)), isFalse);
      expect(sizeLooksWrong(vm.Vector3(20, 1001, 20)), isTrue);
    });

    test('what is written is the same whichever way the file is read, and carries nothing else from it', () {
      final own = boxStl(30, 20, 10);
      final odd = Uint8List.fromList(own)
        ..setAll(0, 'solid misleading'.codeUnits)
        ..fillRange(84, 96, 7)
        ..setAll(84 + 48, [1, 2]);
      expect(load('odd.stl', odd).stl.readAsBytesSync(), own);
      final text = StringBuffer('solid box\n');
      final p = boxPositions(30, 20, 10);
      for (var t = 0; t < p.length; t += 9) {
        text.writeln('facet normal 0 0 0\nouter loop');
        for (var i = t; i < t + 9; i += 3) {
          text.writeln('vertex ${p[i]} ${p[i + 1]} ${p[i + 2]}');
        }
        text.writeln('endloop\nendfacet');
      }
      text.writeln('endsolid box');
      expect(load('text.stl', utf8.encode('$text')).stl.readAsBytesSync(), own);
    });

    test('a mesh longer than one written piece arrives whole', () {
      final text = StringBuffer();
      for (var i = 0; i < 9000; i++) {
        text.write('v $i 0 0\nv $i 1 0\nv $i 0 1\n');
      }
      for (var i = 0; i < 54000; i++) {
        final v = (i % 9000) * 3;
        text.write('f ${v + 1} ${v + 2} ${v + 3}\n');
      }
      final sent = decodeStl(load('many.obj', utf8.encode('$text')).stl.readAsBytesSync());
      expect(sent.triangleCount, 54000);
      expect(sent.positions[53999 * 9], 8999);
    });

    test('a damaged file is refused', () {
      final bad = boxPositions(1, 1, 1)..[4] = double.nan;
      expect(() => load('bad.stl', encodeSliceStl(bad)), throwsA(isA<MeshImportError>()));
      expect(() => load('none.stl', encodeSliceStl(Float32List(0))), throwsA(isA<MeshImportError>()));
    });
  });

  test('wall thickness to walls and back', () {
    for (var walls = 1; walls <= 10; walls++) {
      expect(mmToWalls(wallsToMm(walls, 0.42), 0.42), walls);
      expect(mmToWalls(double.parse(formatNumber(wallsToMm(walls, 0.42))), 0.42), walls, reason: 'as shown');
    }
    expect(mmToWalls(1.2, 0.42), 3);
    expect(mmToWalls(0, 0.42), 1);
    expect(mmToWalls(99, 0.42), 10);
  });

  test('times', () {
    expect([20.0, 45 * 60.0, 3600.0, 9600.0, 3 * 3600 + 300.0, 47.5 * 3600, 48 * 3600.0, 76 * 3600.0].map(formatPrintTime), ['1 min', '45 min', '1 h', '2 h 40', '3 h 05', '47 h 30', '2 d', '3 d 4 h']);
    final now = DateTime(2026, 12, 22, 16, 40);
    expect(formatFinish(9600, now), '19:20');
    expect(formatFinish(14 * 3600, now), '06:40 tomorrow');
    expect(formatFinish(48 * 3600, now), '16:40 on Thursday');
    expect(formatFinish(8 * 24 * 3600, now), '16:40 on 30 Dec');
  });

  test('numbers and costs', () {
    expect([0.2, 15.0, 100.0, 1.275, 0.0].map(formatNumber), ['0.2', '15', '100', '1.28', '0']);
    expect(parseNumber(' 0,28 '), 0.28);
    expect(parseNumber('NaN'), isNull);
    expect(parseNumber('x'), isNull);
    expect(formatCost(19.3, 20, '£'), '£0.39');
    expect(formatCost(1000, 200, 'kr'), '200.00 kr');
    expect(formatCost(1000, 20, ''), '20.00');
  });

  test('file names a card can take', () {
    expect(gcodeFileName('bracket.stl'), 'bracket.gcode');
    expect(gcodeFileName('Støtte (v2) – final.3.stl'), 'St-tte-v2-final-3.gcode');
    expect(gcodeFileName('a very long name for a small part.stl'), 'a-very-long-name-for.gcode');
    expect(gcodeFileName('部品.stl'), 'part.gcode');
    expect(gcodeFileName(''), 'part.gcode');
  });

  test('a shared file is kept after the screen is gone, and old ones are cleared', () async {
    final temporary = Directory.systemTemp.createTempSync('slicer-share-');
    final ours = Directory('${temporary.path}/ours')..createSync();
    File make() => File('${ours.path}/a.gcode')..writeAsStringSync('G28');
    final now = DateTime.now();
    final first = await keepForSharing(make(), 'a.gcode', temporary, now);
    final second = await keepForSharing(make(), 'a.gcode', temporary, now);
    ours.deleteSync(recursive: true);
    expect([first.readAsStringSync(), second.readAsStringSync()], ['G28', 'G28']);
    expect(first.path, endsWith('a.gcode'));
    ours.createSync();
    final third = await keepForSharing(make(), 'a.gcode', temporary, now.add(const Duration(days: 2)));
    expect([first.existsSync(), second.existsSync(), third.existsSync()], [false, false, true]);
    ours.deleteSync(recursive: true);
    final others = Directory('${temporary.path}/didsa-slicer-12-abc')..createSync();
    await clearOldSlicerFiles(temporary, now.add(const Duration(days: 9)));
    expect(temporary.listSync().map((f) => f.path), [others.path], reason: "the server's folder is not ours to clear");
    temporary.deleteSync(recursive: true);
  });

  test('printer names without the nozzle', () {
    expect(printerDisplayName('Acme Boxy 0.6 nozzle'), 'Acme Boxy');
    expect(printerDisplayName('Acme Two (0.2 nozzle)'), 'Acme Two');
    expect(printerDisplayName('Acme Nozzle Three'), 'Acme Nozzle Three');
  });

  test('searching takes the words in any order and forgives dashes and spaces', () {
    const all = ['Creality Ender-3 V2 Neo 0.4 nozzle', 'Creality Ender-3 V2 0.4 nozzle', 'Acme Boxy 0.6 nozzle'];
    List<String> find(String q) => search(all, q, (s) => s);
    expect(find('neo ender'), [all[0]]);
    expect(find('ender3 0.4'), [all[0], all[1]]);
    expect(find(' '), all);
    expect(find('prusa'), isEmpty);
    expect(find('-'), hasLength(2));
  });

  test('the filament to start with', () {
    const all = [
      Filament(id: '1', name: 'Acme ABS', type: 'ABS'),
      Filament(id: '2', name: 'Acme PLA', type: 'PLA'),
      Filament(id: '3', name: 'Generic PLA', type: 'PLA'),
      Filament(id: '4', name: 'Boxy Generic PLA', type: 'PLA'),
    ];
    expect(bestFilament(all, wanted: '2')!.id, '2');
    expect(bestFilament(all, maker: 'Boxy')!.id, '4');
    expect(bestFilament(all, wanted: 'gone', type: 'ABS')!.id, '1');
    expect(bestFilament(all, type: 'PETG', maker: 'Other')!.id, '3');
    expect(bestFilament(const []), isNull);
    Filament pla(String name) => Filament(id: name, name: name, type: 'PLA');
    expect(bestFilament([pla('Generic PLA Silk'), pla('Generic PLA High Speed'), pla('Generic PLA')])!.name, 'Generic PLA');
    expect(bestFilament([pla('Boxy Generic PLA Silk'), pla('Generic PLA')], maker: 'Boxy')!.name, 'Generic PLA');
    expect(bestFilament([pla('Generic PLA'), pla('Boxy Generic PLA 0.2 nozzle')], maker: 'Boxy')!.name, 'Boxy Generic PLA 0.2 nozzle');
    expect(bestFilament([pla('Acme PLA'), pla('Generic PLA Silk')])!.name, 'Generic PLA Silk');
  });
}
