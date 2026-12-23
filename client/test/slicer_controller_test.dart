// The slicer's state: what it sends, when a result stops counting, late and lost answers, and what it remembers.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:vector_math/vector_math.dart' as vm;

import 'support/fake_slicer.dart';

void main() {
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;

  setUp(() async {
    await useFakeServer();
    folder = Directory.systemTemp.createTempSync('slicer-test-');
    server = FakeSlicer();
    slicer = controllerFor(server, folder);
  });

  tearDown(() async {
    slicer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });

  Future<bool> openBox({double x = 30, double y = 20, double z = 10, String name = 'My box.stl', Future<ModelUnit?> Function(LoadedModel)? askUnit}) {
    final file = File('${folder.path}/$name')..writeAsBytesSync(boxStl(x, y, z, at: const [5, -7, 3]));
    return slicer.openFile(path: file.path, name: name, extension: name.split('.').last, askUnit: askUnit ?? (_) async => fail('no question expected'));
  }

  Future<void> ready() async {
    await slicer.start();
    expect(await openBox(), isTrue);
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(done(), isTrue);
  }

  group('choosing', () {
    test('starts on the tested printer with plain PLA and the usual quality', () async {
      await slicer.start();
      expect(slicer.stage, SlicerStage.ready);
      expect(slicer.printers.map((p) => p.id), ['tested', 'square', 'round']);
      expect(slicer.printer!.id, 'tested');
      expect(slicer.filament!.id, 'pla');
      expect(slicer.quality!.id, 'normal');
      expect(slicer.number(SettingName.nozzle), 210);
      expect(slicer.canSlice, isFalse, reason: 'nothing on the plate');
    });

    test('another printer keeps the kind of filament, or takes what it has', () async {
      await slicer.start();
      await slicer.choosePrinter('round');
      expect(slicer.filament!.name, 'Generic PLA');
      await slicer.choosePrinter('square');
      expect(slicer.filament!.type, 'PETG', reason: 'it has no PLA');
      expect(slicer.printerFullyCheckable, isFalse);
    });

    test('temperatures stay with their filament, speed and layers with their quality, the rest with the part', () async {
      await slicer.start();
      slicer
        ..setSetting(SettingName.nozzle, 225.0)
        ..setSetting(SettingName.bed, 65.0)
        ..setSetting(SettingName.speed, 90.0)
        ..setSetting(SettingName.layerHeight, 0.15)
        ..setSetting(SettingName.infill, 40.0)
        ..setSetting(SettingName.supports, 'on');
      await slicer.chooseFilament('petg');
      expect(slicer.number(SettingName.nozzle), 240);
      expect(slicer.number(SettingName.bed), 75);
      expect(slicer.number(SettingName.speed), 90);
      await slicer.chooseQuality('fine');
      expect(slicer.number(SettingName.speed), 60);
      expect(slicer.number(SettingName.layerHeight), 0.1);
      expect(slicer.number(SettingName.infill), 40);
      expect(slicer.supportsOn, isTrue);
    });

    test('only the last of several quick choices counts, however late the others answer', () async {
      await slicer.start();
      final wait = Completer<void>();
      server.hold['GET /printers/square'] = wait.future;
      final first = slicer.choosePrinter('square');
      final second = slicer.choosePrinter('round');
      await second;
      expect(slicer.printer!.id, 'round');
      wait.complete();
      await first;
      expect(slicer.printer!.id, 'round');
      expect(slicer.settingUp, isFalse);
    });

    test('a choice that cannot be fetched leaves the old one, and can be tried again or dropped', () async {
      await ready();
      server.instead['GET /printers/round'] = [http.Response('bad gateway', 502), http.Response('bad gateway', 502)];
      await slicer.choosePrinter('round');
      expect(slicer.printer!.id, 'tested');
      expect(slicer.setupProblem, isNotNull);
      expect(slicer.canSlice, isFalse);
      slicer.dropSetupProblem();
      expect(slicer.canSlice, isTrue);
      await slicer.choosePrinter('round');
      await slicer.retrySetup();
      expect(slicer.printer!.id, 'round');
      expect(slicer.setupProblem, isNull);
    });

    test('the choice and the changed settings are there next time; an unknown printer is not', () async {
      await slicer.start();
      await slicer.choosePrinter('round');
      await slicer.chooseFilament('pla-x');
      slicer
        ..setSetting(SettingName.walls, 5)
        ..setSetting(SettingName.nozzle, 200.0);
      final next = controllerFor(server, folder);
      await next.start();
      expect((next.printer!.id, next.filament!.id), ('round', 'pla-x'));
      expect(next.number(SettingName.walls), 5);
      expect(next.number(SettingName.nozzle), 200);
      expect(next.isChanged(SettingName.speed), isFalse);
      next.dispose();

      server.printers.remove('round');
      final other = controllerFor(server, folder);
      await other.start();
      expect(other.printer!.id, 'tested');
      expect(other.isChanged(SettingName.nozzle), isFalse, reason: "another printer's temperature");
      other.dispose();
    });

    test('a value set back to the usual one is not a change', () async {
      await slicer.start();
      slicer.setSetting(SettingName.infill, 30.0);
      expect(slicer.isChanged(SettingName.infill), isTrue);
      slicer.setSetting(SettingName.infill, 15.0);
      expect(slicer.isChanged(SettingName.infill), isFalse);
    });

    test('limits', () async {
      await slicer.start();
      expect(slicer.checkSetting(SettingName.nozzle, 251), contains('250'));
      expect(slicer.checkSetting(SettingName.nozzle, 250), isNull);
      expect(slicer.checkSetting(SettingName.bed, 91), contains('90'));
      expect(slicer.checkSetting(SettingName.infill, 101), isNotNull);
      expect(slicer.checkSetting(SettingName.layerHeight, 0), isNotNull);
      expect(slicer.checkSetting(SettingName.speed, 80), isNull);
    });
  });

  group('no slicer', () {
    test('no server set up: nothing is asked', () async {
      await useFakeServer(connected: false);
      await slicer.start();
      expect(slicer.stage, SlicerStage.unavailable);
      expect(slicer.setupProblem!.code, kNoServer);
      expect(server.calls, isEmpty);
    });

    test('an older server, one without Orca, a refused key, no answer', () async {
      server.instead['GET /info'] = [FakeSlicer.json({'detail': 'Not Found'}, 404)];
      await slicer.start();
      expect(slicer.setupProblem!.code, kNoSlicer);
      server.installed = false;
      await slicer.start();
      expect(slicer.setupProblem!.code, 'not_installed');
      server.installed = true;
      server.instead['GET /info'] = [http.Response('{"detail":"no"}', 401)];
      await slicer.start();
      expect(slicer.setupProblem!.code, kKeyRefused);
      server.instead['GET /info'] = [http.Response('<html>', 503)];
      await slicer.start();
      expect(slicer.setupProblem!.code, kNoAnswer);
      await slicer.start();
      expect(slicer.stage, SlicerStage.ready);
      expect(ApiConfig.isConfigured, isTrue);
    });
  });

  group('the part', () {
    test('stands in the middle of the plate, and stays in the middle on another', () async {
      await ready();
      // The box runs 5..35, -7..13, 3..13 in its own file.
      expect(slicer.parts.single.rows, [1, 0, 0, 80, 0, 1, 0, 97, 0, 0, 1, -3]);
      await slicer.choosePrinter('round');
      expect(slicer.parts.single.rows, [1, 0, 0, -20, 0, 1, 0, -3, 0, 0, 1, -3]);
    });

    test('a size that looks wrong is asked about, and the answer is used', () async {
      await slicer.start();
      expect(await openBox(x: 0.06, y: 0.04, z: 0.02, askUnit: (m) async => ModelUnit.metres), isTrue);
      expect(slicer.parts.single.model.size.x, closeTo(60, 1e-3));
      expect(await openBox(x: 2000, y: 30, z: 10, askUnit: (m) async => ModelUnit.millimetres), isTrue);
      expect(slicer.parts.last.model.size.x, closeTo(2000, 1e-3));
      expect(await openBox(x: 0.5, y: 0.5, z: 0.5, askUnit: (m) async => null), isFalse);
      expect(slicer.parts, hasLength(2), reason: 'nothing was added');
      expect(slicer.opening, isFalse);
    });

    test('a file that is not a model says so', () async {
      await slicer.start();
      final file = File('${folder.path}/x.pdf')..writeAsStringSync('hello');
      expect(await slicer.openFile(path: file.path, name: 'x.pdf', extension: 'pdf', askUnit: (_) async => null), isFalse);
      expect(slicer.openProblem, allOf(contains('x.pdf'), contains('STL')));
      File('${folder.path}/y.stl').writeAsStringSync('');
      expect(await slicer.openFile(path: '${folder.path}/y.stl', name: 'y.stl', extension: 'stl', askUnit: (_) async => null), isFalse);
      expect(slicer.openProblem, contains('y.stl'));
    });

    test("the device's own limit on drawn triangles counts, also when the mesh viewer was never opened", () async {
      await useFakeServer(remembered: {'mesh_viewer_max_triangles': 5});
      await ready();
      expect(slicer.parts.single.model.mesh.triangleCount, lessThanOrEqualTo(5));
      expect(slicer.parts.single.model.stl.lengthSync(), 84 + 12 * 50);
    });

    test('the later of two files opened wins', () async {
      await slicer.start();
      final wait = Completer<ModelUnit?>();
      final slow = openBox(x: 0.1, y: 0.1, z: 0.1, name: 'slow.stl', askUnit: (_) => wait.future);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(await openBox(name: 'fast.stl'), isTrue);
      wait.complete(ModelUnit.metres);
      expect(await slow, isFalse);
      expect(slicer.parts.single.name, 'fast.stl');
    });
  });

  group('moving and turning', () {
    PlatePart part() => slicer.parts.single;
    (double, double, double) at() => (part().placement.x, part().placement.y, part().placement.turn);
    Future<void> chosen() async {
      await ready();
      slicer.select(part());
    }

    test('nothing moves until a part is selected, and opening another leaves the tools and the first where it is', () async {
      await ready();
      slicer.moveTo(x: 10);
      expect(at(), (100, 100, 0));
      slicer
        ..select(part())
        ..moveTo(x: 50)
        ..chooseTool(PartTool.turn);
      expect(at(), (50, 100, 0));
      expect(slicer.canUndo, isTrue);
      await openBox(name: 'b.stl');
      expect(slicer.selected, isNull);
      expect((slicer.parts.first.placement.x, slicer.parts.first.placement.y), (50, 100));
      slicer.undo();
      expect(at(), (50, 100, 0));
      slicer.undo();
      expect(at(), (100, 100, 0));
    });

    test('every tool is one undo step, and comes back exactly', () async {
      await chosen();
      final seen = [part().rows];
      Future<void> step(FutureOr<void> Function() action) async {
        await action();
        expect(part().rows, isNot(seen.last));
        seen.add(part().rows);
      }

      await step(() => slicer.moveTo(x: 60, y: 70));
      await step(() => slicer.turnTo(37));
      await step(() => slicer.turnBy(-90));
      await step(() => slicer.tip(TipWay.forwards));
      await step(() => slicer.tip(TipWay.sideways));
      await step(() => slicer.layOnFace(vm.Ray.originDirection(vm.Vector3(300, 71, 6), vm.Vector3(-1, 0, 0))));
      await step(slicer.centre);
      await step(() {
        slicer.beginDrag(part());
        for (var x = 100.0; x > 80; x--) {
          slicer.dragTo(part().placement.movedTo(x, 90));
        }
        expect(slicer.canUndo, isFalse, reason: 'not in the middle of a drag');
        slicer.endDrag();
      });
      for (var i = seen.length - 2; i >= 0; i--) {
        slicer.undo();
        expect(part().rows, seen[i]);
      }
      slicer.undo();
      expect(slicer.hasParts, isFalse, reason: 'opening it was the first step');
      expect(slicer.canUndo, isFalse);
      slicer.redo();
      for (var i = 1; i < seen.length; i++) {
        slicer.redo();
        expect(part().rows, seen[i]);
      }
      slicer
        ..undo()
        ..select(part())
        ..moveTo(x: 40);
      expect(slicer.canRedo, isFalse);
    });

    test('what changes nothing is no step', () async {
      await chosen();
      slicer
        ..centre()
        ..turnTo(360)
        ..beginDrag(part())
        ..dragTo(part().placement.movedTo(20, 20))
        ..endDrag(keep: false);
      expect(at(), (100, 100, 0));
      slicer.undo();
      expect(slicer.hasParts, isFalse, reason: 'the only step was opening it');
    });

    test('the matrix sent is where the part stands', () async {
      await chosen();
      slicer.moveTo(x: 60, y: 70);
      await slicer.tip(TipWay.sideways);
      slicer.turnTo(30);
      await slicer.slice();
      expect(((server.orders.single['items'] as List).single as Map)['matrix'], part().rows);
      expect(slicer.canSave, isTrue);
      slicer.turnTo(45);
      expect(slicer.outOfDate, isTrue);
      slicer.undo();
      expect(slicer.canSave, isTrue, reason: 'back where it was sliced');
    });

    test('a drag stops a running slice', () async {
      await chosen();
      server.runsFor = 1 << 30;
      final slicing = slicer.slice();
      await until(() => slicer.phase == SlicePhase.slicing);
      slicer
        ..beginDrag(part())
        ..dragTo(part().placement.movedTo(50, 50))
        ..endDrag(keep: false);
      expect(slicer.slicing, isTrue, reason: 'put back, as when a pinch began on the part');
      slicer
        ..beginDrag(part())
        ..dragTo(part().placement.movedTo(50, 50));
      expect(slicer.canSlice, isFalse, reason: 'still in the hand');
      slicer.endDrag();
      expect(slicer.slicing, isFalse);
      expect(slicer.canSlice, isTrue);
      await slicing;
      await until(() => server.deleted.isNotEmpty);
    });

    test('a drag that is put back while the part is being sent: sliced where it stood', () async {
      await chosen();
      final sent = Completer<void>();
      server.hold['POST /models'] = sent.future;
      final rows = part().rows;
      final slicing = slicer.slice();
      await until(() => server.calls.contains('POST /models'));
      slicer
        ..beginDrag(part())
        ..dragTo(part().placement.movedTo(50, 50));
      sent.complete();
      await until(() => server.orders.isNotEmpty);
      slicer.endDrag(keep: false);
      await slicing;
      expect(((server.orders.single['items'] as List).single as Map)['matrix'], rows);
      expect(slicer.canSave, isTrue);
    });

    test('an error that comes in the middle of a drag outlives it, if the part is put back', () async {
      await chosen();
      server.instead['POST /jobs'] = [FakeSlicer.refusal('slicer_failed')];
      final slicing = slicer.slice();
      slicer
        ..beginDrag(part())
        ..dragTo(part().placement.movedTo(50, 50));
      await slicing;
      slicer.endDrag(keep: false);
      expect(slicer.sliceProblem?.code, 'slicer_failed');
      expect(part().placement.x, 100);
    });

    test('supports needed is about which way up, not where', () async {
      await chosen();
      server.supportsNeeded = true;
      await slicer.slice();
      slicer
        ..moveTo(x: 50)
        ..turnTo(30);
      expect(slicer.supportsNeeded, isTrue);
      await slicer.tip(TipWay.forwards);
      expect(slicer.supportsNeeded, isNull);
      slicer.undo();
      expect(slicer.supportsNeeded, isTrue);
    });

    test('off the plate: red, no Slice, and Fix is one step', () async {
      await chosen();
      slicer.moveTo(x: 195);
      expect(part().problem, PlateProblem.offPlate);
      expect(slicer.canSlice, isFalse);
      expect(slicer.canFix(part()), isTrue);
      await slicer.fix(part());
      expect(part().problem, isNull);
      expect(slicer.canSlice, isTrue);
      expect(at().$1, closeTo(183, 0.01));
      slicer.undo();
      expect(part().problem, PlateProblem.offPlate);
    });

    test('too tall: Fix tips it over, and back onto the plate if it has to; too big for either way has none', () async {
      await slicer.start();
      await openBox(z: 190);
      expect(part().problem, PlateProblem.tooTall);
      slicer
        ..select(part())
        ..moveTo(x: 20, y: 30);
      await slicer.fix(part());
      expect(part().problem, isNull);
      expect(part().topMm, 20);
      slicer.undo();
      expect(at(), (20, 30, 0));
      slicer.remove(part());
      await openBox(x: 185, y: 185, z: 185);
      expect(part().problem, PlateProblem.tooTall);
      expect(slicer.canFix(part()), isFalse);
    });

    test('too tall: Fix takes the way over that also fits on the plate', () async {
      server.printers['round']!['outline'] = [[0, 0], [170, 0], [170, 140], [0, 140]];
      await slicer.start();
      await slicer.choosePrinter('round');
      await openBox(x: 120, y: 12, z: 185);
      await slicer.fix(part());
      expect(part().problem, isNull);
      expect(part().topMm, 120);
    });

    test('another printer: the same place from its middle, checked again, and undo goes with it', () async {
      await chosen();
      slicer.moveTo(x: 20, y: 20);
      await slicer.choosePrinter('round');
      expect(at(), (-80, -80, 0));
      expect(part().problem, PlateProblem.offPlate);
      slicer.undo();
      expect(at(), (0, 0, 0));
      slicer.redo();
      await slicer.choosePrinter('square');
      expect(at(), (70, 20, 0));
      expect(part().problem, isNull);
      slicer.moveTo(x: 20);
      expect(part().problem, PlateProblem.keepClear);
    });

    test('a printer that arrives in the middle of a drag ends it', () async {
      await chosen();
      slicer
        ..beginDrag(part())
        ..dragTo(part().placement.movedTo(30, 30));
      await slicer.choosePrinter('round');
      slicer.dragTo(part().placement.movedTo(50, 50));
      expect(at(), (0, 0, 0));
      expect(slicer.dragging, isFalse);
    });

    test('lay flat says why not, and goes back to Move when it works', () async {
      await chosen();
      slicer.chooseTool(PartTool.layFlat);
      await slicer.layOnFace(vm.Ray.originDirection(vm.Vector3(300, 300, 300), vm.Vector3(1, 0, 0)));
      expect(slicer.toolProblem, FaceProblem.missed.words);
      expect(slicer.tool, PartTool.layFlat);
      await slicer.layOnFace(vm.Ray.originDirection(vm.Vector3(300, 100, 5), vm.Vector3(-1, 0, 0)));
      expect(slicer.toolProblem, isNull);
      expect(slicer.tool, PartTool.move);
      expect(part().topMm, closeTo(30, 1e-5));
    });

    test('a thinned part is still set down by its whole shape', () async {
      // Two triangles in three are not drawn, and with them the lowest corners.
      await useFakeServer(remembered: {'mesh_viewer_max_triangles': 100000});
      await slicer.start();
      final many = Float32List.fromList([for (var i = 0; i < 25000; i++) ...boxPositions(1, 1, i == 7 ? 9 : 3, at: [i % 160, (i ~/ 160).toDouble(), i == 7 ? -6 : 0])]);
      final file = File('${folder.path}/many.stl')..writeAsBytesSync(encodeSliceStl(many));
      expect(await slicer.openFile(path: file.path, name: 'many.stl', extension: 'stl', askUnit: (_) async => null), isTrue);
      expect(part().model.mesh.triangleCount, lessThan(300000));
      slicer.select(part());
      final tipping = slicer.tip(TipWay.forwards);
      expect(slicer.tipping, isTrue);
      expect(slicer.canSlice, isFalse);
      await tipping;
      final r = part().rows;
      var low = double.infinity;
      for (var i = 0; i < many.length; i += 3) {
        final z = r[8] * many[i] + r[9] * many[i + 1] + r[10] * many[i + 2] + r[11];
        if (z < low) low = z;
      }
      expect(low, closeTo(0, 1e-4));
      // A file opened meanwhile changes nothing for it.
      final large = part(), before = large.topMm, both = slicer.tip(TipWay.sideways);
      await openBox();
      await both;
      expect(slicer.parts, hasLength(2));
      expect(large.topMm, isNot(closeTo(before, 1)));
      expect(slicer.tipping, isFalse);
    });
  });

  group('slicing', () {
    test('sends the model, where it stands and every setting', () async {
      await ready();
      slicer.setSetting(SettingName.walls, 4);
      await slicer.slice();
      expect(slicer.sliceProblem, isNull);
      expect(slicer.result!.seconds, 9600);
      expect(slicer.canSave, isTrue);
      final order = server.orders.single;
      expect((order['printer'], order['filament'], order['quality']), ('tested', 'pla', 'normal'));
      expect((order['settings'] as Map)['walls'], 4);
      expect((order['settings'] as Map).keys.toSet(), SettingName.all.toSet());
      expect(((order['items'] as List).single as Map)['matrix'], slicer.parts.single.rows);
      expect(ByteData.sublistView(server.models.single).getUint32(80, Endian.little), 12);
    });

    test('any change after slicing puts the result out of date and turns Save off; undoing it brings it back', () async {
      Future<void> changed(FutureOr<void> Function() change) async {
        await slicer.slice();
        expect(slicer.canSave, isTrue);
        await change();
        expect(slicer.outOfDate, isTrue);
        expect(slicer.canSave, isFalse);
        expect(await slicer.fetchFile(), isNull);
        expect(slicer.canSlice, isTrue);
      }

      await ready();
      await changed(() => slicer.setSetting(SettingName.infill, 30.0));
      slicer.resetSetting(SettingName.infill);
      expect(slicer.outOfDate, isFalse);
      expect(slicer.canSave, isTrue);
      await changed(() => slicer.setSetting(SettingName.supports, 'on'));
      await changed(() => slicer.chooseFilament('petg'));
      await changed(() => slicer.chooseQuality('fine'));
      await changed(() => slicer.choosePrinter('round'));
      await changed(openBox);
      expect(server.models, hasLength(1), reason: 'a model is sent once');
      await slicer.slice();
      expect(slicer.canSave, isTrue);
      expect(server.models, hasLength(2));
    });

    test('Save is off while another printer is on its way', () async {
      await ready();
      await slicer.slice();
      final wait = Completer<void>();
      server.hold['GET /printers/round'] = wait.future;
      final choosing = slicer.choosePrinter('round');
      expect(slicer.canSave, isFalse);
      expect(slicer.canSlice, isFalse);
      wait.complete();
      await choosing;
      expect(slicer.outOfDate, isTrue);
    });

    test('a change while slicing stops it, here and on the server, and its answer is ignored', () async {
      server.runsFor = 1000000;
      await ready();
      final slicing = slicer.slice();
      await until(() => slicer.phase == SlicePhase.slicing);
      slicer.setSetting(SettingName.infill, 50.0);
      expect(slicer.slicing, isFalse);
      server.runsFor = 0;
      await slicing;
      expect(slicer.result, isNull);
      await until(() => server.deleted.isNotEmpty);
      expect(server.deleted, ['job-1']);
      await slicer.slice();
      expect((server.orders.last['settings'] as Map)['infill_percent'], 50);
      expect(slicer.canSave, isTrue);
    });

    test('Cancel, also while the job is only being ordered', () async {
      await ready();
      final wait = Completer<void>();
      server.hold['POST /jobs'] = wait.future;
      final slicing = slicer.slice();
      await until(() => server.calls.contains('POST /jobs'));
      slicer.cancel();
      expect(slicer.phase, SlicePhase.idle);
      wait.complete();
      await slicing;
      await until(() => server.deleted.contains('job-1'));
      expect(slicer.result, isNull);
      expect(slicer.sliceProblem, isNull);
    });

    test('a model the server has dropped is sent again by itself, once', () async {
      await ready();
      await slicer.slice();
      server.knownModels.clear();
      slicer.setSetting(SettingName.infill, 20.0);
      await slicer.slice();
      expect(slicer.sliceProblem, isNull);
      expect(slicer.canSave, isTrue);
      expect(server.models, hasLength(2));

      server.instead['POST /jobs'] = [FakeSlicer.refusal('model_expired', status: 404), FakeSlicer.refusal('model_expired', status: 404)];
      slicer.setSetting(SettingName.infill, 25.0);
      await slicer.slice();
      expect(slicer.sliceProblem!.code, 'model_expired');
      expect(slicer.slicing, isFalse);
    });

    test('a short loss of connection does not stop a slice; a long one does', () async {
      await ready();
      server.instead['GET /jobs/*'] = [for (var i = 0; i < 5; i++) http.Response('', 502)];
      await slicer.slice();
      expect(slicer.canSave, isTrue);
      server.instead['GET /jobs/*'] = [for (var i = 0; i < 20; i++) http.Response('', 502)];
      slicer.setSetting(SettingName.infill, 20.0);
      await slicer.slice();
      expect(slicer.sliceProblem!.code, kNoAnswer);
      expect(slicer.canSlice, isTrue);
    });

    test('no network fails at once, many times: the slice is given time all the same', () async {
      final own = controllerFor(server, folder, patience: const Duration(minutes: 1));
      await own.start();
      File('${folder.path}/b.stl').writeAsBytesSync(boxStl(10, 10, 10));
      await own.openFile(path: '${folder.path}/b.stl', name: 'b.stl', extension: 'stl', askUnit: (_) async => null);
      server.instead['GET /jobs/*'] = [for (var i = 0; i < 100; i++) http.Response('', 502)];
      await own.slice();
      expect(own.canSave, isTrue);
      expect(server.orders, hasLength(1));
      own.dispose();
    });

    test('leaving the screen while the job is being ordered: it is still dropped on the server', () async {
      final own = controllerFor(server, folder);
      await own.start();
      File('${folder.path}/b.stl').writeAsBytesSync(boxStl(10, 10, 10));
      await own.openFile(path: '${folder.path}/b.stl', name: 'b.stl', extension: 'stl', askUnit: (_) async => null);
      final wait = Completer<void>();
      server.hold['POST /jobs'] = wait.future;
      final slicing = own.slice();
      await until(() => server.calls.contains('POST /jobs'));
      expect(own.phase, SlicePhase.ordering);
      own.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(server.closed, isFalse, reason: 'hanging up now would lose the answer');
      expect(folder.listSync().whereType<Directory>(), isEmpty, reason: 'the files do not wait for the server');
      wait.complete();
      await slicing;
      await until(() => server.closed);
      expect(server.deleted, ['job-1']);
    });

    test('an order may take longer to answer than anything else', () {
      final api = SlicerApi(httpClient: server.client);
      expect(api.orderTimeout, greaterThan(const Duration(minutes: 1)));
      expect(api.orderTimeout, greaterThan(api.timeout));
    });

    for (final code in kSlicerErrorWords.keys) {
      test('error $code gives words a person can read', () async {
        final bare = SlicerApiException(code);
        expect(bare.message, isNot(contains('_')));
        expect(bare.message, endsWith('.'));
        if (code == 'model_expired') return; // answered by sending it again: above
        await ready();
        server.instead['GET /jobs/*'] = [
          FakeSlicer.json({'state': 'failed', 'error': {'code': code, 'message': '', 'field': 'nozzle_c'}, 'result': null}),
          if (code == kNoAnswer) for (var i = 0; i < 20; i++) http.Response('', 502),
        ];
        await slicer.slice();
        expect(slicer.sliceProblem!.message, bare.message);
        expect(slicer.sliceProblem!.field, 'nozzle_c');
        expect(slicer.canSave, isFalse);
        slicer.setSetting(SettingName.infill, 33.0);
        expect(slicer.sliceProblem, isNull, reason: 'it was about the settings before');
      });
    }

    test("the server's own words are kept, and a new code still reads as something", () async {
      await ready();
      server.instead['POST /jobs'] = [FakeSlicer.refusal('too_tall', message: 'It is 300 mm tall.', field: 'items[0]')];
      await slicer.slice();
      expect(slicer.sliceProblem!.message, 'It is 300 mm tall.');
      expect(SlicerApiException('brand_new').message, contains('brand_new'));
    });

    test('supports: needed until a slice without them says otherwise, and known while they are on', () async {
      server.supportsNeeded = true;
      await ready();
      expect(slicer.supportsNeeded, isNull);
      await slicer.slice();
      expect(slicer.supportsNeeded, isTrue);
      slicer.setSetting(SettingName.supports, 'on');
      server.supportsNeeded = false;
      await slicer.slice();
      expect(slicer.supportsNeeded, isTrue, reason: 'with supports on the slicer has nothing to complain of');
      await openBox();
      expect(slicer.supportsNeeded, isTrue, reason: 'one part that needs them is enough');
      slicer.remove(slicer.parts.first);
      expect(slicer.supportsNeeded, isNull, reason: 'nothing is known of the new one');
    });

    test('leaving the screen drops the job on the server', () async {
      server.runsFor = 1000000;
      final own = controllerFor(server, folder);
      await own.start();
      File('${folder.path}/b.stl').writeAsBytesSync(boxStl(10, 10, 10));
      await own.openFile(path: '${folder.path}/b.stl', name: 'b.stl', extension: 'stl', askUnit: (_) async => null);
      final slicing = own.slice();
      await until(() => own.phase == SlicePhase.slicing);
      own.dispose();
      await slicing;
      await until(() => server.deleted.contains('job-1'));
      await until(() => !folder.listSync().any((f) => f is Directory));
    });
  });

  group('the best way up', () {
    // The box is 30 x 20 x 10. On its front side it is 20 high, on its left one 30.
    final front = {'matrix': [1, 0, 0, 80, 0, 0, 1, 97, 0, -1, 0, 13], 'note': 'front'};
    final left = {'matrix': [0, 0, -1, 108, 0, 1, 0, 97, 1, 0, 0, -5], 'note': 'left'};
    final asItIs = {'matrix': [0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0], 'note': 'the same, turned'};
    final under = {'matrix': [1, 0, 0, 80, 0, -1, 0, 97, 0, 0, -1, 13], 'note': 'under'};
    double up(Map<String, dynamic> order) => (((order['items'] as List).single as Map)['matrix'] as List)[8].toDouble() as double;

    setUp(() => server.sliced = (order) {
          final off = (order['settings'] as Map)['supports'] == 'off';
          return up(order) == 1 ? (seconds: 1000, supportsNeeded: false) : (seconds: off ? 900 : 2000, supportsNeeded: off);
        });

    test('each is sliced as it would really be printed, the one it stands in first, one at a time', () async {
      await ready();
      server.waysUp = [front, asItIs, left, under];
      final search = slicer.findWaysUp()!;
      expect(search.fastest, isNull);
      await search.search();
      expect(search.finished, isTrue);
      expect(search.ways!.map((w) => w.note), ['How it stands now', 'front', 'left', 'under']);
      expect(search.ways!.map((w) => (w.result!.seconds, w.supports)), [(2000, true), (2000, true), (1000, false), (2000, true)]);
      expect(search.fastest!.note, 'left');
      expect(server.models, hasLength(1));
      expect(server.orders, hasLength(7));
      expect(slicer.parts.single.topMm, 10, reason: 'nothing has moved');
      expect(slicer.result, isNull);
      search.dispose();
      await until(() => server.deleted.toSet().length == 7);
    });

    test('picking one is one undo step, supports too, and its file is ready to save', () async {
      await ready();
      server.waysUp = [front, left];
      slicer
        ..setSetting(SettingName.supports, 'on')
        ..setSetting(SettingName.infill, 30.0);
      await slicer.slice();
      final before = slicer.parts.single.placement;
      final search = slicer.findWaysUp()!;
      await search.search();
      slicer.chooseWayUp(search, search.fastest!);
      search.dispose();
      final at = slicer.parts.single.placement;
      expect(at.foot.height, 30);
      expect((at.x, at.y), (100, 100), reason: 'where it was');
      expect(at.rows.last, closeTo(-5, 1e-6));
      expect(slicer.supportsOn, isFalse);
      expect(slicer.supportsNeeded, isFalse);
      expect(slicer.result!.seconds, 1000);
      expect(slicer.canSave, isTrue);
      expect(await slicer.fetchFile(), isNotNull);
      final job = server.calls.lastWhere((c) => c.endsWith('/gcode')).split('/')[2];
      expect(server.deleted, isNot(contains(job)));
      slicer.undo();
      expect(slicer.parts.single.placement, same(before));
      expect(slicer.supportsOn, isTrue);
      expect(slicer.canSave, isFalse);
      slicer.redo();
      expect(slicer.parts.single.placement, same(at));
      expect(slicer.supportsOn, isFalse);
      expect(slicer.canSave, isTrue);
    });

    test('a step before it does not touch supports', () async {
      await ready();
      server.waysUp = [left];
      slicer
        ..select(slicer.parts.single)
        ..moveTo(x: 90);
      final search = slicer.findWaysUp()!;
      await search.search();
      slicer
        ..chooseWayUp(search, search.fastest!)
        ..undo()
        ..setSetting(SettingName.supports, 'on')
        ..undo();
      expect(slicer.supportsOn, isTrue);
      expect(slicer.parts.single.placement.x, 100);
      search.dispose();
    });

    test('none, or only the way it stands: nothing is sliced', () async {
      await ready();
      for (final answer in [<Map<String, dynamic>>[], [asItIs]]) {
        server.waysUp = answer;
        final search = slicer.findWaysUp()!;
        await search.search();
        expect(search.finished, isTrue);
        expect(search.ways!.single.isNow, isTrue);
        search.dispose();
      }
      expect(server.orders, isEmpty);
    });

    test('a part too tall as it stands is still offered the other ways', () async {
      await slicer.start();
      await openBox(z: 190);
      expect(slicer.canSlice, isFalse);
      server.waysUp = [{'matrix': [1, 0, 0, 80, 0, 0, 1, -3, 0, -1, 0, 13], 'note': 'front'}];
      final search = slicer.findWaysUp()!;
      await search.search();
      expect(search.ways!.single.note, 'front');
      slicer.chooseWayUp(search, search.ways!.single);
      expect(slicer.misplaced, isEmpty);
      search.dispose();
    });

    test('stopped half way: the running job is dropped, and those that are done', () async {
      await ready();
      server.waysUp = [front, left];
      final search = slicer.findWaysUp()!;
      final hold = Completer<void>();
      unawaited(search.search());
      await until(() => search.ways?.first.result != null);
      server.hold['GET /jobs/*'] = hold.future;
      final sent = server.orders.length;
      search.dispose();
      hold.complete();
      await until(() => server.deleted.toSet().length >= sent);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(server.deleted.toSet(), hasLength(server.orders.length), reason: 'nothing is left on the server');
      expect(server.orders.length, lessThan(6));
      expect(slicer.canSlice, isTrue);
    });

    test('a full queue stops it, and it goes on from there; a way that cannot be sliced does not stop the rest', () async {
      await ready();
      server.waysUp = [front, left];
      final search = slicer.findWaysUp()!;
      server.instead['POST /jobs'] = [
        FakeSlicer.refusal('slicer_failed', message: 'It broke.'),
        FakeSlicer.refusal('queue_full', status: 503),
      ];
      await search.search();
      expect(search.problem!.code, 'queue_full');
      expect(search.finished, isFalse);
      expect(search.ways!.map((w) => w.problem?.code), ['slicer_failed', null, null]);
      await search.search();
      expect(search.finished, isTrue);
      expect(search.ways!.map((w) => w.result?.seconds), [null, 2000, 1000]);
      expect(server.calls.where((c) => c == 'POST /orient'), hasLength(1));
      search.dispose();
    });

    test('one that only works with supports is sliced with them; one whose rim goes off the plate is tried in the middle', () async {
      await ready();
      slicer
        ..select(slicer.parts.single)
        ..moveTo(x: 16);
      server.waysUp = [left];
      server.instead['POST /jobs'] = [
        FakeSlicer.refusal('empty_layer'), // as it stands, without supports
        FakeSlicer.json({'job_id': 'job-1'}),
        FakeSlicer.refusal('off_plate'),
      ];
      server.orders.add({'items': [{'matrix': List.filled(12, 0)}], 'settings': {'supports': 'on'}});
      final search = slicer.findWaysUp()!;
      await search.search();
      expect(search.ways!.map((w) => (w.result?.seconds, w.supports)), [(2000, true), (1000, false)]);
      expect(search.ways!.last.placement.x, closeTo(100, 1), reason: "the server's own place");
      search.dispose();
    });

    test('in the middle already: a way that goes off the plate is not tried there again', () async {
      await ready();
      server.waysUp = [left];
      server.instead['POST /jobs'] = [FakeSlicer.refusal('slicer_failed'), FakeSlicer.refusal('off_plate')];
      final search = slicer.findWaysUp()!;
      await search.search();
      expect(search.ways!.map((w) => w.problem?.code), ['slicer_failed', 'off_plate']);
      expect(server.orders, isEmpty);
      search.dispose();
    });

    test('a job the app lost sight of is dropped on the server', () async {
      await ready();
      server
        ..waysUp = [left]
        ..instead['GET /jobs/*'] = List.generate(8, (_) => http.Response('', 502));
      final search = slicer.findWaysUp()!;
      await search.search();
      expect(search.problem!.code, kNoAnswer);
      await until(() => server.deleted.contains('job-1'));
      search.dispose();
    });

    test('a model the server has dropped is sent again; an odd answer is a problem, not a crash', () async {
      await ready();
      server.waysUp = [left];
      await slicer.slice();
      server.knownModels.clear();
      var search = slicer.findWaysUp()!;
      await search.search();
      expect(search.finished, isTrue);
      expect(server.models, hasLength(2));
      search.dispose();
      server.waysUp = [{'matrix': [1, 2], 'note': 'odd'}];
      search = slicer.findWaysUp()!;
      await search.search();
      expect(search.problem!.code, kBadAnswer);
      search.dispose();
    });

    test('not offered by an older server, or one whose health cannot be read; the slicer works all the same', () async {
      server.instead['GET /health'] = [FakeSlicer.json({'status': 'ok'}), http.Response('', 502)];
      for (var i = 0; i < 2; i++) {
        await ready();
        expect(slicer.offersWaysUp, isFalse);
        expect(slicer.findWaysUp(), isNull);
        expect(slicer.canSlice, isTrue);
      }
    });
  });

  group('the file', () {
    test('arrives whole, under a short plain name', () async {
      await ready();
      await slicer.slice();
      final file = await slicer.fetchFile();
      expect(file!.path, endsWith('${Platform.pathSeparator}My-box.gcode'));
      expect(file.readAsBytesSync(), server.gcode);
      expect(slicer.saving, isFalse);
    });

    test('half a file is never handed over', () async {
      await ready();
      await slicer.slice();
      server.instead['GET /jobs/*/gcode'] = [];
      server.instead['GET /jobs/*'] = [];
      server.gcode = server.gcode.sublist(0, 5);
      expect(await slicer.fetchFile(), isNull);
      expect(slicer.sliceProblem!.code, kShortFile);
      expect(folder.listSync(recursive: true).where((f) => f.path.endsWith('.gcode')), isEmpty);
    });

    test('a change while it is on its way: not handed over', () async {
      await ready();
      await slicer.slice();
      final wait = Completer<void>();
      server.hold['GET /jobs/*/gcode'] = wait.future;
      final fetching = slicer.fetchFile();
      await until(() => server.calls.last.endsWith('/gcode'));
      slicer.setSetting(SettingName.infill, 99.0);
      wait.complete();
      expect(await fetching, isNull);
    });

    test('one the server has cleared away: slice again', () async {
      await ready();
      await slicer.slice();
      server.instead['GET /jobs/*/gcode'] = [FakeSlicer.refusal('unknown_job', status: 404)];
      expect(await slicer.fetchFile(), isNull);
      expect(slicer.sliceProblem!.code, 'unknown_job');
      expect(slicer.canSave, isFalse);
      expect(slicer.canSlice, isTrue);
    });

    test('the price is asked once for each filament, remembered, and left out until there is one', () async {
      await ready();
      expect(slicer.asksPrice, isFalse);
      await slicer.slice();
      expect(slicer.asksPrice, isTrue);
      expect(slicer.costText, isNull);
      await slicer.setPrice(null);
      expect(slicer.asksPrice, isFalse);
      await slicer.setPrice(25, currency: '€');
      expect(slicer.costText, '€0.50');
      await slicer.chooseFilament('petg');
      expect(slicer.costText, isNull);
      expect(slicer.asksPrice, isTrue);
    });

    test('the first file for a printer and filament is marked as such', () async {
      await ready();
      expect(slicer.firstPrint, isTrue);
      await slicer.noteSaved(printer: slicer.printer!.id, filament: slicer.filament!.id);
      expect(slicer.firstPrint, isFalse);
      await slicer.chooseFilament('petg');
      expect(slicer.firstPrint, isTrue);
    });
  });
}
