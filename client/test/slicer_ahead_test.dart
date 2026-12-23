// The time slider's state: slicing stops ahead without being in anybody's way, locks, and typed times.
import 'dart:async';
import 'dart:io';

import 'package:didsa_cad_client/mesh_viewer/mesh_data.dart';
import 'package:didsa_cad_client/slicer/print_warnings.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:didsa_cad_client/slicer/time_ladder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/fake_slicer.dart';

void main() {
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;

  /// Thicker layers and more speed are quicker, so that every stop has a time of its own.
  int secondsOf(Map<String, dynamic> order) {
    final s = order['settings'] as Map;
    double of(String name) => (s[name] as num).toDouble();
    return (1000 / of('layer_height_mm') - 2 * of('speed_mm_s') + 100 * of('walls') + 10 * of('infill_percent')).round();
  }

  setUp(() async {
    await useFakeServer();
    folder = Directory.systemTemp.createTempSync('slicer-ahead-');
    server = FakeSlicer()
      ..features = ['slicer', kSendFeature, kBackgroundFeature]
      ..sliced = (order) => (seconds: secondsOf(order), supportsNeeded: false);
    slicer = controllerFor(server, folder);
  });

  tearDown(() async {
    slicer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });

  Future<bool> openBox({double x = 30}) {
    final file = File('${folder.path}/box.stl')..writeAsBytesSync(boxStl(x, 20, 10));
    return slicer.openFile(path: file.path, name: 'box.stl', extension: 'stl', askUnit: (_) async => null);
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 600 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(done(), isTrue, reason: 'waited too long');
  }

  Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 60));
  int real() => slicer.timeStops.where((s) => s.real).length;
  List<double> layers() => [for (final o in server.orders) ((o['settings'] as Map)['layer_height_mm'] as num).toDouble()];
  LadderStop stop(int rung) => slicer.timeStops.map((s) => s.stop).singleWhere((s) => s.rung == rung);
  List<String> undropped() => [for (var i = 1; i <= server.orders.length; i++) if (!server.deleted.contains('job-$i')) 'job-$i'];

  Future<void> allReal() async {
    await slicer.start();
    await openBox();
    await until(() => real() == 8);
  }

  group('ahead', () {
    test('all eight stops get their real time by themselves, one at a time, the nearest first', () async {
      await slicer.start();
      final seen = <int>{};
      slicer.addListener(() => seen.add(server.orders.length - slicer.timeStops.where((s) => s.real).length));
      await openBox();
      await until(() => real() == 8);
      expect(server.orders, hasLength(8));
      expect(server.orders.every((o) => o['background'] == true), isTrue);
      expect(server.models, hasLength(1));
      expect(seen.every((n) => n <= 1), isTrue, reason: 'never two on the server');
      expect(layers().take(3), [0.2, 0.24, 0.16], reason: 'the one chosen, then either side');
      final times = [for (final s in slicer.timeStops) s.seconds!];
      expect(times, orderedEquals(times.toList()..sort((a, b) => b.compareTo(a))));
      // And the one on the screen is there to save, without a tap on Slice.
      expect(slicer.result!.seconds, times[slicer.stopIndex]);
      expect(slicer.canSave, isTrue);
    });

    test('moving to a stop that is known shows its result at once, and its file is the one saved', () async {
      await allReal();
      slicer.chooseStop(stop(1));
      expect(slicer.number(SettingName.layerHeight), 0.24);
      expect(slicer.outOfDate, isFalse);
      final job = 1 + server.orders.indexWhere((o) => (o['settings'] as Map)['layer_height_mm'] == 0.24 && (o['settings'] as Map)['speed_mm_s'] == 60);
      server.calls.clear();
      expect(await slicer.fetchFile(), isNotNull);
      expect(server.calls, contains('GET /jobs/job-$job/gcode'));
      await quiet();
      expect(server.orders, hasLength(8), reason: 'nothing is sliced twice');
    });

    test('an older server is never asked: Slice works as ever, and the other times are about', () async {
      server.features = ['slicer', kSendFeature];
      await slicer.start();
      await openBox();
      await quiet();
      expect(server.orders, isEmpty);
      expect(slicer.timeStops.every((s) => s.seconds == null), isTrue);
      await slicer.slice();
      await quiet();
      expect(server.orders.single.containsKey('background'), isFalse);
      expect(real(), 1);
      expect(slicer.timeStops.every((s) => s.seconds != null), isTrue);
      slicer.chooseStop(stop(2));
      expect(slicer.outOfDate, isTrue);
      await slicer.slice();
      expect(real(), 2);
      slicer.chooseStop(stop(0));
      expect(slicer.canSave, isTrue, reason: 'the first one is still there');
      expect(server.orders, hasLength(2));
    });

    test('a large part: only the stop chosen, and moving on stops the one before', () async {
      slicer.dispose();
      slicer = controllerFor(server, folder, bigFrom: const Duration(microseconds: -1));
      await slicer.start();
      await openBox();
      await until(() => real() == 1);
      await quiet();
      expect(server.orders, hasLength(1));
      server.busy = true;
      slicer.chooseStop(stop(2));
      await until(() => server.orders.length == 2);
      slicer.chooseStop(stop(4));
      await until(() => server.orders.length == 3);
      expect(server.deleted, ['job-2']);
      server.busy = false;
      await until(() => real() == 2);
      await quiet();
      expect(server.orders, hasLength(3));
      expect(slicer.canSave, isTrue);
    });

    test('a file of more than 20 MB is not sent before Slice is tapped', () async {
      slicer.dispose();
      slicer = controllerFor(server, folder, loader: ({required path, required name, required extension, required unit, required folder, required maxDrawnTriangles, pose}) async {
        final m = await loadHere(path: path, name: name, extension: extension, unit: unit, folder: folder, maxDrawnTriangles: maxDrawnTriangles);
        final mesh = DecodedMesh(positions: m.mesh.positions, normals: m.mesh.normals, uvs: m.mesh.uvs, sourceTriangleCount: kMostSentUnasked + 1);
        return LoadedModel(name: m.name, stl: m.stl, mesh: mesh, min: m.min, max: m.max, unit: m.unit, foot: m.foot);
      });
      await slicer.start();
      await openBox();
      await quiet();
      expect(server.models, isEmpty);
      await slicer.slice();
      await until(() => real() == 8);
      expect(server.models, hasLength(1));

      // The server clears it away. Moving things about does not send it again; Slice does.
      server.knownModels.clear();
      slicer.setSetting(SettingName.supports, 'on');
      await until(() => slicer.parts.single.model.modelId == null);
      await quiet();
      slicer.chooseStop(stop(2));
      await quiet();
      expect(server.models, hasLength(1));
      expect(slicer.timing, isFalse);
      await slicer.slice();
      expect(slicer.canSave, isTrue);
      expect(server.models, hasLength(2));
    });

    test('while the first slice is on its way, the screen has been told so', () async {
      slicer.dispose();
      slicer = controllerFor(server, folder, pause: const Duration(milliseconds: 20));
      server.busy = true;
      await slicer.start();
      bool? told;
      slicer.addListener(() => told = slicer.timing);
      await openBox();
      expect(told, isTrue, reason: 'also in the moment before it is sent');
      await until(() => server.orders.length == 1);
      await quiet();
      expect(told, isTrue);
    });

    test('changed and put back before the new slice is done: the other stops still get their times', () async {
      await allReal();
      server.busy = true;
      final part = slicer.parts.single, at = part.placement;
      slicer
        ..beginDrag(part)
        ..dragTo(at.movedTo(at.x + 9, at.y))
        ..endDrag();
      await until(() => server.orders.length == 9);
      slicer.undo();
      server.busy = false;
      await until(() => real() == 8);
    });

    test('a way up that was picked: its own slice is kept, and the other stops get their times', () async {
      await allReal();
      server.waysUp = [
        {'matrix': [1, 0, 0, 0, 0, 0, -1, 0, 0, 1, 0, 0], 'note': 'On its side'},
      ];
      final search = slicer.findWaysUp()!;
      await search.search();
      final way = search.ways!.singleWhere((w) => !w.isNow);
      slicer.chooseWayUp(search, way);
      expect(slicer.canSave, isTrue);
      search.dispose();
      await until(() => real() == 8);
    });

    test('Slice, while just that is being sliced ahead: the same job, hurried', () async {
      server.busy = true;
      await slicer.start();
      await openBox();
      await until(() => server.orders.length == 1);
      final slicing = slicer.slice();
      expect(slicer.slicing, isTrue);
      await slicing;
      expect(server.hurried, ['job-1']);
      expect(server.orders, hasLength(1));
      expect(slicer.canSave, isTrue);
      expect(server.deleted, isEmpty);
    });

    test('Slice, while the part is still being sent for another stop: it is sent once', () async {
      final wait = Completer<void>();
      server.hold['POST /models'] = wait.future;
      await slicer.start();
      await openBox();
      await until(() => server.calls.contains('POST /models'));
      slicer.chooseStop(stop(3));
      final slicing = slicer.slice();
      await quiet();
      wait.complete();
      await slicing;
      expect(slicer.canSave, isTrue);
      expect(server.models, hasLength(1));
      expect(server.orders.where((o) => o['background'] != true), hasLength(1));
      await until(() => real() == 8);
      expect(server.orders, hasLength(8));
    });

    test('moving the slider while the part is being sent does not send it again', () async {
      final wait = Completer<void>();
      server.hold['POST /models'] = wait.future;
      await slicer.start();
      await openBox();
      await until(() => server.calls.contains('POST /models'));
      for (final rung in [1, 2, 3]) {
        slicer.chooseStop(stop(rung));
        await quiet();
      }
      wait.complete();
      await until(() => real() == 8);
      expect(server.models, hasLength(1));
      expect(server.orders, hasLength(8));
      expect(layers().first, 0.28);
    });

    test('Cancel: it does not start again by itself until something is changed', () async {
      server.busy = true;
      await slicer.start();
      await openBox();
      await until(() => server.orders.length == 1);
      unawaited(slicer.slice());
      slicer.cancel();
      server.busy = false;
      await quiet();
      expect(server.deleted, ['job-1']);
      expect(server.orders, hasLength(1));
      expect(slicer.result, isNull);
      slicer.chooseStop(stop(1));
      await until(() => real() == 8);
    });

    test('a part that is changed: what was sliced of it is dropped, and a late answer is ignored', () async {
      await allReal();
      server.busy = true;
      slicer.setSetting(SettingName.supports, 'on');
      await until(() => server.orders.length == 9);
      expect(real(), 0);
      expect(slicer.outOfDate, isTrue);
      final wait = Completer<void>();
      server
        ..hold['GET /jobs/*'] = wait.future
        ..busy = false;
      await quiet();
      await openBox(x: 40);
      server.hold.clear();
      wait.complete();
      await until(() => real() == 8);
      expect(server.models, hasLength(2));
      expect([for (final item in server.orders.last['items'] as List) (item as Map)['model_id']], ['model-1', 'model-2']);
      await until(() => undropped().length == 8);
      expect(server.deleted, contains('job-9'));
    });

    test('a drag that is put back drops nothing; one that is not starts anew', () async {
      await allReal();
      final part = slicer.parts.single, at = part.placement;
      slicer
        ..beginDrag(part)
        ..dragTo(at.movedTo(at.x + 9, at.y))
        ..endDrag(keep: false);
      await quiet();
      expect((real(), server.orders.length, server.deleted.length), (8, 8, 0));
      slicer
        ..beginDrag(part)
        ..dragTo(at.movedTo(at.x + 9, at.y));
      await quiet();
      expect(server.orders, hasLength(8), reason: 'not while it is in the hand');
      slicer.endDrag();
      await until(() => real() == 8 && server.orders.length == 16);
    });

    test('leaving the screen drops them all, the one on its way too', () async {
      await slicer.start();
      // At the moment itself: a look every so often may miss it.
      slicer.addListener(() => server.busy = real() >= 3);
      await openBox();
      await until(() => server.orders.length == 4);
      await quiet();
      expect(real(), 3);
      slicer.dispose();
      await until(() => server.closed);
      expect(undropped(), isEmpty);
      final asked = server.orders.length;
      await quiet();
      expect(server.orders, hasLength(asked));
      slicer = controllerFor(server, folder);
    });

    test('while ways up are compared nothing new is sliced ahead, and afterwards it goes on', () async {
      server.busy = true;
      await slicer.start();
      await openBox();
      await until(() => server.orders.length == 1);
      final search = slicer.findWaysUp()!;
      server.busy = false;
      await quiet();
      expect(server.orders, hasLength(1));
      search.dispose();
      await until(() => real() == 8);
    });

    test('a stop that cannot be sliced does not stop the rest; what would meet them all does', () async {
      server.fails = (order) => (order['settings'] as Map)['layer_height_mm'] == 0.24 ? 'unsafe_gcode' : null;
      await slicer.start();
      await openBox();
      await until(() => server.orders.length == 8);
      await until(() => real() == 6);
      expect(slicer.sliceProblem, isNull, reason: 'nobody asked for those');
      expect(slicer.timeStops.every((s) => s.seconds != null), isTrue);
      server.fails = (_) => 'mesh_open';
      await openBox(x: 41);
      await until(() => server.orders.length == 9);
      await quiet();
      expect(server.orders, hasLength(9));
      await slicer.slice();
      expect(slicer.sliceProblem!.code, 'mesh_open');
    });

    test('a full queue is not asked over and over, and Slice still works', () async {
      server.instead['POST /jobs'] = [FakeSlicer.refusal('queue_full', status: 503)];
      await slicer.start();
      await openBox();
      await until(() => server.calls.contains('POST /jobs'));
      await quiet();
      expect(server.calls.where((c) => c == 'POST /jobs'), hasLength(1));
      expect(slicer.sliceProblem, isNull);
      await slicer.slice();
      expect(slicer.canSave, isTrue);
    });

    test('a file the server has cleared away is sliced again by itself', () async {
      await allReal();
      server.instead['GET /jobs/*/gcode'] = [FakeSlicer.refusal('unknown_job', status: 404)];
      expect(await slicer.fetchFile(), isNull);
      await until(() => slicer.canSave);
      expect(server.orders, hasLength(9));
      expect(await slicer.fetchFile(), isNotNull);
    });
  });

  group('the settings', () {
    test('move with the slider, and are not remembered as set by hand', () async {
      await slicer.start();
      slicer.chooseStop(stop(4));
      expect([for (final n in [SettingName.layerHeight, SettingName.speed, SettingName.walls, SettingName.infill]) slicer.number(n)], [0.28, isNot(60), 2, 10]);
      expect(slicer.isChanged(SettingName.walls), isTrue);
      expect(slicer.isLocked(SettingName.walls), isFalse);
      expect([slicer.number(SettingName.nozzle), slicer.supportsOn, slicer.setting(SettingName.bedGrip)], [210, false, 'auto']);
      slicer.chooseStop(stop(0));
      expect(slicer.settings.keys.any(slicer.isChanged), isFalse);
    });

    test('one set by hand is locked, also at its usual value, and handed back at the padlock', () async {
      await slicer.start();
      slicer.setSetting(SettingName.layerHeight, 0.2);
      expect(slicer.isLocked(SettingName.layerHeight), isTrue);
      expect(slicer.isChanged(SettingName.layerHeight), isFalse);
      slicer.chooseStop(stop(3));
      expect(slicer.number(SettingName.layerHeight), 0.2);
      expect(slicer.number(SettingName.speed), 90);
      slicer.unlock(SettingName.layerHeight);
      expect(slicer.number(SettingName.layerHeight), 0.28, reason: 'where the slider stands');
      // Back to the usual one means just that, wherever the slider is.
      slicer.resetSetting(SettingName.layerHeight);
      expect((slicer.number(SettingName.layerHeight), slicer.isLocked(SettingName.layerHeight)), (0.2, true));
      slicer.setSetting(SettingName.supports, 'on');
      expect(slicer.isLocked(SettingName.supports), isFalse, reason: 'the slider never moves it');
    });

    test('everything locked: one stop; each handed back brings some again, and the slider keeps its place', () async {
      await slicer.start();
      slicer
        ..chooseStop(stop(-2))
        ..setSettings({SettingName.layerHeight: 0.18, SettingName.speed: 45.0, SettingName.walls: 4, SettingName.infill: 20.0});
      expect(slicer.timeStops, hasLength(1));
      expect(slicer.settings, containsPair(SettingName.walls, 4));
      slicer.unlock(SettingName.walls);
      expect(slicer.timeStops, hasLength(2));
      expect(slicer.number(SettingName.walls), 3);
      for (final name in kLadderSettings) {
        slicer.unlock(name);
      }
      expect(slicer.timeStops[slicer.stopIndex].stop.rung, -2);
    });

    test('are there next time, with the slider and what matters most; another quality starts from its own middle', () async {
      await slicer.start();
      slicer
        ..choosePriority(PrintPriority.strength)
        ..chooseStop(stop(3))
        ..setSetting(SettingName.infill, 30.0);
      final settings = slicer.settings;
      final next = controllerFor(server, folder);
      await next.start();
      expect(next.priority, PrintPriority.strength);
      expect(next.settings, settings);
      expect([for (final n in kLadderSettings) if (next.isLocked(n)) n], [SettingName.infill]);
      await next.chooseQuality('fine');
      expect(next.number(SettingName.layerHeight), 0.1);
      expect(next.number(SettingName.speed), 60);
      expect(next.number(SettingName.infill), 30);
      next.dispose();
    });
  });

  test('a typed time goes to the nearest stop, and says when it is out of reach', () async {
    await slicer.start();
    expect(slicer.chooseTime(3600), isNull, reason: 'no time is known yet');
    await openBox();
    await until(() => real() == 8);
    final times = [for (final s in slicer.timeStops) s.seconds!];
    expect(slicer.chooseTime(times[5] + 1), TargetReach.reached);
    expect(slicer.stopIndex, 5);
    expect(slicer.chooseTime(1), TargetReach.tooFast);
    expect(slicer.stopIndex, 7);
    expect(slicer.chooseTime(1e6), TargetReach.tooSlow);
    expect(slicer.stopIndex, 0);
  });

  test("each stop's colour is its own worst warning", () async {
    server.sliced = (order) => (seconds: secondsOf(order), supportsNeeded: (order['settings'] as Map)['layer_height_mm'] == 0.28);
    await allReal();
    expect([for (final s in slicer.timeStops) s.level], [null, null, null, null, null, null, WarningLevel.red, WarningLevel.red], reason: 'supports are needed only there');
    server.sliced = (order) => (seconds: secondsOf(order), supportsNeeded: false);
    slicer.setSetting(SettingName.bed, 60.0);
    await until(() => real() == 8);
    expect([for (final s in slicer.timeStops) s.level?.name], [null, null, null, null, null, null, 'yellow', 'orange']);
  });

  test('a short loss of the connection is waited for while a stop is sliced ahead', () async {
    server.instead['GET /jobs/*'] = [http.Response('bad gateway', 502)];
    await allReal();
    expect(server.orders, hasLength(8));
  });
}
