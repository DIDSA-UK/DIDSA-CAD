// The slicer screen's code against a REAL backend with OrcaSlicer in it.
//
//   backend/install_orca.sh
//   cd backend && CAD_API_KEY=key ORCA_SLICER_DIR=/opt/orca-slicer python -m uvicorn app.main:app --port 8123
//   cd client && DIDSA_LIVE_SLICER=http://127.0.0.1:8123 DIDSA_LIVE_SLICER_KEY=key flutter test test/live/slicer_live_test.dart
//
// Skipped when DIDSA_LIVE_SLICER is not set. In CI: .github/workflows/client-slicer-live.yml.
// A plain `test()` on purpose: the widget binding blocks real HTTP.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/mesh_viewer/mesh_data.dart' show MeshUpAxis;
import 'package:didsa_cad_client/mesh_viewer/send_mesh.dart';
import 'package:didsa_cad_client/slicer/ai_about_print.dart';
import 'package:didsa_cad_client/slicer/ai_answer.dart';
import 'package:didsa_cad_client/slicer/design_link.dart';
import 'package:didsa_cad_client/slicer/gcode_layers.dart';
import 'package:didsa_cad_client/slicer/incoming.dart';
import 'package:didsa_cad_client/slicer/my_profiles.dart';
import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/place_as.dart';
import 'package:didsa_cad_client/slicer/plate_geometry.dart';
import 'package:didsa_cad_client/slicer/saved_prints.dart';
import 'package:didsa_cad_client/slicer/send_from_design.dart';
import 'package:didsa_cad_client/slicer/setting_table.dart';
import 'package:didsa_cad_client/slicer/slice_runner.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_slicer.dart' show boxPositions;

final String? _server = Platform.environment['DIDSA_LIVE_SLICER'];
final String _key = Platform.environment['DIDSA_LIVE_SLICER_KEY'] ?? '';
final Object _skip = _server == null ? 'DIDSA_LIVE_SLICER is not set' : false;

final File _bracket = File('../backend/tests/data/slicer/bracket.stl');

Float32List _read(File stl) => stlPieces(stl).expand((p) => p).toList().asFloat32();

extension on List<double> {
  Float32List asFloat32() => Float32List.fromList(this);
}

/// A flat shape pulled up: every outline is a list of corners, the first the outside and anticlockwise, any others holes and clockwise. Made of
/// the strips between them, so [outside] and each hole must have as many corners.
Float32List _tube(List<(double, double)> outside, List<(double, double)> inside, double height) {
  final out = <double>[];
  void quad(List<double> a, List<double> b, List<double> c, List<double> d) => out.addAll([...a, ...b, ...c, ...a, ...c, ...d]);
  for (var i = 0; i < outside.length; i++) {
    final j = (i + 1) % outside.length;
    List<double> at((double, double) p, double z) => [p.$1, p.$2, z];
    quad(at(outside[i], height), at(outside[j], height), at(inside[j], height), at(inside[i], height));
    quad(at(outside[j], 0), at(outside[i], 0), at(inside[i], 0), at(inside[j], 0));
    quad(at(outside[i], 0), at(outside[j], 0), at(outside[j], height), at(outside[i], height));
    quad(at(inside[j], 0), at(inside[i], 0), at(inside[i], height), at(inside[j], height));
  }
  return out.asFloat32();
}

List<(double, double)> _round(int corners, double Function(int i) radius) =>
    [for (var i = 0; i < corners; i++) (radius(i) * math.cos(2 * math.pi * i / corners), radius(i) * math.sin(2 * math.pi * i / corners))];

Float32List _ball(double radius, int around, int up) {
  final out = <double>[];
  List<double> at(int i, int j) {
    final a = 2 * math.pi * (i % around) / around, h = math.pi * j / up;
    final r = j == 0 || j == up ? 0.0 : radius * math.sin(h);
    return [r * math.cos(a), r * math.sin(a), -radius * math.cos(h)];
  }

  for (var j = 0; j < up; j++) {
    for (var i = 0; i < around; i++) {
      if (j > 0) out.addAll([...at(i, j), ...at(i + 1, j), ...at(i + 1, j + 1)]);
      if (j < up - 1) out.addAll([...at(i, j), ...at(i + 1, j + 1), ...at(i, j + 1)]);
    }
  }
  return out.asFloat32();
}

