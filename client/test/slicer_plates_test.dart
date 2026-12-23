// Several parts on several plates: adding, copies, arranging, overlaps, size, undo across all of it, and each plate's own result.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'support/fake_slicer.dart';

void main() {
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;

  setUp(() async {
    await useFakeServer();
    folder = Directory.systemTemp.createTempSync('slicer-plates-');
    server = FakeSlicer();
    slicer = controllerFor(server, folder);
    await slicer.start();
  });

  tearDown(() async {
    slicer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });

  Future<PlatePart> open({double x = 30, double y = 20, double z = 10, String name = 'bracket.stl'}) async {
    final file = File('${folder.path}/$name')..writeAsBytesSync(boxStl(x, y, z));
    expect(await slicer.openFile(path: file.path, name: name, extension: 'stl', askUnit: (_) async => null), isTrue);
    return slicer.parts.last;
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(done(), isTrue);
  }

  void copies(PlatePart of, int count) => slicer
    ..select(of)
    ..chooseTool(PartTool.copies)
    ..chooseCopies(way: CopyWay.number, count: count)
    ..addCopies();

  void moveTo(PlatePart part, double x, double y) => slicer
    ..select(part)
    ..moveTo(x: x, y: y);

  /// All that a user can tell the plates by.
  List<List<(String, List<double>, bool)>> seen() => [for (final plate in slicer.plates) [for (final p in plate.parts) (p.name, p.rows, p.kept)]];

  group('adding', () {
    test('a second part goes into free space, the first stays, and each can be undone', () async {
      final a = await open(), was = a.rows, b = await open();
      expect(a.rows, was);
      expect((a.name, b.name), ('bracket.stl', 'bracket 2.stl'));
      expect(slicer.misplaced, isEmpty);
      expect(slicer.canSlice, isTrue);
      await slicer.slice();
      expect([for (final item in server.orders.single['items'] as List) (item as Map)['matrix']], [a.rows, b.rows]);
      slicer.undo();
      expect(slicer.parts, [a]);
      expect(slicer.canSave, isFalse);
      slicer.redo();
      expect(slicer.parts, [a, b]);
      expect(slicer.canSave, isTrue);
    });

    test('no room: it waits beside the plate, nothing is sliced, and Fix or a new plate is the way on', () async {
      await open(x: 150, y: 190);
      final b = await open(x: 160, y: 60, name: 'lid.stl');
      expect(b.problem, PlateProblem.waiting);
      expect((slicer.canSlice, slicer.canFix(b), slicer.fitsAlone(b)), (false, false, true));
      slicer.moveToPlate(b, null);
      expect((slicer.plates.length, slicer.parts.single, b.problem), (2, b, null));
      expect(slicer.canSlice, isTrue);
      slicer.undo();
      expect((slicer.plates.length, b.problem), (1, PlateProblem.waiting));
      // Room is made for it.
      moveTo(slicer.parts.first, 78, 100);
      slicer.remove(slicer.parts.first);
      expect(slicer.canFix(b), isTrue);
      await slicer.fix(b);
      expect(b.problem, isNull);
    });

    test('rename, keep and remove are steps too', () async {
      final a = await open();
      slicer
        ..rename(a, '  left foot ')
        ..rename(a, ' ')
        ..keepHere(a, true)
        ..remove(a);
      expect(slicer.hasParts, isFalse);
      slicer.undo();
      expect((a.name, a.kept), ('left foot', true));
      slicer.undo();
      expect((a.name, a.kept), ('left foot', false));
      slicer.undo();
      expect(a.name, 'bracket.stl');
    });

    test('a file is kept for as long as undo could bring its part back', () async {
      final a = await open();
      slicer.remove(a);
      expect(a.model.stl.existsSync(), isTrue);
      slicer
        ..undo()
        ..undo();
      expect(slicer.hasParts, isFalse);
      expect(a.model.stl.existsSync(), isTrue);
      await open(name: 'other.stl'); // nothing leads back to it any more
      await until(() => !a.model.stl.existsSync());
    });
  });

  group('copies', () {
    test('ghosts until accepted; then one step, one upload, one model id', () async {
      final a = await open();
      slicer
        ..select(a)
        ..chooseTool(PartTool.copies)
        ..chooseCopies(way: CopyWay.grid, across: 3, back: 2, gap: 5);
      expect(slicer.copiesPlan!.adds, 5);
      expect(slicer.parts, hasLength(1));
      slicer.addCopies();
      expect(slicer.parts, hasLength(6));
      expect(slicer.misplaced, isEmpty);
      expect({for (final p in slicer.parts) p.name}, hasLength(6));
      expect(slicer.copiesPlan, isNull);
      await slicer.slice();
      expect(server.models, hasLength(1));
      expect({for (final item in server.orders.single['items'] as List) (item as Map)['model_id']}, {'model-1'});
      slicer.undo();
      expect(slicer.parts, [a]);
    });

    test('they take each other\'s size and way up, on every plate, until made separate', () async {
      final a = await open(x: 60, y: 40, z: 10);
      copies(a, 15);
      expect(slicer.plates.length, 2);
      final all = [for (final plate in slicer.plates) ...plate.parts], places = [for (final p in all) (p.placement.x, p.placement.y)];
      slicer
        ..select(a)
        ..resizeTo(0.5);
      expect({for (final p in all) p.topMm}, {5.0});
      expect([for (final p in all) (p.placement.x, p.placement.y)], places);
      await slicer.tip(TipWay.forwards);
      expect({for (final p in all) p.topMm.round()}, {20});
      slicer.mirror();
      expect(all.every((p) => p.placement.mirrored), isTrue);
      final other = all[3];
      slicer
        ..makeSeparate(other)
        ..select(a)
        ..resizeTo(1);
      expect((a.topMm.round(), other.topMm.round(), all[4].topMm.round()), (40, 20, 40));
      expect((slicer.linkedTo(other).length, slicer.linkedTo(a).length), (0, 14));
      while (slicer.canUndo) {
        slicer.undo();
      }
      expect(slicer.hasParts, isFalse);
    });

    test('turning or moving one leaves the others', () async {
      final a = await open();
      copies(a, 1);
      final b = slicer.parts.last, was = b.rows;
      slicer
        ..select(a)
        ..turnTo(10)
        ..moveTo(x: 20);
      expect(b.rows, was);
    });

    test('what does not fit here goes on more plates; 200 in all is the most', () async {
      final a = await open();
      copies(a, 119);
      expect([for (final plate in slicer.plates) plate.parts.length], [50, 50, 20]);
      expect([for (final plate in slicer.plates) ...slicer.misplacedOn(plate)], isEmpty);
      copies(a, 199);
      expect(slicer.partsInAll, 200);
      expect(slicer.tooMany, isFalse);
      slicer
        ..select(slicer.parts.first)
        ..chooseTool(PartTool.copies);
      for (final way in CopyWay.values) {
        slicer.chooseCopies(way: way);
        expect(slicer.copiesPlan!.adds, 0, reason: '$way');
      }
    });

    test('a part that is kept while its copies are planned does not move for them', () async {
      final a = await open(x: 60, y: 40);
      moveTo(a, 77, 88);
      slicer
        ..chooseTool(PartTool.copies)
        ..chooseCopies(way: CopyWay.fill);
      expect(slicer.copiesPlan!.original, isNotNull);
      slicer.keepHere(a, true);
      expect(slicer.copiesPlan!.original, isNull);
      final was = a.rows;
      slicer.addCopies();
      expect(a.rows, was);
      expect(slicer.misplaced, isEmpty);
    });

    test('50 parts are sliced; a 51st is not, and that is said before the server is asked', () async {
      final a = await open(x: 10, y: 10);
      copies(a, 49);
      expect((slicer.parts.length, slicer.plates.length, slicer.tooMany, slicer.canSlice), (50, 1, false, true));
      await slicer.slice();
      expect((server.orders.single['items'] as List).length, 50);
      await open(x: 5, y: 5, name: 'pin.stl');
      expect((slicer.parts.length, slicer.tooMany, slicer.canSlice, slicer.misplaced.length), (51, true, false, 0));
      await slicer.slice();
      expect(server.orders, hasLength(1));
      slicer.remove(slicer.parts.last);
      expect((slicer.canSlice, slicer.canSave), (true, true));
    });

    test('a part that stands off the plate can still be copied, and none are made off it', () async {
      final a = await open();
      moveTo(a, 199, 100);
      copies(a, 3);
      expect(slicer.misplaced, [a]);
      expect(slicer.parts, hasLength(4));
    });
  });

  group('overlap', () {
    test('both are red while it is dragged over the other, and neither after', () async {
      final a = await open(), b = await open();
      slicer
        ..select(b)
        ..beginDrag(b)
        ..dragTo(b.placement.movedTo(a.placement.x + 5, a.placement.y));
      expect((a.problem, b.problem), (PlateProblem.overlap, PlateProblem.overlap));
      expect((a.overlapping.single, b.overlapping.single), (b, a));
      slicer.dragTo(b.placement.movedTo(a.placement.x + 40, a.placement.y));
      expect((a.problem, b.problem), (null, null));
      slicer
        ..dragTo(b.placement.movedTo(a.placement.x + 5, a.placement.y))
        ..endDrag();
      expect(slicer.canSlice, isFalse);
      await slicer.fix(b);
      expect(slicer.misplaced, isEmpty);
      expect((a.placement.x, a.placement.y), (100, 100), reason: 'only the one that was fixed moves');
      slicer.undo();
      expect(slicer.misplaced, [a, b]);
    });

    test('Fix moves the one that is not kept', () async {
      final a = await open(), b = await open();
      slicer.keepHere(b, true);
      moveTo(b, 105, 100);
      final at = b.rows;
      await slicer.fix(b);
      expect(slicer.misplaced, isEmpty);
      expect(b.rows, at);
      expect(a.placement.x == 100 && a.placement.y == 100, isFalse);
    });

    test('growing into another, or a new way up over it, is seen', () async {
      final a = await open(z: 40);
      copies(a, 1);
      slicer.select(a);
      final b = slicer.parts.last;
      moveTo(b, 100, 123);
      expect(slicer.misplaced, isEmpty);
      slicer
        ..select(a)
        ..resizeTo(1.5);
      expect(slicer.misplaced, [a, b]);
      slicer.undo();
      await slicer.tip(TipWay.forwards);
      expect(slicer.misplaced, [a, b]);
    });
  });

  group('size', () {
    test('sent as it stands, and small parts can be made to fit', () async {
      final a = await open(x: 400, y: 20, z: 10);
      expect((slicer.canFix(a), slicer.fitsAlone(a)), (false, false));
      slicer.shrinkToPlate(a);
      expect(a.problem, isNull);
      expect(a.placement.scale, inInclusiveRange(0.49, 0.72));
      await slicer.slice();
      expect((((server.orders.single['items'] as List).single as Map)['matrix'] as List), a.rows);
    });

    test('out of all reason is ignored; 100% again is as it was', () async {
      final a = await open(), was = a.rows;
      slicer
        ..select(a)
        ..resizeTo(0.001)
        ..resizeTo(1000)
        ..resizeTo(double.nan);
      expect(a.rows, was);
      slicer
        ..resizeTo(3)
        ..resizeTo(1);
      expect([for (final v in a.rows) v], [for (final v in was) closeTo(v, 1e-9)]);
    });

    test('lay flat works on a part that is larger and mirrored', () async {
      final a = await open(x: 30, y: 20, z: 10);
      slicer
        ..select(a)
        ..resizeTo(2)
        ..mirror();
      await slicer.layOnFace(vm.Ray.originDirection(vm.Vector3(300, 100, 10), vm.Vector3(-1, 0, 0)));
      expect(slicer.toolProblem, isNull);
      expect(a.topMm, closeTo(60, 1e-4));
      expect((a.placement.scale, a.placement.mirrored, a.problem), (2, true, null));
    });

    test('the best way up is asked about the part at its own size', () async {
      final a = await open(x: 30, y: 20, z: 10);
      slicer
        ..select(a)
        ..resizeTo(2);
      server.waysUp = [
        {'matrix': [0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, 0], 'note': 'left'},
      ];
      final search = slicer.findWaysUp()!;
      await search.search();
      expect(stlCorners(server.models.first).reduce(math.max), 60);
      final way = search.ways!.singleWhere((w) => !w.isNow);
      expect(way.placement.foot.height, closeTo(60, 1e-4));
      slicer.chooseWayUp(search, way);
      search.dispose();
      expect((a.topMm.round(), a.placement.scale), (60, 2));
      expect(slicer.misplaced, isEmpty);
    });

    test('a way up without supports leaves them on for the other parts', () async {
      final a = await open(), b = await open(name: 'lid.stl');
      slicer
        ..setSetting(SettingName.supports, 'on')
        ..select(a);
      server.waysUp = [
        {'matrix': [0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, 0], 'note': 'left'},
      ];
      Future<void> choose() async {
        final search = slicer.findWaysUp()!;
        await search.search();
        final way = search.ways!.singleWhere((w) => !w.isNow);
        expect(way.supports, isFalse);
        slicer.chooseWayUp(search, way);
        search.dispose();
      }

      await choose();
      expect((a.topMm.round(), slicer.supportsOn), (30, true));
      slicer
        ..undo()
        ..remove(b)
        ..select(a);
      await choose();
      expect((a.topMm.round(), slicer.supportsOn), (30, false));
    });

    test('a detailed part made much larger does not touch what stands in its hollow', () async {
      // Two arms with room between them, of far more triangles than are kept.
      final mesh = [
        for (var i = 0; i < 1100; i++) ...boxPositions(2, 0.5, 1, at: [0, 0, i * 0.001]),
        for (var i = 0; i < 1100; i++) ...boxPositions(2, 0.5, 1, at: [0, 1.5, i * 0.001]),
        ...boxPositions(0.25, 2, 1),
      ];
      final file = File('${folder.path}/u.stl')..writeAsBytesSync(encodeSliceStl(Float32List.fromList(mesh)));
      expect(await slicer.openFile(path: file.path, name: 'u.stl', extension: 'stl', askUnit: (_) async => null), isTrue);
      final u = slicer.parts.single;
      slicer.select(u);
      await slicer.resizeTo(40);
      expect((u.placement.scale, u.placement.foot.ground.isCoarse(80)), (40, false));
      final pin = await open(x: 30, y: 37, z: 5, name: 'pin.stl');
      moveTo(pin, 105, 100);
      expect(slicer.misplaced, isEmpty);
      slicer
        ..undo()
        ..undo()
        ..undo();
      expect(u.placement.scale, 1);
    });

    test('a new way up is put where nothing else stands', () async {
      final a = await open(x: 10, y: 20, z: 80), b = await open(x: 60, y: 60, z: 5, name: 'plate.stl');
      moveTo(b, 145, 100);
      expect(slicer.misplaced, isEmpty);
      slicer.select(a);
      server.waysUp = [
        {'matrix': [0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, 0], 'note': 'on its side'},
      ];
      final search = slicer.findWaysUp()!;
      await search.search();
      slicer.chooseWayUp(search, search.ways!.singleWhere((w) => !w.isNow));
      search.dispose();
      expect(a.topMm.round(), 10);
      expect(slicer.misplaced, isEmpty);
      expect(b.placement.x, 145);
    });
  });

  group('arrange', () {
    test('one step, more plates when needed, kept parts where they were', () async {
      final a = await open(x: 60, y: 40);
      moveTo(a, 90, 77);
      slicer.keepHere(a, true);
      final was = a.rows, before = seen();
      copies(a, 9);
      final lid = await open(x: 150, y: 90, name: 'lid.stl');
      final ready = seen();
      await slicer.arrange(all: true);
      expect(slicer.toolProblem, isNull);
      expect(a.rows, was);
      expect(slicer.plates.length, greaterThan(1));
      expect({for (final plate in slicer.plates) ...plate.parts}, hasLength(11));
      for (final plate in slicer.plates) {
        expect(slicer.misplacedOn(plate), isEmpty);
      }
      expect(lid.problem, isNull);
      final keeps = [for (final item in server.arranged.single['items'] as List) (item as Map)['keep']];
      expect(keeps.where((k) => k == true), hasLength(1), reason: 'a copy of a kept part is not kept itself');
      final after = seen();
      slicer.undo();
      expect(seen(), ready);
      slicer.redo();
      expect(seen(), after);
      slicer
        ..undo()
        ..undo()
        ..undo();
      expect(seen(), before);
    });

    test('only this plate: the others stay as they are, results too', () async {
      final a = await open(x: 60, y: 40);
      copies(a, 20);
      final first = slicer.plates.first, second = slicer.plates[1];
      slicer.showPlate(second);
      await slicer.slice();
      final there = [for (final p in second.parts) p.rows];
      slicer.showPlate(first);
      moveTo(a, 10, 10);
      await slicer.arrange();
      expect(slicer.misplacedOn(first), isEmpty);
      expect([for (final p in second.parts) p.rows], there);
      expect((second.result != null, slicer.outOfDateOn(second)), (true, false));
    });

    test('kept parts that overlap: it says which, and the server is not asked', () async {
      final a = await open(), b = await open(name: 'lid.stl');
      moveTo(b, 102, 100);
      slicer
        ..keepHere(a, true)
        ..keepHere(b, true);
      await slicer.arrange();
      expect(slicer.toolProblem, allOf(contains('bracket.stl'), contains('lid.stl'), contains('Keep here')));
      expect(server.arranged, isEmpty);
    });

    test("the server's own numbers are turned into names", () async {
      await open();
      await open(name: 'lid.stl');
      server.instead['POST /arrange'] = [FakeSlicer.refusal('overlap', message: 'Part 2 overlaps part 1. Move them apart.', field: 'items[1]')];
      await slicer.arrange();
      expect(slicer.toolProblem, 'lid.stl overlaps bracket.stl. Move them apart.');
      server.instead['POST /arrange'] = [FakeSlicer.refusal('too_big', message: 'It is too big.', field: 'items[0]')];
      await slicer.arrange();
      expect(slicer.toolProblem, 'bracket.stl: It is too big.');
    });

    test('cancelled, or another part opened meanwhile: nothing moves', () async {
      final a = await open();
      moveTo(a, 60, 60);
      final was = a.rows, wait = Completer<void>();
      server.hold['POST /arrange'] = wait.future;
      var working = slicer.arrange();
      expect((slicer.arranging, slicer.canSlice, slicer.canUndo), (true, false, false));
      slicer.cancelArrange();
      expect((slicer.arranging, slicer.canSlice), (false, true));
      await working;
      working = slicer.arrange();
      await open(name: 'lid.stl');
      wait.complete();
      await working;
      expect(slicer.arranging, isFalse);
      expect(a.rows, was);
    });
  });

  group('plates', () {
    Future<(Plate, Plate)> two() async {
      final a = await open(x: 60, y: 40);
      copies(a, 1);
      slicer.moveToPlate(slicer.parts.last, null);
      return (slicer.plates.first, slicer.plates.last);
    }

    test('each has its own result, file and name, and a change on one leaves the other', () async {
      final (first, second) = await two();
      expect(slicer.plate, second);
      server.sliced = (order) => (seconds: 100, supportsNeeded: false);
      await slicer.slice();
      expect((slicer.canSave, slicer.fileName), (true, 'bracket-plate-2.gcode'));
      expect(await slicer.fetchFile(), isNotNull);
      slicer.showPlate(first);
      expect((slicer.result, slicer.canSave), (null, false));
      server.sliced = (order) => (seconds: 200, supportsNeeded: false);
      await slicer.slice();
      expect((slicer.result!.seconds, second.result!.seconds), (200, 100));
      moveTo(first.parts.single, 60, 60);
      expect((slicer.outOfDateOn(first), slicer.outOfDateOn(second)), (true, false));
      slicer.showPlate(second);
      expect(slicer.canSave, isTrue);
      // A setting is for every plate.
      slicer.setSetting(SettingName.infill, 40.0);
      expect((slicer.outOfDateOn(first), slicer.outOfDateOn(second)), (true, true));
      slicer.resetSetting(SettingName.infill);
      expect(slicer.canSave, isTrue);
      expect(server.deleted, isEmpty);
    });

    test('a slice goes on while another plate is looked at, and its result is found there', () async {
      final (first, second) = await two();
      server.runsFor = 1 << 30;
      final slicing = slicer.slice();
      await until(() => slicer.phase == SlicePhase.slicing);
      slicer.showPlate(first);
      expect((slicer.slicing, slicer.slicingPlate, slicer.canSlice), (true, second, false));
      moveTo(first.parts.single, 60, 60);
      expect(slicer.slicing, isTrue, reason: 'it is not of this plate');
      server.runsFor = 0;
      await slicing;
      expect((slicer.result, second.result != null, slicer.canSlice), (null, true, true));
      slicer.showPlate(second);
      expect(slicer.canSave, isTrue);
    });

    test('an error belongs to the plate it is about', () async {
      final (first, second) = await two();
      server.instead['POST /jobs'] = [FakeSlicer.refusal('slicer_failed', message: 'It broke.')];
      await slicer.slice();
      slicer.showPlate(first);
      expect(slicer.sliceProblem, isNull);
      moveTo(first.parts.single, 60, 60);
      slicer.showPlate(second);
      expect(slicer.sliceProblem!.message, 'It broke.');
    });

    test('an error goes with the part it was about, and when a linked copy changes the plate', () async {
      final a = await open(x: 60, y: 40);
      copies(a, 2);
      final bad = slicer.parts.last, first = slicer.plate;
      Future<void> fail() async {
        slicer.setSetting(SettingName.infill, slicer.number(SettingName.infill) + 1);
        server.instead['POST /jobs'] = [FakeSlicer.refusal('slicer_failed', message: 'It broke.')];
        await slicer.slice();
        expect((first.problem != null, first.cancelled), (true, true));
      }

      await fail();
      slicer.moveToPlate(bad, null);
      expect((first.problem, first.cancelled), (null, false));
      slicer.showPlate(first);
      await fail();
      slicer
        ..showPlate(slicer.plates.last)
        ..rename(bad, 'other');
      expect(first.problem, isNotNull, reason: 'nothing on it has changed');
      slicer
        ..select(bad)
        ..resizeTo(0.5);
      expect((first.problem, first.cancelled), (null, false));
    });

    test('undo goes back to the plate it is about', () async {
      final (first, second) = await two();
      moveTo(second.parts.single, 60, 60);
      slicer.showPlate(first);
      moveTo(first.parts.single, 70, 70);
      slicer.showPlate(second);
      slicer.undo();
      expect(slicer.plate, first);
      expect(first.parts.single.placement.x, isNot(70));
      slicer.undo();
      expect(slicer.plate, second);
      slicer.undo();
      expect((slicer.plates.length, slicer.parts.length), (1, 2));
      slicer.redo();
      expect((slicer.plates.length, slicer.plate.parts.single), (2, second.parts.single));
    });

    test('an empty plate goes when it is left, and one that is emptied gives way', () async {
      final (first, second) = await two();
      slicer.addPlate();
      expect((slicer.plates.length, slicer.parts.length), (3, 0));
      slicer.showPlate(first);
      expect(slicer.plates, [first, second]);
      slicer.remove(first.parts.single);
      expect((slicer.plates.single, slicer.plate), (second, second));
      slicer.undo();
      expect(slicer.plates, [first, second]);
      expect(slicer.plate, first);
      slicer.addPlate();
      await open(name: 'lid.stl');
      expect([for (final plate in slicer.plates) plate.parts.length], [1, 1, 1]);
      slicer.undo();
      expect(slicer.plates, [first, second]);
    });

    test('another printer moves the parts of every plate, and checks them', () async {
      final (first, second) = await two();
      slicer.showPlate(first);
      moveTo(first.parts.single, 40, 40);
      await slicer.choosePrinter('round');
      expect(first.parts.single.problem, PlateProblem.offPlate);
      expect(second.parts.single.problem, isNull);
      expect(slicer.misplacedOn(first), hasLength(1));
      await slicer.fix(first.parts.single);
      expect(slicer.canSlice, isTrue);
    });

    test('an area to keep clear: parts added there go round it', () async {
      await slicer.choosePrinter('square');
      final a = await open(x: 40, y: 40);
      copies(a, 30);
      for (final plate in slicer.plates) {
        expect(slicer.misplacedOn(plate), isEmpty);
      }
      moveTo(a, 20, 20);
      expect(a.problem, PlateProblem.keepClear);
    });
  });

  test('everything one after the other, on several plates: undone and redone exactly', () async {
    final random = math.Random(7);
    final states = [seen()];
    void step() {
      if (slicer.canUndo) states.add(seen());
    }

    await open(x: 40, y: 30, z: 20);
    step();
    await open(x: 70, y: 50, z: 15, name: 'lid.stl');
    step();
    for (var i = 0; i < 60; i++) {
      final all = slicer.parts;
      final part = all[random.nextInt(all.length)];
      slicer.select(part);
      final before = seen(), shown = slicer.plate;
      switch (random.nextInt(12)) {
        case 0:
          moveTo(part, random.nextDouble() * 200, random.nextDouble() * 200);
        case 1:
          slicer.turnTo(random.nextInt(24) * 15);
        case 2:
          await slicer.tip(TipWay.values[random.nextInt(2)]);
        case 3:
          slicer.resizeTo(0.5 + random.nextInt(10) / 10);
        case 4:
          slicer.mirror();
        case 5 when slicer.partsInAll < 40:
          copies(part, 1 + random.nextInt(4));
        case 6:
          slicer.makeSeparate(part);
          if (before.toString() == seen().toString()) states.add(seen()); // a step all the same
          continue;
        case 7:
          slicer.keepHere(part, !part.kept);
        case 8 when all.length > 1:
          slicer.moveToPlate(part, slicer.plates.length > 3 ? slicer.plates[random.nextInt(4)] : null);
        case 9 when slicer.partsInAll > 4:
          slicer.remove(part);
        case 10:
          slicer.keepHere(part, false);
          if (before.toString() != seen().toString()) states.add(seen());
          await slicer.arrange(all: true);
          if (states.last.toString() != seen().toString()) states.add(seen());
          continue;
        case _:
          slicer.showPlate(slicer.plates[random.nextInt(slicer.plates.length)]);
          expect(slicer.plates, contains(shown));
          continue;
      }
      if (before.toString() != seen().toString()) states.add(seen());
    }
    expect(states.length, greaterThan(30));
    // Separate copies are not to be seen in [seen]: such a step is there twice.
    final distinct = <String>[];
    for (final s in states) {
      if (distinct.isEmpty || distinct.last != s.toString()) distinct.add(s.toString());
    }
    final back = [seen().toString()];
    while (slicer.canUndo) {
      slicer.undo();
      if (back.last != seen().toString()) back.add(seen().toString());
    }
    final start = back.removeLast();
    expect(start, anyOf('[]', '[[]]'));
    expect(back.reversed.toList(), distinct.skip(1).toList());
    final forth = <String>[];
    while (slicer.canRedo) {
      slicer.redo();
      if (forth.isEmpty || forth.last != seen().toString()) forth.add(seen().toString());
    }
    expect(forth, distinct.skip(1).toList());
  });
}
