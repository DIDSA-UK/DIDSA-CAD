// The 3D sketch screen against a REAL backend: swipes and taps on the real screen, and the real solver's answers.
//
//   cd backend && CAD_API_KEY=key python -m uvicorn app.main:app --port 8123
//   cd client && DIDSA_LIVE_URL=http://127.0.0.1:8123 DIDSA_LIVE_KEY=key flutter test test/live/sketch_3d_live_test.dart
//
// Skipped when DIDSA_LIVE_URL is not set; NOT run by CI.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_screen.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/viewport3d/sweep_panel.dart';
import 'package:flutter/foundation.dart' show ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart' show SizedBox, TextButton;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import '../sketch3d/hand.dart' show near, piece, pieces, x, y, z;
import '../sketch3d/part_hand.dart';
import '../sketch3d/screen_hand.dart';

final String? _server = Platform.environment['DIDSA_LIVE_URL'];
final String _key = Platform.environment['DIDSA_LIVE_KEY'] ?? 'key';

Set<String> _lines(Sketch3DState s) => {for (final l in s.lines) piece(s.placeOf(l.a)!, s.placeOf(l.b)!)};

void main() {
  late http.Client client;
  late Sketch3DApi api;
  late String part;

  Future<Map<String, dynamic>> post(String path, Object body) async {
    final r = await client.post(Uri.parse('$_server$path'),
        headers: {'X-API-Key': _key, 'X-Document-Session': ApiConfig.sessionId, 'Content-Type': 'application/json'}, body: jsonEncode(body));
    expect(r.statusCode, inInclusiveRange(200, 299), reason: r.body);
    return jsonDecode(r.body) as Map<String, dynamic>;
  }

  setUpAll(findThereIsNoGpu);
  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({ApiConfig.serverUrlPrefKey: _server!, ApiConfig.apiKeyPrefKey: _key});
    await ApiConfig.load();
    client = http.Client();
    api = Sketch3DApi(httpClient: client);
  });

  /// [draw] on a new sketch in a new document, at [size]; then closes it, opens it again and compares.
  void drawn(String name, Size size, Future<void> Function(ScreenHand h) draw, void Function(Sketch3DAnswer got) check) {
    testWidgets(name, (tester) async {
      final h = ScreenHand(tester);
      final opened = (await tester.runAsync(() async {
        await post('/document/new', {});
        part = (await post('/document/parts', {'name': 'p'}))['id'] as String;
        return api.create(part);
      }))!;
      await h.open(api, part, opened, size: size);
      await draw(h);
      await h.answered();
      expect(h.session.notice, isEmpty);
      final shown = h.session.drawing.state;
      await h.press('close');
      await h.isLeft();
      expect(h.left, Sketch3DLeft.kept);
      final got = (await tester.runAsync(() => api.get(part, opened.id)))!;
      check(got);
      expect(jsonEncode(got.state), jsonEncode(shown));

      // Opened again, and one line more: the ids of the second time do not meet those of the first.
      await h.open(api, part, got, size: size);
      expect(jsonEncode(h.session.drawing.state), jsonEncode(got.state));
      await h.swipeTo(got.state.placeOf(got.state.lines.last.b)!);
      await h.tap();
      await h.towards(-z);
      await h.type('123');
      await h.tap();
      await h.answered();
      expect(h.session.drawing.state.lines, hasLength(got.state.lines.length + 1));
      expect(h.session.notice, isEmpty);
      await h.press('undo');
      await h.answered();
      await h.press('redo');
      await h.answered();
      expect(h.session.notice, isEmpty);
      await h.press('cancel');
      await tester.tap(find.text('Put it back'));
      await h.isLeft();
      expect(h.left, Sketch3DLeft.cancelled);
      expect(jsonEncode((await tester.runAsync(() => api.get(part, opened.id)))!.state), jsonEncode(got.state));
      // Its open connections keep timers.
      api.close();
    }, skip: _server == null);
  }

  /// A new sketch with what is in [csv].
  Future<Sketch3DState> imported(WidgetTester tester, String csv) async {
    final h = ScreenHand(tester);
    final opened = (await tester.runAsync(() async {
      await post('/document/new', {});
      part = (await post('/document/parts', {'name': 'p'}))['id'] as String;
      return api.create(part);
    }))!;
    await h.open(api, part, opened, csv: csv);
    await h.press('csv');
    await h.press('csv-add');
    await h.answered();
    expect(h.session.notice, isEmpty);
    await h.press('close');
    await h.isLeft();
    final got = (await tester.runAsync(() => api.get(part, opened.id)))!.state;
    api.close();
    return got;
  }

  testWidgets('1,000 points from a file, joined', (tester) async {
    final got = await imported(tester, [
      'x (m),y (m),z (m)',
      for (var i = 0; i < 1000; i++) '${2 * math.cos(i / 20)},${i * 0.005},${2 * math.sin(i / 20)}',
    ].join('\n'));
    expect(got.lines, hasLength(999));
    expect(got.points.last.at, near(Vector3(2000 * math.cos(999 / 20), 4995, 2000 * math.sin(999 / 20))));
  }, skip: _server == null);

  testWidgets('a tower of 960 lines from a file, each a row', (tester) async {
    const floors = 80;
    List<int> at(int k, int floor) => [k == 1 || k == 2 ? 1000 : 0, floor * 1000, k >= 2 ? 1000 : 0];
    final got = await imported(tester, [
      'x1,y1,z1,x2,y2,z2',
      for (var f = 0; f < floors; f++)
        for (var k = 0; k < 4; k++) ...[
          [...at(k, f), ...at(k, f + 1)].join(','),
          [...at(k, f + 1), ...at((k + 1) % 4, f + 1)].join(','),
          [...at(k, f), ...at((k + 1) % 4, f + 1)].join(','),
        ],
    ].join('\n'));
    expect(got.lines, hasLength(floors * 12));
    expect(got.points, hasLength((floors + 1) * 4 - 1), reason: 'each corner once, and the origin is there');
  }, skip: _server == null);

  for (final (screen, size) in [('phone', phoneSize), ('desktop', deskSize)]) {
    group(screen, () {
      final foot = 900 * math.cos(75 * math.pi / 180), high = 900 * math.sin(75 * math.pi / 180);
      final leg = Vector3(foot, high, 0).normalized();
      drawn('a trestle end on a plane', size, (h) async {
        await h.press('plane');
        await h.towards(Vector3(1, 2, 0));
        await h.type('900');
        await h.press('box-1');
        await h.type('75');
        await h.tap();
        await h.swipeTo(Vector3(2 * foot + 4, 5, 0));
        await h.press('box-1');
        await h.type('75');
        expect(h.says, 'Tap: line at 75°, level with a point');
        await h.tap();
        await h.press('done');
        await h.swipeTo(leg * 310);
        await h.type('300');
        await h.tap();
        await h.swipeTo(Vector3(2 * foot - leg.x * 300, leg.y * 300, 0));
        expect(h.says, 'Tap: line along X, meets a line');
        await h.tap();
        await h.press('done');
      }, (got) {
        final a = leg * 300, b = Vector3(2 * foot - a.x, a.y, 0);
        expect(
            _lines(got.state),
            pieces([
              ([0, 0, 0], [foot, high, 0]),
              ([foot, high, 0], [2 * foot, 0, 0]),
              ([a.x, a.y, 0], [b.x, b.y, 0]),
            ]));
        expect(got.solved, isTrue);
        // The 300 is a place to start from and not kept as a size, so the stretcher can still slide along the legs.
        expect(got.freedoms, 1);
      });

      drawn('an open box, drawn as chains', size, (h) async {
        Future<void> run(List<(Vector3, String)> sides) async {
          for (final (way, digits) in sides) {
            await h.towards(way);
            await h.type(digits);
            await h.tap();
          }
        }

        final a = Vector3(600, 0, 0), b = Vector3(600, 0, -400), c = Vector3(0, 0, -400), up = Vector3(0, 300, 0);
        // The bottom and one post, then the rim.
        await run([(x, '600'), (-z, '400'), (-x, '600')]);
        await h.swipeTo(Vector3.zero());
        await h.tap();
        // That closed the ring, which ends the run.
        await h.tap();
        await run([(y, '300'), (x, '600'), (-z, '400'), (-x, '600')]);
        await h.swipeTo(up);
        await h.tap();
        await h.press('done');
        // The other posts, from corner to corner.
        for (final corner in [a, b, c]) {
          await h.swipeTo(corner);
          await h.tap();
          await h.swipeTo(corner + up);
          await h.tap();
          await h.press('done');
        }
      }, (got) {
        List<(List<num>, List<num>)> ring(num h) => [
              ([0, h, 0], [600, h, 0]),
              ([600, h, 0], [600, h, -400]),
              ([600, h, -400], [0, h, -400]),
              ([0, h, -400], [0, h, 0]),
            ];
        expect(
            _lines(got.state),
            pieces([
              ...ring(0),
              ...ring(300),
              for (final (px, pz) in [(0, 0), (600, 0), (600, -400), (0, -400)]) ([px, 0, pz], [px, 300, pz]),
            ]));
        expect(got.state.points, hasLength(7), reason: 'no corner twice');
        expect(got.solved, isTrue);
        expect(got.freedoms, 0);
      });

      drawn('a rafter with the plus', size, (h) async {
        await h.towards(x);
        await h.type('3000');
        await h.press('walk');
        await h.towards(y);
        await h.type('1250');
        await h.press('line');
        await h.press('done');
      }, (got) {
        expect(_lines(got.state), pieces([([0, 0, 0], [3000, 1250, 0])]));
        expect(got.state.placeOf(got.state.lines.single.b), near(Vector3(3000, 1250, 0)));
        expect(got.freedoms, 0);
      });
    });
  }

  for (final (screen, size) in [('phone', phoneSize), ('desktop', deskSize)]) {
    testWidgets('a portal is changed by hand, and undone, on a $screen', (tester) async {
      final h = ScreenHand(tester);
      final opened = (await tester.runAsync(() async {
        await post('/document/new', {});
        part = (await post('/document/parts', {'name': 'p'}))['id'] as String;
        return api.create(part);
      }))!;
      await h.open(api, part, opened, size: size);
      Sketch3DState now() => h.drawing.state;
      Future<Sketch3DState> there() async => (await tester.runAsync(() => api.get(part, opened.id)))!.state;
      Vector3 at(int line, double share) => now().placeOf(now().lines[line].a)! * (1 - share) + now().placeOf(now().lines[line].b)! * share;
      Future<void> pick(Vector3 p) async {
        if (size == phoneSize) return h.tapOn(p);
        await h.mouseTo(p);
        await h.click();
      }

      Future<void> set(String digits) async {
        await h.type(digits);
        await h.press('size-set');
        await h.answered();
        expect(h.session.notice, isEmpty);
      }

      // Two legs and a beam that slopes 1 in 5.
      await h.towards(y);
      await h.type('2000');
      await h.press('line');
      await h.press('plane');
      await h.press('plane-XY');
      await h.towards(Vector3(5, 1, 0));
      await h.type('3000');
      await h.press('box-1');
      await h.type('11.31');
      await h.press('line');
      await h.press('axes');
      await h.towards(-y);
      await h.type('1500');
      await h.press('line');
      await h.press('done');
      await h.answered();
      expect(h.session.notice, isEmpty);
      final start = await there();
      expect(start.lines, hasLength(3));
      var steps = 0;

      await h.press('mode-select');
      // The span.
      await pick(at(1, 0.62));
      expect(h.says, 'A sloping line, 3000 mm');
      await h.choose('Length, 3000 mm');
      await set('3600');
      steps++;
      expect((now().placeOf(now().lines[1].b)! - now().placeOf(now().lines[1].a)!).length, closeTo(3600, 1e-3));
      // Its slope.
      await h.choose('Slope on XY, 11.31°');
      await h.press('ratio');
      await set('10');
      steps++;
      var beam = now().placeOf(now().lines[1].b)! - now().placeOf(now().lines[1].a)!;
      expect(beam.y / beam.x, closeTo(0.1, 1e-6));
      // Along Y goes from the right leg, and an angle takes its place.
      await h.press('select-none');
      await pick(at(2, 0.62));
      await h.choose('Along Y');
      await h.press('delete');
      await h.answered();
      steps++;
      expect(h.session.notice, isEmpty);
      await pick(at(2, 0.62));
      await pick(at(1, 0.62));
      await h.choose('Angle');
      await set('100');
      steps++;
      beam = now().placeOf(now().lines[1].a)! - now().placeOf(now().lines[1].b)!;
      final leg = now().placeOf(now().lines[2].b)! - now().placeOf(now().lines[2].a)!;
      expect(beam.angleTo(leg) * 180 / math.pi, closeTo(100, 1e-3));
      // The left leg gets free, and its top is dragged.
      await h.press('select-none');
      await pick(at(0, 0.62));
      await h.choose('Length, 2000 mm');
      await h.press('delete');
      await h.answered();
      steps++;
      final top = now().lines[0].b, was = now().placeOf(top)!;
      await h.press('select-none');
      await h.pull(h.at(was), h.at(was + Vector3(0, 400, 0)), mouse: size == deskSize);
      await h.answered();
      steps++;
      expect(h.session.notice, isEmpty);
      expect(now().placeOf(top)!.y, closeTo(2400, 60));
      expect(now().placeOf(top)!.x, closeTo(0, 1e-6));
      expect(jsonEncode(await there()), jsonEncode(now()));

      // 0 is no size.
      await pick(at(1, 0.62));
      await h.choose('Slope on XY, 1 in 10');
      await h.press('ratio');
      await h.type('0');
      await h.press('size-set');
      await h.answered();
      expect(h.session.instead!.axes, 'y');
      for (var i = 0; i < steps; i++) {
        await h.press('undo');
        await h.answered();
        expect(h.session.notice, isEmpty);
      }
      expect(jsonEncode(now()), jsonEncode(start));
      expect(jsonEncode(await there()), jsonEncode(start));

      // The beam and a leg go, and the ends they leave go with them.
      await h.press('select-none');
      await pick(at(1, 0.62));
      await pick(at(2, 0.62));
      await h.press('delete');
      await h.answered();
      expect(now().lines, hasLength(1));
      expect(now().points, hasLength(1), reason: 'no stray points');
      expect(jsonEncode(await there()), jsonEncode(now()));
      await h.press('undo');
      await h.answered();
      expect(jsonEncode(await there()), jsonEncode(start));

      // Legs of 2000 and 1500 can not be equal: what does not go together is named, and nothing changes.
      await h.press('select-none');
      await pick(at(0, 0.62));
      await pick(at(2, 0.62));
      await h.choose('Equal length');
      await h.answered();
      expect(h.session.blamed, containsAll([for (final z in start.sizes) if (z.kind == 'length' && z.value < 2500) z.id]));
      expect(h.session.notice, contains('Length, 2000 mm'));
      expect(jsonEncode(await there()), jsonEncode(start));
      await h.press('close');
      await h.isLeft();
      api.close();
    }, skip: _server == null);
  }

  for (final (screen, size) in [('phone', phoneSize), ('desktop', deskSize)]) {
    /// [body] on a new empty sketch. [there]: what the server has.
    void copied(String name, Future<void> Function(ScreenHand h, Future<Sketch3DState> Function() there) body) {
      testWidgets('$name, on a $screen', (tester) async {
        final h = ScreenHand(tester);
        final opened = (await tester.runAsync(() async {
          await post('/document/new', {});
          part = (await post('/document/parts', {'name': 'p'}))['id'] as String;
          return api.create(part);
        }))!;
        await h.open(api, part, opened, size: size);
        await body(h, () async => (await tester.runAsync(() => api.get(part, opened.id)))!.state);
        expect(h.session.notice, isEmpty);
        await h.press('close');
        await h.isLeft();
        api.close();
      }, skip: _server == null);
    }

    Future<void> run(ScreenHand h, List<(Vector3, String)> sides) async {
      for (final (way, digits) in sides) {
        await h.towards(way);
        await h.type(digits);
        await h.press('line');
      }
      await h.press('done');
      await h.answered();
    }

    copied('a portal pulled three times, a bay split, a corner bent, and all undone', (h, there) async {
      Sketch3DState now() => h.drawing.state;
      await run(h, [(y, '2500'), (x, '3000'), (-y, '2500')]);
      final start = await there();
      final states = [start];
      Future<void> did() async {
        await h.answered();
        expect(h.session.notice, isEmpty);
        expect(jsonEncode(await there()), jsonEncode(now()));
        states.add(now());
      }

      await h.press('tool-pull');
      await h.towards(-z);
      await h.type('2000');
      await h.press('box-1');
      await h.type('3');
      final shown = {for (final (a, b) in h.session.look.preview.lines) piece(a, b)};
      await h.press('tool-do');
      await did();
      expect(now().lines, hasLength(12 + 6));
      expect(_lines(now()).difference(_lines(start)), shown, reason: 'what was shown is what was made');
      expect(h.session.answer.solved, isTrue);

      // The first bay of the eaves on the left.
      await h.press('mode-select');
      final corner = now().pointAt(Vector3(0, 2500, 0), 0.01)!, next = now().pointAt(Vector3(0, 2500, -2000), 0.01)!;
      h.session.choose(now().lineBetween(corner, next)!.id);
      await h.settle();
      await h.press('tool-split');
      await h.type('4');
      await h.press('tool-do');
      await did();
      expect(h.drawing.selection, hasLength(3));
      expect([for (final id in h.drawing.selection) now().placeOf(id)!.z.round()]..sort(), [-1500, -1000, -500]);

      // A bracket from the middle of that bay, with a round corner.
      await h.press('mode-draw');
      await h.swipeTo(Vector3(0, 2500, -1000));
      await h.tap();
      await h.towards(-x);
      await h.type('400');
      await h.press('line');
      await did();
      await h.towards(-y);
      await h.type('300');
      await h.press('line');
      await did();
      await h.press('done');
      await h.answered();
      await h.press('mode-select');
      h.session.choose(now().pointAt(Vector3(-400, 2500, -1000), 0.01)!);
      await h.settle();
      await h.press('tool-bend');
      await h.type('100');
      await h.press('tool-do');
      await did();
      expect(now().bends.single.radius, 100);
      expect(h.session.answer.warnings, isEmpty);

      while (h.session.canUndo) {
        await h.press('undo');
        await h.answered();
        expect(h.session.notice, isEmpty);
        if (jsonEncode(now()) == jsonEncode(start)) break;
      }
      expect(jsonEncode(now()), jsonEncode(start));
      expect(jsonEncode(await there()), jsonEncode(start));
      // And forward again.
      while (h.session.canRedo) {
        await h.press('redo');
        await h.answered();
      }
      expect(jsonEncode(await there()), jsonEncode(states.last));
    });

    copied('a box frame, and then its width is changed', (h, there) async {
      await h.press('tool-box');
      for (final digits in ['1200', '600', '750']) {
        await h.type(digits);
        await h.press('tool-do');
      }
      await h.answered();
      expect(h.session.notice, isEmpty);
      final made = await there();
      expect(made.lines, hasLength(12));
      expect(h.session.answer.freedoms, 0);
      expect(h.drawing.selection, hasLength(12));
      await h.press('mode-select');
      h.session.choose(made.sizes.singleWhere((s) => s.axis == 'x').id);
      await h.settle();
      await h.type('1500');
      await h.press('size-set');
      await h.answered();
      final now = await there();
      expect([for (final p in now.points) p.at.x.round()]..sort(), [0, 0, 0, 1500, 1500, 1500, 1500]);
      expect({for (final p in now.points) p.at.z.round()}, {0, -600});
      expect(h.session.notice, isEmpty);
    });

    copied('a side is mirrored, and follows', (h, there) async {
      await run(h, [(y, '2000'), (x, '1500')]);
      final leg = h.drawing.state.lines.first.id;
      await h.press('tool-mirror');
      expect(h.says, endsWith('mirror along X about an existing point'));
      final shown = {for (final (a, b) in h.session.look.preview.lines) piece(a, b)};
      await h.press('tool-do');
      await h.answered();
      expect(h.session.notice, isEmpty);
      final now = await there();
      expect(now.lines, hasLength(4));
      expect(_lines(now), containsAll(shown));
      expect(_lines(now), contains(piece(Vector3(3000, 0, 0), Vector3(3000, 2000, 0))));
      // The leg gets longer: so does its copy.
      await h.press('mode-select');
      h.session.choose(now.sizes.singleWhere((s) => s.lines.contains(leg)).id);
      await h.settle();
      await h.type('2400');
      await h.press('size-set');
      await h.answered();
      expect(_lines(await there()), contains(piece(Vector3(3000, 0, 0), Vector3(3000, 2400, 0))));
    });

    copied('a line split by the widest bay, and a corner too tight to bend', (h, there) async {
      await run(h, [(x, '1000'), (y, '300')]);
      await h.press('mode-select');
      h.session.choose(h.drawing.state.lines.first.id);
      await h.settle();
      await h.press('tool-split');
      await h.press('box-1');
      await h.type('300');
      final shown = h.session.look.preview.points;
      await h.press('tool-do');
      await h.answered();
      expect(h.session.notice, isEmpty);
      final now = await there();
      for (final p in shown) {
        expect(now.pointAt(p, 0.01), isNotNull);
      }
      expect(h.drawing.selection, hasLength(3));
      // Bent, and then a line too short for it: refused in words.
      await h.press('select-none');
      h.session.choose(now.pointAt(Vector3(1000, 0, 0), 0.01)!);
      await h.settle();
      await h.press('tool-bend');
      await h.type('300');
      await h.press('tool-do');
      await h.answered();
      expect(h.session.notice, isEmpty);
      expect((await there()).bends.single.radius, 300);
      await h.press('select-none');
      h.session.choose(now.sizes.singleWhere((s) => s.lines.contains(now.lines[1].id)).id);
      await h.settle();
      await h.type('200');
      await h.press('size-set');
      await h.answered();
      expect(h.session.notice, 'The lines are too short for that radius');
      await h.press('select-none');
    });
  }

  testWidgets('from the Add menu to a Sweep along it', (tester) async {
    late http.Client client;
    late String part;
    Future<dynamic> call(String method, String path, [Object? body]) async => (await tester.runAsync(() async {
          final r = http.Request(method, Uri.parse('$_server$path'))
            ..headers.addAll({'X-API-Key': _key, 'X-Document-Session': ApiConfig.sessionId, 'Content-Type': 'application/json'})
            ..body = body == null ? '' : jsonEncode(body);
          final answer = await http.Response.fromStream(await client.send(r));
          expect(answer.statusCode, inInclusiveRange(200, 299), reason: '$path ${answer.body}');
          return jsonDecode(answer.body);
        }))!;
    await tester.runAsync(() async => client = http.Client());
    await call('POST', '/document/new', {});
    part = (await call('POST', '/document/parts', {'name': 'p'}))['id'] as String;
    final p = PartHand(tester), h = ScreenHand(tester);
    // The screen closes its client when it goes.
    final screens = (await tester.runAsync(() async => [http.Client(), http.Client()]))!;
    await p.open(screens.first, partId: part);
    await p.start();
    await tester.ensureVisible(p.tile);
    await tester.tap(p.tile);
    await p.until(() => find.byType(Sketch3DScreen).evaluate().isNotEmpty);
    await h.ready();
    for (final (way, digits) in [(z, '500'), (y, '300')]) {
      await h.towards(way);
      await h.type(digits);
      await h.press('line');
    }
    await h.answered();
    await h.press('close');
    await p.until(() => p.viewport.sketchGeometries.isNotEmpty);
    final id = p.viewport.sketchGeometries.keys.single, lines = p.viewport.sketchGeometries.values.single.lineIds;
    expect(lines, hasLength(2));

    // A round bar along both lines, made here by the calls: picking the path is brief E's.
    final sketch = await call('POST', '/document/parts/$part/features/sketch', {'plane': 'XY'});
    final k = sketch['sketch_id'] as String;
    final centre = await call('POST', '/sketch/sketches/$k/points', {'x': 0, 'y': 0});
    await call('POST', '/sketch/sketches/$k/circles', {'center_point_id': centre['id'], 'radius': 10, 'angle': 0});
    await call('POST', '/document/parts/$part/sweep-features', {
      'sketch_feature_id': sketch['id'],
      'mode': 'boss',
      'path_refs': [for (final l in lines) {'sketch_3d_feature_id': id, 'sketch_3d_line_id': l}],
    });
    await tester.pumpWidget(const SizedBox());
    await p.open(screens.last, partId: part);
    await p.until(() => p.viewport.sketchGeometries.isNotEmpty);
    expect(p.viewport.bodies, hasLength(1));
    await p.editRow('Sweep 1');
    await p.until(() => find.byType(SweepPanel).evaluate().isNotEmpty);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel').last);
    await p.settle();

    // Opened from the view, the part is as it was before it: no bar.
    await p.tapInView(id, lines.first);
    await tester.tap(find.byKey(const ValueKey('selection-feature-Edit')));
    await p.until(() => find.byType(Sketch3DScreen).evaluate().isNotEmpty);
    await h.ready();
    expect(tester.widget<Sketch3DScreen>(find.byType(Sketch3DScreen)).source!.bodies, isEmpty);
    await h.swipeTo(Vector3(0, 300, 500));
    await h.tap();
    await h.towards(x);
    await h.type('200');
    await h.press('line');
    await h.press('close');
    await p.until(() => find.byType(Sketch3DScreen).evaluate().isEmpty && p.viewport.bodies.isNotEmpty);
    expect(p.viewport.sketchGeometries[id]!.lineSegments, hasLength(3));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    client.close();
  }, skip: _server == null);
}