void main() {
  final client = http.Client();
  Future<Object?> call(String path, Object? body) async {
    final uri = Uri.parse('$_server/slicer$path');
    final headers = {'X-API-Key': _key};
    final answer = await switch (body) {
      null => client.get(uri, headers: headers),
      final Uint8List stl => client.post(uri, headers: headers, body: stl),
      _ => client.post(uri, headers: {...headers, 'Content-Type': 'application/json'}, body: jsonEncode(body)),
    };
    return jsonDecode(utf8.decode(answer.bodyBytes));
  }

  test('parts in random places: never fine here and refused there', () async {
    final random = math.Random(int.parse(Platform.environment['DIDSA_LIVE_SEED'] ?? '1'));
    final printers = await call('/printers', null) as List;
    final printer = (printers.firstWhere((p) => (p as Map)['name'] == 'Creality CR-10 V2 0.4 nozzle') as Map)['id'];
    // A frame, a star, a bracket, a box, and a ball too detailed to keep its own triangles.
    final meshes = {
      'frame': _tube([(-30, -30), (30, -30), (30, 30), (-30, 30)], [(-24, -24), (24, -24), (24, 24), (-24, 24)], 8),
      'star': _tube(_round(16, (i) => i.isEven ? 25 : 12), _round(16, (_) => 6), 5),
      'bracket': _read(_bracket),
      'box': boxPositions(20, 12, 10),
      'ball': _ball(18, 240, 120),
    };
    final ids = {for (final e in meshes.entries) e.key: (await call('/models', encodeSliceStl(e.value)) as Map)['model_id']};
    final tilts = <Turn3>[
      kUpright,
      [1, 0, 0, 0, 0, -1, 0, 1, 0],
      [0.6, 0, 0.8, 0, 1, 0, -0.8, 0, 0.6],
    ];
    final names = meshes.keys.toList();
    var refused = 0, both = 0;
    const pushes = [0.001, -0.03, -0.06, -0.11, -0.3, 0.5, -8.0];
    final strict = {for (final by in pushes) by: 0};
    final tries = int.parse(Platform.environment['DIDSA_LIVE_TRIES'] ?? '400');
    for (var i = 0; i < tries; i++) {
      Placement stand(String name, double x, double y) {
        final tilt = tilts[random.nextInt(3)], scale = random.nextBool() ? 1.0 : 0.5 + random.nextDouble(), mirrored = random.nextBool();
        return Placement(
          tilt: tilt,
          foot: footprintOf([meshes[name]!], tilt, scale: scale, mirrored: mirrored),
          x: x,
          y: y,
          turn: random.nextBool() ? 90.0 * random.nextInt(4) : random.nextDouble() * 360,
          scale: scale,
          mirrored: mirrored,
        );
      }

      final a = names[random.nextInt(names.length)], b = names[random.nextInt(names.length)];
      final one = stand(a, 150, 150);
      var two = stand(b, 150, 150);
      // Pushed out some way until they part, and then to a hair either side of that: the hard cases.
      final angle = random.nextDouble() * 2 * math.pi;
      Placement out(double by) => two.movedTo(150 + by * math.cos(angle), 150 + by * math.sin(angle));
      var near = 0.0, far = 120.0;
      for (var k = 0; k < 24; k++) {
        final middle = (near + far) / 2;
        one.overlaps(out(middle)) ? near = middle : far = middle;
      }
      two = out(math.max(0, far + pushes[i % pushes.length]));
      final here = one.overlaps(two);
      final answer = await call('/arrange', {
        'printer': printer,
        'items': [
          for (final (name, at) in [(a, one), (b, two)]) {'model_id': ids[name], 'matrix': at.rows, 'keep': true},
        ],
      }) as Map;
      final there = answer.containsKey('detail');
      if (there) expect((answer['detail'] as Map)['code'], 'overlap', reason: '$answer');
      if (there) refused++;
      if (here && there) both++;
      if (here && !there) strict[pushes[i % pushes.length]] = strict[pushes[i % pushes.length]]! + 1;
      expect(there && !here, isFalse, reason: 'try $i: $a at ${one.rows} and $b at ${two.rows} overlap on the server only');
    }
    // ignore: avoid_print
    print('$tries places: $refused refused there, $both of them here. Red here only, by how far they were pushed together (mm): $strict');
    expect(refused, greaterThan(tries ~/ 4));
    // Nor red where the server sees nothing wrong for long: pushed a third of a millimetre into each other, it agrees.
    expect(strict[-0.3]! + strict[-8.0]!, lessThan(tries / 25));
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 10)));

  /// To the design that is open on this device.
  Future<Map<String, dynamic>> post(String path, Map<String, Object?> body, {String method = 'POST'}) async {
    final request = http.Request(method, Uri.parse('$_server$path'))
      ..headers.addAll({'X-API-Key': _key, 'X-Document-Session': ApiConfig.sessionId, 'Content-Type': 'application/json'})
      ..body = jsonEncode(body);
    final answer = await http.Response.fromStream(await client.send(request));
    expect(answer.statusCode, inInclusiveRange(200, 299), reason: '$path: ${answer.body}');
    return jsonDecode(answer.body) as Map<String, dynamic>;
  }

  Future<String> pull(String part, Object? sketch, double height) async => (await post('/document/parts/$part/extrude-features', {
        'sketch_feature_id': sketch,
        'extrude_type': 'boss',
        'start_distance': 0.0,
        'end_distance': height,
        'target_body_ids': <String>[],
      }))['id'] as String;

  /// A box drawn as a user draws it. Its extrusion's id.
  Future<String> box(String part, double x, double y, double z) async {
    final sketch = await post('/document/parts/$part/features/sketch', {'plane': 'XY'}), at = '/sketch/sketches/${sketch['sketch_id']}';
    final corners = [for (final (a, b) in [(0.0, 0.0), (x, 0.0), (x, y), (0.0, y)]) (await post('$at/points', {'x': a, 'y': b}))['id']];
    for (var i = 0; i < 4; i++) {
      await post('$at/lines', {'start_point_id': corners[i], 'end_point_id': corners[(i + 1) % 4]});
    }
    return pull(part, sketch['id'], z);
  }

  test('two bodies of an assembly to the plate, one edited and updated in place, and all of it back after a restart, also with no server', () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    final root = (await post('/document/parts', {'name': 'Rack'}))['id'] as String, peg = (await post('/document/parts', {'name': 'Peg'}))['id'] as String;
    await box(root, 60, 40, 5);
    final pegBoss = await box(peg, 12, 8, 30);
    Map<String, Object?> lying(List<double> move) => {'translation': move, 'rotation_axis': [1.0, 0.0, 0.0], 'rotation_angle_degrees': 90.0};
    for (final (id, x) in [('left', 5.0), ('right', 40.0)]) {
      await post('/document/parts/$root/occurrences', {'id': id, 'external_ref': 'peg.didsa', 'resolved_part_id': peg, 'transform': lying([x, 35, 5])});
    }

    final folder = Directory.systemTemp.createTempSync('slicer-live-'), kept = Directory('${folder.path}/kept');
    final cad = DocumentApiClient();
    SlicerController make() => SlicerController(api: SlicerApi(), temporaryFolder: () async => folder, pause: const Duration(hours: 1), prints: PrintStore(folder: () async => kept));
    var slicer = make();
    Future<void> restart() async {
      slicer.dispose();
      await slicer.prints!.settled();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      slicer = make();
      await slicer.start();
    }

    try {
      final design = OpenDesign.current = OpenDesign(root, name: 'Rack');
      final list = sendableBodies(await cad.getAssemblyMesh(root), rootName: 'Rack');
      expect([for (final body in list) (body.ref.path.join('/'), body.shown, body.solid)], [('', true, true), ('left', true, true), ('right', true, true)]);
      await slicer.start();
      expect(slicer.takesDesigns, isTrue, reason: '${slicer.setupProblem}');
      expect(await slicer.addFromDesign(design, [list[0].ref, list[1].ref]), isTrue, reason: slicer.openProblem);
      expect([for (final part in slicer.parts) part.name], ['Rack', 'Peg']);
      expect(slicer.misplaced, isEmpty);
      final [plate, pin] = slicer.parts;
      expect([plate.topMm, pin.topMm], [closeTo(5, 1e-3), closeTo(8, 1e-3)], reason: 'the peg lies in the design');
      slicer
        ..select(pin)
        ..moveTo(x: 60, y: 70)
        ..turnTo(30);
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), isEmpty);

      // Moved only, then edited.
      await post('/document/parts/$root/occurrences/left', {'transform': lying([8, 30, 5])}, method: 'PATCH');
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), isEmpty, reason: 'only moved');
      await post('/document/parts/$peg/extrude-features/$pegBoss', {'end_distance': 44.0}, method: 'PATCH');
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), [pin]);
      await slicer.updateFromDesign();
      expect(slicer.toolProblem, isNull);
      expect((pin.placement.x, pin.placement.y, pin.placement.turn), (60, 70, 30));
      expect(pin.model.size.y, closeTo(44, 1e-3));
      final rows = [for (final part in slicer.parts) part.rows];

      await restart();
      expect([for (final part in slicer.parts) part.rows], [for (final row in rows) [for (final v in row) closeTo(v, 1e-6)]]);
      expect([for (final part in slicer.parts) part.name], ['Rack', 'Peg']);
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), isEmpty);
      await slicer.slice();
      expect(slicer.sliceProblem, isNull, reason: slicer.sliceProblem?.message);
      expect(slicer.canSave, isTrue);
      // ignore: avoid_print
      print('sliced after the restart: ${slicer.result!.seconds.round()} s, ${slicer.result!.grams} g');

      SharedPreferences.setMockInitialValues({...{'slicer_open_print': slicer.printId!}, 'server_url': 'http://127.0.0.1:9', 'api_key': _key});
      await ApiConfig.load();
      await restart();
      expect((slicer.offline == null, slicer.parts.length, slicer.canSlice), (false, 2, false));
    } finally {
      OpenDesign.current = null;
      cad.close();
      slicer.dispose();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 5)));

  test('a cylinder from a STEP file, both ways in, and a part from a .didsa file: true, to checked G-code, and the design that is open stays as it is', () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    Future<String> get(String path) async =>
        (await client.get(Uri.parse('$_server$path'), headers: {'X-API-Key': _key, 'X-Document-Session': ApiConfig.sessionId})).body;

    final folder = Directory.systemTemp.createTempSync('slicer-live-');
    final slicer = SlicerController(api: SlicerApi(), temporaryFolder: () async => folder, pause: const Duration(hours: 1));
    try {
      // A cylinder 20 mm across and 30 high, and a plate, both made here and saved as files.
      final round = (await post('/document/parts', {'name': 'Round'}))['id'] as String;
      final sketch = await post('/document/parts/$round/features/sketch', {'plane': 'XY'}), at = '/sketch/sketches/${sketch['sketch_id']}';
      final middle = (await post('$at/points', {'x': 0.0, 'y': 0.0}))['id'];
      await post('$at/circles', {'center_point_id': middle, 'radius': 10.0});
      await pull(round, sketch['id'], 30);
      final step = File('${folder.path}/round.step')..writeAsStringSync(await get('/document/parts/$round/export/step'));
      final plate = (await post('/document/parts', {'name': 'Plate'}))['id'] as String;
      await box(plate, 40, 25, 5);
      final didsa = File('${folder.path}/plate.didsa')..writeAsStringSync(await get('/document/export/native?part_id=$plate'));
      final before = jsonDecode(await get('/document/export/native'));

      /// How far the wall is from a true cylinder of 10 mm, at its corners and half way between them. [along]: which way it lies.
      double off(PlatePart part, int along) {
        final p = stlPieces(part.model.stl).expand((piece) => piece).toList(), across = [0, 1, 2]..remove(along);
        final centre = [for (final k in across) () {
          final all = [for (var i = k; i < p.length; i += 3) p[i]];
          return (all.reduce(math.min) + all.reduce(math.max)) / 2;
        }()];
        var worst = 0.0, walls = 0;
        for (var t = 0; t < p.length; t += 9) {
          final heights = {for (var i = 0; i < 9; i += 3) p[t + i + along].toStringAsFixed(3)};
          if (heights.length == 1) continue; // an end
          walls++;
          for (var i = 0; i < 9; i += 3) {
            final j = (i + 3) % 9;
            double r(double Function(int k) of) => math.sqrt(math.pow(of(0) - centre[0], 2) + math.pow(of(1) - centre[1], 2));
            worst = [worst, (r((k) => p[t + i + across[k]]) - 10).abs(), (r((k) => (p[t + i + across[k]] + p[t + j + across[k]]) / 2) - 10).abs()].reduce(math.max);
          }
        }
        expect(walls, greaterThan(20));
        return worst;
      }

      await slicer.start();
      Future<PlatePart> open(File file, String extension, {ModelPose? pose}) async {
        final name = file.uri.pathSegments.last;
        expect(
          await slicer.openFile(path: file.path, name: name, extension: extension, pose: pose, askUnit: (_) => fail('it says so itself'), askSolids: (_) => fail('there is one'), askMissing: (all) => fail('$all')),
          isTrue,
          reason: slicer.openProblem,
        );
        return slicer.parts.last;
      }

      final standing = await open(step, 'step');
      expect([standing.model.size.x, standing.model.size.z], [closeTo(20, 0.03), closeTo(30, 1e-3)]);
      final shown = ShownFile(step.path, 'round.step', 'step').incoming(MeshUpAxis.y, true) as IncomingFile;
      final lying = await open(step, shown.extension, pose: shown.pose);
      expect([lying.model.size.y, lying.model.size.z], [closeTo(30, 1e-3), closeTo(20, 0.03)]);
      final worst = [off(standing, 2), off(lying, 1)];
      // ignore: avoid_print
      print('a cylinder of 20 mm from STEP is off by at most $worst mm');
      expect(worst, everyElement(lessThan(0.03)));

      final flat = await open(didsa, 'didsa');
      expect([flat.model.size.x, flat.model.size.y, flat.model.size.z], [closeTo(40, 1e-3), closeTo(25, 1e-3), closeTo(5, 1e-3)]);
      expect(jsonDecode(await get('/document/export/native')), before);

      expect(slicer.misplaced, isEmpty);
      await slicer.slice();
      expect(slicer.sliceProblem, isNull, reason: slicer.sliceProblem?.message);
      expect(slicer.canSave, isTrue);
      expect((await slicer.fetchFile())!.lengthSync(), greaterThan(100000));
      // ignore: avoid_print
      print('sliced: ${slicer.result!.seconds.round()} s, ${slicer.result!.grams} g');
    } finally {
      slicer.dispose();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 5)));

  test('an assembly as one object, from its file and from the open design: true height, to checked G-code, and updated after a change, a move and a removal', () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    final folder = Directory.systemTemp.createTempSync('slicer-live-'), cad = DocumentApiClient();
    final slicer = SlicerController(api: SlicerApi(), temporaryFolder: () async => folder, pause: const Duration(hours: 1));
    try {
      // A base, the same post twice on it, once turned over, and a lid on the posts. All of them touch.
      final parts = {for (final name in ['Base', 'Post', 'Lid']) name: (await post('/document/parts', {'name': name}))['id'] as String};
      final root = parts['Base']!;
      await box(root, 60, 40, 5);
      final postBoss = await box(parts['Post']!, 8, 8, 20);
      await box(parts['Lid']!, 60, 40, 4);
      Map<String, Object?> at(List<double> move, [double over = 0]) => {'translation': move, 'rotation_axis': [1.0, 0.0, 0.0], 'rotation_angle_degrees': over};
      for (final (id, part, place) in [('left', 'Post', at([4, 16, 5])), ('right', 'Post', at([48, 24, 25], 180)), ('lid', 'Lid', at([0, 0, 25]))]) {
        await post('/document/parts/$root/occurrences', {'id': id, 'external_ref': '${part.toLowerCase()}.didsa', 'resolved_part_id': parts[part], 'transform': place});
      }
      for (final MapEntry(:key, :value) in parts.entries) {
        final answer = await client.get(Uri.parse('$_server/document/export/native?part_id=$value'), headers: {'X-API-Key': _key, 'X-Document-Session': ApiConfig.sessionId});
        File('${folder.path}/${key.toLowerCase()}.didsa').writeAsStringSync(answer.body);
      }

      await slicer.start();
      slicer
        ..setSetting(SettingName.infill, 100.0)
        ..setSetting(SettingName.supports, 'off');

      /// Sliced solid all through, it takes the plastic of its volume: nothing hollow where they touch, and nothing twice.
      Future<void> sliced(String what, double height, double mm3) async {
        final part = slicer.parts.single;
        expect(part.topMm, closeTo(height, 1e-3), reason: what);
        expect(slicer.misplaced, isEmpty);
        await slicer.slice();
        expect(slicer.sliceProblem, isNull, reason: slicer.sliceProblem?.message);
        expect(slicer.canSave, isTrue);
        final r = slicer.result!, grams = mm3 / 1000 * 1.24;
        // ignore: avoid_print
        print('$what: ${part.name}, $height mm, ${r.layers} layers, ${r.grams} g, by its volume ${grams.toStringAsFixed(1)} g, supports needed: ${r.supportsNeeded}');
        expect(r.layers, (height / 0.2).round());
        expect(r.grams, closeTo(grams, grams * 0.06));
        expect(r.supportsNeeded, isTrue, reason: 'the lid hangs over between the posts');
        expect((await slicer.fetchFile())!.lengthSync(), greaterThan(100000));
      }

      const whole = 60.0 * 40 * 5 + 2 * 8 * 8 * 20 + 60 * 40 * 4;
      final file = '${folder.path}/base.didsa';
      expect(
        await slicer.openFile(
          path: file,
          name: 'base.didsa',
          extension: 'didsa',
          askUnit: (_) => fail('it says so itself'),
          askMissing: (all) => fail('$all'),
          askSolids: (found) async => (chosen: [for (var i = 0; i < found.solids.length; i++) i], placeAs: PlaceAs.oneObject),
        ),
        isTrue,
        reason: slicer.openProblem,
      );
      expect((slicer.parts.single.name, slicer.partsNotice), ('base', null));
      if (Platform.environment['DIDSA_KEEP'] case final keep?) slicer.parts.single.model.stl.copySync('$keep/table.stl');
      await sliced('from its file', 29, whole);
      slicer.undo();

      final design = OpenDesign.current = OpenDesign(root, name: 'Table');
      final list = sendableBodies(await cad.getAssemblyMesh(root), rootName: 'Table');
      expect(await slicer.addFromDesign(design, [for (final body in list) body.ref], placeAs: PlaceAs.oneObject), isTrue, reason: slicer.openProblem);
      expect((list.length, slicer.parts.single.name, slicer.partsNotice), (4, 'Table', null));
      await sliced('from the design', 29, whole);

      // Longer posts, and what stood on them follows.
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), isEmpty);
      await post('/document/parts/${parts['Post']}/extrude-features/$postBoss', {'end_distance': 26.0}, method: 'PATCH');
      await post('/document/parts/$root/occurrences/right', {'transform': at([48, 24, 31], 180)}, method: 'PATCH');
      await post('/document/parts/$root/occurrences/lid', {'transform': at([0, 0, 31])}, method: 'PATCH');
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), hasLength(1));
      await slicer.updateFromDesign();
      expect(slicer.toolProblem, isNull);
      await sliced('updated', 35, whole + 2 * 8 * 8 * 6);

      // Only moved: the lid two millimetres into the posts.
      await post('/document/parts/$root/occurrences/lid', {'transform': at([0, 0, 29])}, method: 'PATCH');
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), hasLength(1));
      await slicer.updateFromDesign();
      expect(slicer.parts.single.topMm, closeTo(33, 1e-3));

      // A post less.
      final gone = await client.delete(Uri.parse('$_server/document/parts/$root/occurrences/left'), headers: {'X-API-Key': _key, 'X-Document-Session': ApiConfig.sessionId});
      expect(gone.statusCode, inInclusiveRange(200, 299), reason: gone.body);
      await slicer.checkDesign();
      expect(slicer.goneFrom(slicer.parts.single), ['Post']);
      await slicer.updateFromDesign();
      expect(((slicer.parts.single.source! as JoinedLink).of.length, slicer.toolProblem), (3, null));
      expect(slicer.newsOf(slicer.parts.single), DesignNews.none);
      // Without the last post the lid hangs in the air by itself, and that is said.
      await client.delete(Uri.parse('$_server/document/parts/$root/occurrences/right'), headers: {'X-API-Key': _key, 'X-Document-Session': ApiConfig.sessionId});
      await slicer.checkDesign();
      await slicer.updateFromDesign();
      expect(slicer.partsNotice, contains('in 2 pieces'));
    } finally {
      OpenDesign.current = null;
      cad.close();
      slicer.dispose();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 5)));

  test('two boxes 0.2 mm apart as one object: two pieces with gaps closed up to 0, one with 0.3, set in the app', () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    final folder = Directory.systemTemp.createTempSync('slicer-live-'), cad = DocumentApiClient();
    final slicer = SlicerController(api: SlicerApi(), temporaryFolder: () async => folder, pause: const Duration(hours: 1));
    try {
      final root = (await post('/document/parts', {'name': 'Pair'}))['id'] as String, other = (await post('/document/parts', {'name': 'Other'}))['id'] as String;
      await box(root, 10, 10, 3);
      await box(other, 10, 10, 3);
      await post('/document/parts/$root/occurrences', {
        'id': 'other',
        'external_ref': 'other.didsa',
        'resolved_part_id': other,
        'transform': {'translation': [10.2, 0.0, 0.0], 'rotation_axis': [1.0, 0.0, 0.0], 'rotation_angle_degrees': 0.0},
      });
      await slicer.start();
      final design = OpenDesign.current = OpenDesign(root, name: 'Pair');
      final list = sendableBodies(await cad.getAssemblyMesh(root), rootName: 'Pair');
      expect(await slicer.addFromDesign(design, [for (final body in list) body.ref], placeAs: PlaceAs.oneObject), isTrue, reason: slicer.openProblem);
      expect((slicer.parts.length, slicer.number(kClosedGap)), (1, 0.098));
      expect(slicer.partsNotice, allOf(contains('in 2 pieces'), contains('"Close gaps up to"')));
      slicer
        ..setSetting(SettingName.supports, 'off')
        ..setSetting(SettingName.bedGrip, 'off');

      /// How many separate outside walls each layer has.
      Future<Set<int>> outlines(double gap) async {
        slicer.setSetting(kClosedGap, gap);
        await slicer.slice();
        expect(slicer.sliceProblem, isNull, reason: slicer.sliceProblem?.message);
        final layers = <int>[];
        var outside = false, printing = false;
        for (final line in (await slicer.fetchFile())!.readAsLinesSync()) {
          if (line == ';LAYER_CHANGE') layers.add(0);
          if (line.startsWith(';TYPE:')) (outside, printing) = (line == ';TYPE:Outer wall', false);
          if (!outside || !line.startsWith('G1 ') || !line.contains(RegExp('[XY]'))) continue;
          final now = line.contains(RegExp(r' E\.?\d'));
          if (now && !printing) layers.last++;
          printing = now;
        }
        expect(layers, hasLength(15));
        return layers.toSet();
      }

      expect(await outlines(0), {2});
      expect(await outlines(0.3), {1});
    } finally {
      OpenDesign.current = null;
      cad.close();
      slicer.dispose();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));

  test('ten brackets and a second part, one kept where it is: arranged, and each file has them where they are drawn', () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    final folder = Directory.systemTemp.createTempSync('slicer-live-');
    final slicer = SlicerController(api: SlicerApi(), temporaryFolder: () async => folder, pause: const Duration(hours: 1));
    try {
      await slicer.start();
      expect(slicer.stage, SlicerStage.ready, reason: '${slicer.setupProblem}');
      Future<void> open(File file, String name) async {
        expect(await slicer.openFile(path: file.path, name: name, extension: 'stl', askUnit: (_) async => null), isTrue, reason: slicer.openProblem);
      }

      await open(_bracket, 'bracket.stl');
      final kept = slicer.parts.single;
      slicer
        ..select(kept)
        ..moveTo(x: 71.3, y: 64.2)
        ..turnTo(20)
        ..keepHere(kept, true)
        ..chooseTool(PartTool.copies)
        ..chooseCopies(way: CopyWay.number, count: 9)
        ..addCopies();
      await open(File('${folder.path}/lid.stl')..writeAsBytesSync(encodeSliceStl(boxPositions(120, 70, 6))), 'lid.stl');
      // A size and a mirror image of its own, so that these are checked too.
      final lid = slicer.parts.last;
      slicer
        ..select(lid)
        ..resizeTo(1.1)
        ..select(slicer.parts[3])
        ..makeSeparate(slicer.parts[3])
        ..mirror()
        ..setSetting(SettingName.supports, 'off')
        ..setSetting(SettingName.layerHeight, 0.3);
      final was = kept.rows;
      await slicer.arrange(all: true);
      expect(slicer.toolProblem, isNull);
      expect(slicer.partsInAll, 11);
      expect(slicer.plates.length, greaterThan(1));
      expect(kept.rows, was);
      var worst = 0.0;
      for (final plate in slicer.plates.toList()) {
        slicer.showPlate(plate);
        expect(slicer.misplaced, isEmpty);
        await slicer.slice();
        expect(slicer.sliceProblem, isNull, reason: slicer.sliceProblem?.message);
        final file = await slicer.fetchFile();
        for (final (part, printed) in _wallsOf(file!.readAsLinesSync(), slicer.parts)) {
          final b = part.placement.bounds;
          for (final (a, z) in [(b.minX, printed.minX), (b.minY, printed.minY), (b.maxX, printed.maxX), (b.maxY, printed.maxY)]) {
            worst = math.max(worst, (a - z).abs());
            expect((a - z).abs(), lessThan(0.5), reason: '${part.name} on plate ${slicer.numberOf(plate)}: drawn $a, printed $z');
          }
        }
      }
      // ignore: avoid_print
      print('${slicer.plates.length} plates with ${[for (final p in slicer.plates) p.parts.length]} parts; at most ${worst.toStringAsFixed(2)} mm from where they are drawn');
    } finally {
      slicer.dispose();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 10)));

  test("a 300 mm printer of the user's own slices the bracket in its far corner, and the Ender does not; every setting the server has is one we know", () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    final folder = Directory.systemTemp.createTempSync('slicer-live-');
    final slicer = SlicerController(api: SlicerApi(), temporaryFolder: () async => folder, pause: const Duration(hours: 1));
    try {
      await slicer.start();
      expect(slicer.takesOwn, isTrue, reason: '${slicer.setupProblem}');
      final ender = slicer.printers.firstWhere((p) => p.name == 'Creality Ender-3 V2 Neo 0.4 nozzle');
      await slicer.choosePrinter(ender.id);
      final has = slicer.printer!, more = {for (final about in kSettingTable) if (slicer.offeredFor(about.name) case final offered?) about.name: offered};
      final all = (await call('/defaults?printer=${ender.id}&filament=${slicer.filament!.id}&quality=${slicer.quality!.id}', null) as Map)['more'] as Map;
      expect(more.keys, unorderedEquals(all.keys));
      for (final MapEntry(key: name, value: offered) in more.entries) {
        if (offered.choices case final words?) expect(aboutSetting(name)!.words.map((w) => w.value), unorderedEquals(words), reason: name);
        expect(aboutSetting(name)!.words.isEmpty, offered.choices == null, reason: name);
      }
      expect((await slicer.api.printerCode(ender.id)).start, contains('G28'));

      final own = MyPrinter(id: 'my-live', name: 'Live', base: ender.id, confirmed: true, numbers: {
        'width_mm': 300,
        'depth_mm': 300,
        'height_mm': 300,
        'nozzle_mm': 0.4,
        'max_nozzle_c': has.maxNozzleC,
        'max_bed_c': has.maxBedC,
        'max_speed_mm_s': 200,
        'max_acceleration_mm_s2': 1000,
      });
      await slicer.tryMine(own);
      await slicer.keepMine(own);
      await slicer.choosePrinter('my-live');
      await slicer.keepMine(MyFilament(id: 'my-plastic', name: 'Plastic', base: slicer.filament!.id, numbers: const {'nozzle_c': 205, 'bed_c': 50, 'fan_percent': 80}));
      await slicer.chooseFilament('my-plastic');
      expect((slicer.setupProblem, slicer.number(SettingName.nozzle), slicer.number('fan_percent')), (null, 205, 80));
      expect(await slicer.openFile(path: _bracket.path, name: 'bracket.stl', extension: 'stl', askUnit: (_) async => null), isTrue);
      final part = slicer.parts.single;
      part.placement = part.placement.movedTo(300 - part.placement.foot.bounds.width / 2 - 6, 300 - part.placement.foot.bounds.depth / 2 - 6);
      slicer
        ..setSetting(SettingName.bedGrip, 'off')
        ..setSettings({'hole_size_mm': 0.2, 'infill_pattern': 'gyroid', 'top_layers': 6});
      expect(slicer.misplaced, isEmpty);
      await slicer.slice();
      expect(slicer.sliceProblem, isNull);
      final file = (await slicer.fetchFile())!.readAsStringSync();
      expect(file, allOf(contains('M109 S205'), contains('sparse_infill_pattern = gyroid')));
      final far = RegExp(r'^G1 X([\d.]+) Y([\d.]+) E[\d.]', multiLine: true).allMatches(file).map((m) => double.parse(m[1]!)).reduce(math.max);
      expect(far, inInclusiveRange(285, 300));
      // The same place on the Ender itself, asked of the server past the app.
      final model = part.model.modelId!, order = SliceOrder(printer: ender.id, filament: slicer.filament!.own!.base, quality: has.defaultQuality, settings: const {}, items: [SliceItem(modelId: model, matrix: part.rows)]);
      final id = await slicer.api.addJob(order);
      var job = await slicer.api.job(id);
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(minutes: 1) && (job.state == SliceJobState.queued || job.state == SliceJobState.running)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        job = await slicer.api.job(id);
      }
      expect(job.error?.code, 'off_plate');
      for (final hot in [
        {...own.toOrder(), 'max_nozzle_c': 400},
        {...own.toOrder(), 'max_bed_c': 121},
        {...own.toOrder(), 'machine_start_gcode': 'M104 S400'},
        {...own.toOrder(), 'confirmed': false},
      ]) {
        await expectLater(slicer.api.addJob(SliceOrder(printer: hot, filament: order.filament, quality: order.quality, settings: const {}, items: order.items)), throwsA(isA<SlicerApiException>()));
      }
    } finally {
      slicer.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));

  test("the app's limits for somebody's own printer and filament are the server's: each end is taken, and just past it is refused by both", () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    final api = SlicerApi();
    final printers = await api.printers();
    final ender = printers.firstWhere((p) => p.name == 'Creality Ender-3 V2 Neo 0.4 nozzle').id;
    final filament = (await api.filaments(ender)).first.id, quality = (await api.printer(ender)).defaultQuality;
    // Everything in the middle, and as hot as any printer may be, so that nothing but the number asked about can be refused.
    final printer = <String, Object>{
      'base': ender, 'shape': 'rectangle', 'zero': 'corner', 'confirmed': true, //
      for (final MapEntry(:key, :value) in kMyPrinterRanges.entries) key: (value.low + value.high) / 2,
      'nozzle_mm': 0.4, 'max_nozzle_c': kHardestNozzleC, 'max_bed_c': kHardestBedC,
    };
    Future<SlicerApiException?> refusal(Map<String, Object> printer, Map<String, Object> filament) async {
      try {
        await api.defaults(printer: printer, filament: filament, quality: quality);
        return null;
      } on SlicerApiException catch (e) {
        return e;
      }
    }

    expect(await refusal(printer, {'base': filament}), isNull);
    final wrong = <String>[];
    var asked = 0;
    for (final (what, ranges) in [('printer', kMyPrinterRanges), ('filament', kMyFilamentRanges)]) {
      for (final MapEntry(key: name, value: range) in ranges.entries) {
        final past = kWholeNumbers.contains(name) ? 1.0 : 0.01;
        for (final (value, taken) in [(range.low, true), (range.high, true), (range.low - past, false), (range.high + past, false)]) {
          final no = await refusal(
            what == 'printer' ? {...printer, name: value} : printer,
            // Its lowest nozzle temperature may not be above its highest.
            {'base': filament, if (name == 'nozzle_low_c') 'nozzle_high_c': kHardestNozzleC, if (what == 'filament') name: value},
          );
          asked++;
          if (taken ? no?.field == '$what.$name' : no?.field != '$what.$name') wrong.add('$name $value: $no');
        }
      }
    }
    expect(wrong, isEmpty);
    expect(asked, 4 * (kMyPrinterRanges.length + kMyFilamentRanges.length));
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));

  test("a made-up AI's answer tunes the bracket: tried in a slice, used, and in the file; every setting it is told of can be sent; a bad one is refused", () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    final folder = Directory.systemTemp.createTempSync('slicer-live-');
    final slicer = SlicerController(api: SlicerApi(), temporaryFolder: () async => folder, pause: const Duration(hours: 1));
    try {
      await slicer.start();
      await slicer.choosePrinter(slicer.printers.firstWhere((p) => p.name == 'Creality Ender-3 V2 Neo 0.4 nozzle').id);
      await slicer.openFile(path: _bracket.path, name: 'bracket.stl', extension: 'stl', askUnit: (_) async => null);
      final request = await aboutPrint(slicer, wish: 'Strong', pictures: true, models: true);
      expect((request.pictures.length, request.models.length), (2, 1));
      final part = request.parts.single;
      expect(part.volumeCm3, inInclusiveRange(5, 40));
      expect(part.overhangCm2, greaterThan(0));
      // ignore: avoid_print
      print('the message is ${request.message.length} letters, the zip ${request.toZip().length} bytes, the part ${part.toJson()}');

      String answer(Map<String, Object> changes) => jsonEncode({
            kAnswerMark: 1,
            'task': 'tune',
            'for': {'printer': request.printer, 'filament': request.filament},
            'changes': [for (final e in changes.entries) {'name': e.key, 'to': e.value, 'why': 'Made up.'}],
          });
      Map<String, Object> read(String text) {
        final got = readAiAnswer(text);
        checkAnswer(got, job: AiJob.tune, printer: slicer.printer!.name, filament: slicer.filament!.name, refuse: slicer.checkSettings);
        return {for (final change in got.changes) change.name: change.to};
      }

      // All of them as they are now, and each limit it is told, is something the app takes.
      read(answer({for (final setting in request.settings) setting.name: setting.value!}));
      for (final setting in request.settings) {
        for (final end in [setting.low, setting.high].nonNulls) {
          if (const {'fan_percent', 'fan_low_percent', SettingName.layerHeight, 'first_layer_height_mm'}.contains(setting.name) || setting.name.endsWith('_line_mm')) continue; // those lean on each other
          expect(slicer.checkSettings({setting.name: end}), isEmpty, reason: setting.name);
        }
      }

      final before = {...slicer.settings};
      final trial = await slicer.trySettings(SliceRun(), read(answer({'infill_percent': 30, 'infill_pattern': 'gyroid', 'nozzle_c': 215, 'walls': 4, 'supports': 'on'})));
      expect(slicer.settings, before);
      expect(slicer.useTrial(trial), isTrue);
      expect((slicer.result?.seconds, slicer.canSave), (trial.result.seconds, true));
      final file = (await slicer.fetchFile())!.readAsStringSync();
      expect(file, allOf(contains('M109 S215'), contains('sparse_infill_pattern = gyroid'), contains('sparse_infill_density = 30%'), contains('wall_loops = 4')));

      for (final (changes, says) in <(Map<String, Object>, String)>[({'nozzle_c': 400}, 'hot'), ({'machine_start_gcode': 'M104 S400'}, 'no such setting'), ({'infill_percent': 200}, '100')]) {
        expect(() => read(answer(changes)), throwsA(isA<FormatException>().having((e) => e.message, 'message', contains(says))));
      }
      // And past the app's own check, the server says no.
      await expectLater(slicer.trySettings(SliceRun(), const {'nozzle_c': 400}), throwsA(isA<SlicerApiException>().having((e) => e.code, 'code', 'over_temperature')));
    } finally {
      slicer.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));

  test('the layers of the bracket with supports: 200 of them, 40 mm high, its supports told apart from its walls', () async {
    SharedPreferences.setMockInitialValues({'server_url': _server!, 'api_key': _key});
    await ApiConfig.load();
    final folder = Directory.systemTemp.createTempSync('slicer-live-');
    final slicer = SlicerController(api: SlicerApi(), temporaryFolder: () async => folder, pause: const Duration(hours: 1));
    try {
      await slicer.start();
      // By name: the device remembers the printer of the test before.
      await slicer.choosePrinter(slicer.printers.firstWhere((p) => p.name == 'Creality Ender-3 V2 Neo 0.4 nozzle').id);
      expect(await slicer.openFile(path: _bracket.path, name: 'bracket.stl', extension: 'stl', askUnit: (_) async => null), isTrue);
      slicer.setSetting(SettingName.supports, 'on');
      await slicer.slice();
      expect(slicer.sliceProblem, isNull);
      final watch = Stopwatch()..start();
      await slicer.showLayers();
      final view = slicer.layers!;
      final data = view.data!;
      // ignore: avoid_print
      print('${slicer.result!.gcodeBytes} bytes fetched and read in ${watch.elapsedMilliseconds} ms: ${data.layers} layers, ${data.runs} lines, ${data.points.length ~/ 2} points');
      expect(data.layers, 200);
      expect(data.layers, slicer.result!.layers);
      expect(data.z.first, closeTo(0.2, 0.001));
      expect(data.z.last, closeTo(40, 0.001));
      expect(data.unreadable, 0);
      expect(data.thinned, isFalse);
      expect(view.kinds, containsAll([LineKind.outerWall, LineKind.innerWall, LineKind.infill, LineKind.support]));
      // The outer walls are the bracket's 60 x 40 mm, less half a line each side and what the first layer is drawn in by.
      var minX = double.infinity, minY = double.infinity, maxX = double.negativeInfinity, maxY = double.negativeInfinity;
      for (var r = 0; r < data.runs; r++) {
        if (data.runKind[r] != LineKind.outerWall.index) continue;
        for (var p = data.runStart[r]; p < data.runStart[r + 1]; p++) {
          final x = data.points[2 * p] * kPointStepMm, y = data.points[2 * p + 1] * kPointStepMm;
          (minX, minY, maxX, maxY) = (math.min(minX, x), math.min(minY, y), math.max(maxX, x), math.max(maxY, y));
        }
      }
      final drawn = slicer.parts.single.placement.bounds;
      for (final (a, b) in [(minX, drawn.minX), (minY, drawn.minY), (maxX, drawn.maxX), (maxY, drawn.maxY)]) {
        expect((a - b).abs(), lessThan(0.5), reason: 'printed $a, drawn $b');
      }
      final file = (await slicer.fetchFile())!;
      expect(file.lengthSync(), slicer.result!.gcodeBytes);
      expect(Directory(folder.path).listSync(recursive: true).where((f) => f.path.endsWith('.gcode')), hasLength(1), reason: 'fetched once');
    } finally {
      slicer.dispose();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));
}

