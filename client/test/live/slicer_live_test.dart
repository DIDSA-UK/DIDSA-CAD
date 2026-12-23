// The slicer screen's code against a REAL backend with OrcaSlicer in it.
//
//   backend/install_orca.sh
//   cd backend && CAD_API_KEY=key ORCA_SLICER_DIR=/opt/orca-slicer python -m uvicorn app.main:app --port 8123
//   cd client && DIDSA_LIVE_SLICER=http://127.0.0.1:8123 DIDSA_LIVE_SLICER_KEY=key flutter test test/live/slicer_live_test.dart
//
// Skipped when DIDSA_LIVE_SLICER is not set. No CI job runs it: the backend image there is built without Orca for the client's jobs.
// A plain `test()` on purpose: the widget binding blocks real HTTP.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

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
}