/// The box round the outside walls printed for each part, with half a line added all round. A wall belongs to the part whose outline it is in.
List<(PlatePart, PlateBounds)> _wallsOf(List<String> gcode, List<PlatePart> parts) {
  final seen = {for (final part in parts) part: <PlatePoint>[]};
  var x = 0.0, y = 0.0, outside = false;
  final word = RegExp(r'([XYE])(-?[0-9.]+)');
  for (final line in gcode) {
    if (line.startsWith(';TYPE:')) outside = line == ';TYPE:Outer wall';
    if (!line.startsWith(RegExp('G[123] '))) continue;
    final to = {for (final m in word.allMatches(line.split(';').first)) m.group(1)!: double.parse(m.group(2)!)};
    final from = (x: x, y: y);
    x = to['X'] ?? x;
    y = to['Y'] ?? y;
    if (!outside || (to['E'] ?? 0) <= 0 || (to['X'] == null && to['Y'] == null)) continue;
    final middle = (x: (from.x + x) / 2, y: (from.y + y) / 2);
    final nearest = parts.reduce((a, b) => outsideBy(a.placement.outline, middle) <= outsideBy(b.placement.outline, middle) ? a : b);
    seen[nearest]!.addAll([from, (x: x, y: y)]);
  }
  return [
    for (final MapEntry(key: part, value: points) in seen.entries)
      () {
        expect(points, isNotEmpty, reason: '${part.name} was not printed');
        final b = PlateBounds.of(points);
        const half = 0.21;
        return (part, PlateBounds.of([(x: b.minX - half, y: b.minY - half), (x: b.maxX + half, y: b.maxY + half)]));
      }(),
  ];
}
