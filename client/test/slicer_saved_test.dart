// The plate that saves itself, comes back after the app was closed, and opens with no server.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/slicer/design_link.dart';
import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/place_as.dart';
import 'package:didsa_cad_client/slicer/saved_prints.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/fake_slicer.dart';
import 'support/waits.dart';

void main() {
  late Directory folder, kept;
  late FakeSlicer server;
  late PrintStore prints;
  late SlicerController slicer;

  setUp(() async {
    await useFakeServer();
    folder = Directory.systemTemp.createTempSync('slicer-saved-');
    kept = Directory('${folder.path}/kept');
    server = FakeSlicer();
    prints = PrintStore(folder: () async => kept);
    slicer = controllerFor(server, folder, prints: prints);
    await slicer.start();
  });

  tearDown(() async {
    OpenDesign.current = null;
    slicer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await prints.settled();
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });

  Future<PlatePart> open({double x = 30, double y = 20, double z = 10, String name = 'bracket.stl'}) async {
    final file = File('${folder.path}/$name')..writeAsBytesSync(boxStl(x, y, z));
    expect(await slicer.openFile(path: file.path, name: name, extension: 'stl', askUnit: (_) async => null), isTrue);
    return slicer.parts.last;
  }

  /// The app is closed, and started again.
  Future<void> restart() async {
    slicer.dispose();
    await prints.settled();
    prints = PrintStore(folder: () async => kept);
    slicer = controllerFor(server, folder, prints: prints);
    await slicer.start();
  }

  /// The debounced save has run.
  Future<void> saved() async {
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await prints.settled();
  }

  List<Object> seen() => [
        for (final plate in slicer.plates)
          [for (final p in plate.parts) (p.name, p.kept, p.placement.turn, p.placement.scale, p.placement.mirrored, p.model.unit, [for (final v in p.rows) v.toStringAsFixed(3)].join(' '))].toString(),
      ];

  File jsonOf(String id) => File('${kept.path}/$id/print.json');
  List<String> filesOf(String id) => [for (final f in Directory('${kept.path}/$id').listSync()) f.path.split('/').last]..sort();

  Future<void> fill() async {
    final a = await open();
    slicer
      ..select(a)
      ..turnTo(30)
      ..resizeTo(1.5)
      ..mirror()
      ..chooseTool(PartTool.copies)
      ..chooseCopies(way: CopyWay.number, count: 2)
      ..addCopies()
      ..keepHere(a, true)
      ..rename(a, 'left foot');
    slicer
      ..select(slicer.parts.last)
      ..tip(TipWay.forwards);
    while (slicer.tipping) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    slicer.addPlate();
    await open(x: 50, y: 50, z: 5, name: 'lid.stl');
    await slicer.choosePrinter('square');
    slicer.setSetting(SettingName.infill, 40.0);
  }

  test('comes back as it was: parts, copies, plates, printer and settings, each model once', () async {
    await fill();
    final was = seen(), shown = slicer.numberOf(slicer.plate);
    await restart();
    expect(seen(), was);
    expect((slicer.numberOf(slicer.plate), slicer.printer!.id, slicer.number(SettingName.infill)), (shown, 'square', 40.0));
    expect(filesOf(slicer.printId!).where((f) => f.endsWith('.stl')), hasLength(2));
    expect(slicer.canUndo, isFalse);
    // The copies are still linked, share one footprint, and are not sent before they are needed.
    slicer.showPlate(slicer.plates.first);
    final [a, b, c] = slicer.parts;
    expect(slicer.linkedTo(a), [b, c]);
    expect(identical(a.placement.foot, b.placement.foot), isTrue);
    expect(server.calls.where((call) => call == 'POST /models'), isEmpty);
    slicer.showPlate(slicer.plates.last);
    await slicer.slice();
    expect(server.models, hasLength(1));
    // Once more, with nothing changed.
    await restart();
    expect(seen(), was);
  });

  test('names no server, no key and no session', () async {
    server.design['|b'] = DesignBody('Plate', 'f1', boxStl(30, 20, 10));
    server.openDesign = 'secret-session|design';
    final design = OpenDesign.current = OpenDesign('design', sessionId: 'secret-session', name: 'Rack');
    await slicer.addFromDesign(design, [BodyRef(const [], 'b')]);
    await saved();
    final text = jsonOf(slicer.printId!).readAsStringSync();
    for (final word in ['slicer.test', '"key"', 'secret-session', 'http']) {
      expect(text, isNot(contains(word)));
    }
    expect(text, contains(design.token));
  });

  group('a design closed and opened again', () {
    final body = BodyRef(const [], 'b');
    late String? place;
    OpenDesign open(String? at, {String id = 'design'}) {
      place = at;
      return OpenDesign.current = OpenDesign(id, sessionId: 'session', savedAs: () => place);
    }

    /// What is said of a part that was sent from `/a/rack` and has another shape by now, with [again] open.
    Future<DesignNews> news(OpenDesign Function() again, {String? sentFrom = 'file:/a/rack'}) async {
      server.design['|b'] = DesignBody('Plate', 'f1', boxStl(30, 20, 10));
      await slicer.addFromDesign(open(sentFrom), [body]);
      server.design['|b'] = DesignBody('Plate', 'f2', boxStl(30, 20, 15));
      again();
      await restart();
      await slicer.checkDesign();
      return slicer.newsOf(slicer.parts.single);
    }

    test('from the same file: a newer version is offered, and swapped in', () async {
      expect(await news(() => open('file:/a/rack')), DesignNews.newer);
      expect(jsonOf(slicer.printId!).readAsStringSync(), isNot(contains('/a/rack')));
      await slicer.updateFromDesign();
      expect(slicer.parts.single.topMm, closeTo(15, 1e-3));
      expect(slicer.newsOf(slicer.parts.single), DesignNews.none);
    });

    test('a copy of the file elsewhere has the same ids in it, and is not taken for it', () async {
      expect(await news(() => open('file:/b/rack')), DesignNews.none);
    });

    test('nor is another design that has the file now', () async {
      expect(await news(() => open('file:/a/rack', id: 'other')), DesignNews.none);
    });

    test('nor one that is not saved', () async {
      expect(await news(() => open(null)), DesignNews.none);
    });

    test('nothing is matched by file when neither was saved', () async {
      expect(await news(() => open(null), sentFrom: null), DesignNews.none);
    });

    test('saved under another name while open: still that design, and no longer the file it was opened from', () async {
      expect(await news(() => open('file:/a/rack')), DesignNews.newer);
      place = 'file:/b/rack';
      expect(slicer.newsOf(slicer.parts.single), DesignNews.none);
      await slicer.addFromDesign(OpenDesign.current!, [body]);
      place = 'file:/c/rack';
      server.design['|b'] = DesignBody('Plate', 'f3', boxStl(30, 20, 25));
      await slicer.checkDesign();
      expect([for (final part in slicer.parts) slicer.newsOf(part)], [DesignNews.none, DesignNews.newer]);
    });
  });

  test('a part knows its design after a restart: that very one, not another opened from the same file', () async {
    server.design['|b'] = DesignBody('Plate', 'f1', boxStl(30, 20, 10));
    final design = OpenDesign.current = OpenDesign('design', sessionId: 'session');
    await slicer.addFromDesign(design, [BodyRef(const [], 'b')]);
    server.design['|b'] = DesignBody('Plate', 'f2', boxStl(30, 20, 15));
    await restart();
    await slicer.checkDesign();
    expect(slicer.partsWith(DesignNews.newer), hasLength(1));
    await slicer.updateFromDesign();
    expect(slicer.parts.single.topMm, closeTo(15, 1e-3));
    server.design['|b'] = DesignBody('Plate', 'f3', boxStl(30, 20, 25));
    OpenDesign.current = OpenDesign('design', sessionId: 'session');
    await restart();
    await slicer.checkDesign();
    expect(slicer.parts.single.topMm, closeTo(15, 1e-3));
    expect(slicer.newsOf(slicer.parts.single), DesignNews.none);
  });

  group('one object of several bodies', () {
    final plate = BodyRef(const [], 'plate'), peg = BodyRef(const ['a'], 'peg');

    Future<void> sendRack() async {
      server.features = [...server.features, kJoinFeature];
      server.design.addAll({
        '|plate': DesignBody('Plate', 'plate-1', boxStl(140, 40, 5)),
        'a|peg': DesignBody('Peg', 'peg-1', boxStl(10, 10, 30, at: [10, 15, 5]), matrix: [0, -1, 0, 20, 1, 0, 0, 15, 0, 0, 1, 5]),
      });
      await slicer.start();
      OpenDesign.current = OpenDesign('design', sessionId: 'session', name: 'Rack', savedAs: () => 'file:/a/rack');
      expect(await slicer.addFromDesign(OpenDesign.current!, [plate, peg], placeAs: PlaceAs.oneObject), isTrue);
      slicer
        ..select(slicer.parts.single)
        ..turnTo(30)
        ..chooseTool(PartTool.copies)
        ..chooseCopies(way: CopyWay.number, count: 1)
        ..addCopies();
    }

    test('comes back as it was after a restart, and is still updated from its design', () async {
      await sendRack();
      final was = seen();
      OpenDesign.current = OpenDesign('design', sessionId: 'session', name: 'Rack', savedAs: () => 'file:/a/rack');
      await restart();
      expect(seen(), was);
      expect(slicer.parts.first.topMm, closeTo(35, 1e-3));
      final source = slicer.parts.first.source! as JoinedLink;
      expect([for (final one in source.of) (one.body, one.name, one.fingerprint, one.matrix)].toString(), [
        (plate, 'Plate', 'plate-1', [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0]),
        (peg, 'Peg', 'peg-1', [0.0, -1.0, 0.0, 20.0, 1.0, 0.0, 0.0, 15.0, 0.0, 0.0, 1.0, 5.0]),
      ].toString());
      await slicer.checkDesign();
      expect(slicer.newsOf(slicer.parts.first), DesignNews.none);
      server.design['a|peg']!
        ..stl = boxStl(10, 10, 50, at: [10, 15, 5])
        ..fingerprint = 'peg-2';
      await slicer.checkDesign();
      await slicer.updateFromDesign();
      final [a, b] = slicer.parts;
      expect((a.topMm.round(), b.topMm.round(), identical(a.model, b.model), identical(a.placement.foot, b.placement.foot)), (55, 55, true, true));
      expect(slicer.linkedTo(a).single, b);
    });

    test('an older app finds a print it knows: the object is a part like any other there, without its design', () async {
      await sendRack();
      await saved();
      final json = jsonDecode(jsonOf(slicer.printId!).readAsStringSync()) as Map<String, dynamic>, part = ((json['plates'] as List).first as List).first as Map<String, dynamic>;
      expect((json['version'], part.containsKey('source'), ((part['joined'] as Map)['of'] as List).length), (1, false, 2));
      // It reads what it knows, and writes that again.
      for (final p in (json['plates'] as List).first as List) {
        (p as Map).remove('joined');
      }
      final was = seen(), file = jsonOf(slicer.printId!);
      slicer.dispose();
      await prints.settled();
      file.writeAsStringSync(jsonEncode(json));
      slicer = controllerFor(server, folder, prints: prints);
      await slicer.start();
      expect(seen(), was);
      expect(slicer.parts.first.source, isNull);
    });
  });

  test('a print that the app wrote before there was "One object" opens as it did', () async {
    final to = Directory('${kept.path}/pold')..createSync(recursive: true);
    for (final file in Directory('test/data/slicer/print-before-one-object').listSync().cast<File>()) {
      file.copySync('${to.path}/${file.uri.pathSegments.last}');
    }
    expect(await slicer.openPrint('pold'), isTrue);
    expect([for (final p in slicer.parts) (p.name, p.topMm.round(), p.placement.turn, p.placement.scale, p.placement.mirrored)], [('my peg', 60, -30, 2, true), ('Peg 2', 60, -30, 2, true)]);
    expect(slicer.linkedTo(slicer.parts.first), hasLength(1));
    // Its design is known by the place it was saved in, and Update still works.
    OpenDesign.current = OpenDesign('design', sessionId: 'session', savedAs: () => 'file:/a/rack');
    server.design['a|peg'] = DesignBody('Peg', 'peg-2', boxStl(10, 20, 40), matrix: [0, -1, 0, 5, 1, 0, 0, 6, 0, 0, 1, 7]);
    await slicer.checkDesign();
    expect(slicer.partsWith(DesignNews.newer), hasLength(2));
    await slicer.updateFromDesign();
    expect([for (final p in slicer.parts) p.topMm.round()], [80, 80]);
    expect(identical(slicer.parts.first.placement.foot, slicer.parts.last.placement.foot), isTrue);
  });

  group('with no server', () {
    http.Response down() => FakeSlicer.json({'detail': 'down'}, 503);

    test('the plate is there, can be changed but not sliced, and goes on when the server is back', () async {
      await fill();
      final was = seen();
      server.instead['GET /info'] = [down(), down()];
      await restart();
      expect((slicer.stage, slicer.offline == null, slicer.canSlice), (SlicerStage.ready, false, false));
      expect(seen(), was);
      expect(slicer.number(SettingName.infill), 40.0);
      slicer
        ..select(slicer.parts.last)
        ..turnBy(90);
      final now = seen();
      await slicer.start(); // still down
      expect((slicer.offline == null, seen().toString() == now.toString()), (false, true));
      await slicer.start();
      expect((slicer.offline, slicer.canSlice, slicer.printers.length), (null, true, 3));
      expect(seen(), now);
      expect(slicer.filaments, isNotEmpty);
      expect(slicer.setting(SettingName.infill), 40.0);
    });

    test('gone again half way: the plate stays on the screen', () async {
      await open();
      server.instead['GET /info'] = [down()];
      await restart();
      server.instead['GET /defaults'] = [down()];
      await slicer.start();
      expect((slicer.stage, slicer.offline == null, slicer.parts.length), (SlicerStage.ready, false, 1));
    });

    test('it fails one step later: the plate is there all the same, and nothing looks busy', () async {
      for (final late in ['GET /printers', 'GET /defaults']) {
        if (!slicer.hasParts) await open();
        server.instead[late] = [down()];
        await restart();
        expect((slicer.stage, slicer.offline == null, slicer.parts.length, slicer.settingUp, slicer.canChangePrint), (SlicerStage.ready, false, 1, false, true), reason: late);
        // Half connected is worse than not: only Try again asks the server.
        final calls = server.calls.length;
        await slicer.chooseQuality('fine');
        await slicer.chooseFilament('petg');
        expect((server.calls.length, slicer.offline == null), (calls, false));
        await slicer.start();
        expect((slicer.offline, slicer.printers.length), (null, 3));
      }
      // The same with nothing on the plate: the others can be opened.
      final id = slicer.printId!;
      await slicer.newPrint();
      server.instead['GET /defaults'] = [down()];
      await restart();
      expect((slicer.stage, slicer.canChangePrint, slicer.settingUp), (SlicerStage.unavailable, true, false));
      server.instead['GET /info'] = [down()];
      await slicer.start();
      expect(await slicer.openPrint(id), isTrue);
      expect((slicer.stage, slicer.settingUp), (SlicerStage.ready, false));
    });

    test('nothing saved: the screen says what is wrong, as before', () async {
      server.instead['GET /info'] = [down()];
      await restart();
      expect((slicer.stage, slicer.offline), (SlicerStage.unavailable, null));
    });

    test('a saved print can be opened from there too', () async {
      await open();
      final id = slicer.printId!;
      await slicer.newPrint();
      server.instead['GET /info'] = [down()];
      await restart();
      expect(slicer.stage, SlicerStage.unavailable);
      expect(await slicer.openPrint(id), isTrue);
      expect((slicer.stage, slicer.offline == null, slicer.parts.length), (SlicerStage.ready, false, 1));
    });
  });

  group('trouble', () {
    test('from a newer version of the app: skipped, counted, and left alone', () async {
      await open();
      await saved();
      final id = slicer.printId!, file = jsonOf(id);
      slicer.dispose();
      await prints.settled();
      final newer = jsonEncode({...jsonDecode(file.readAsStringSync()) as Map<String, dynamic>, 'version': kPrintVersion + 1});
      file.writeAsStringSync(newer);
      slicer = controllerFor(server, folder, prints: prints);
      await slicer.start();
      expect((slicer.stage, slicer.hasParts), (SlicerStage.ready, false));
      final found = await slicer.recentPrints();
      expect((found.prints.length, found.unreadable, found.unreadableBytes > 0), (0, 1, true));
      expect(await slicer.openPrint(id), isFalse);
      await open();
      await saved();
      expect(file.readAsStringSync(), newer);
      expect((await slicer.recentPrints()).prints, hasLength(1));
    });

    test('damaged in any way: skipped, never fatal', () async {
      await open();
      await saved();
      final good = jsonOf(slicer.printId!).readAsStringSync();
      final json = jsonDecode(good) as Map<String, dynamic>;
      Map<String, dynamic> part(Map<String, Object?> change) => {
            ...json,
            'plates': [
              [
                {...((json['plates'] as List).first as List).first as Map<String, dynamic>, ...change},
              ],
            ],
          };
      final bad = [
        '',
        good.substring(0, good.length ~/ 2),
        '[]',
        'null',
        jsonEncode({...json, 'plates': <Object>[]}),
        jsonEncode({...json, 'setup': null}),
        jsonEncode({...json, 'models': [{'file': '../../secret.stl', 'name': 'x', 'unit': 'millimetres'}]}),
        jsonEncode(part({'model': 7})),
        jsonEncode(part({'tilt': [0, 0, 0, 0, 0, 0, 0, 0, 0]})),
        jsonEncode(part({'scale': 0})),
        jsonEncode(part({'x': 'left'})),
        jsonEncode(part({'joined': {'design': 'd', 'of': [{'path': <String>[], 'body': 'b', 'fingerprint': 'f', 'name': 'B', 'matrix': [1, 0, 0]}]}})),
        jsonEncode(part({'joined': {'design': 'd', 'of': [{'path': <String>[], 'body': 'b', 'fingerprint': 'f', 'name': 'B', 'matrix': List.filled(12, 0)}]}})),
      ];
      for (final (i, text) in bad.indexed) {
        Directory('${kept.path}/pbad$i').createSync();
        jsonOf('pbad$i').writeAsStringSync(text);
      }
      final found = await slicer.recentPrints();
      expect((found.prints.length, found.unreadable), (1, bad.length));
    });

    test('killed while saving: the old one or the new one is there, and the leftovers go', () async {
      final a = await open();
      await saved();
      final id = slicer.printId!, was = seen(), dir = '${kept.path}/$id';
      // As it is when the app dies between two steps: half of the next file, and a model that nothing names yet.
      File('$dir/print.json.new').writeAsStringSync('{"version":1,"na');
      File('$dir/part-zz-9.stl').writeAsBytesSync(a.model.stl.readAsBytesSync());
      File('$dir/part-zz-8.stl.new').writeAsBytesSync([1, 2]);
      // It never got to put things away.
      final old = slicer, before = prints;
      prints = PrintStore(folder: () async => kept);
      slicer = controllerFor(server, folder, prints: prints);
      await slicer.start();
      old.dispose();
      await before.settled();
      await saved();
      expect(seen(), was);
      expect(filesOf(id), hasLength(2));
    });

    test('a model that is gone: its part is left out, said, and the saved print is not written over', () async {
      await open();
      await open(name: 'lid.stl');
      await saved();
      final id = slicer.printId!, text = jsonOf(id).readAsStringSync(), lost = slicer.parts.first.model.stl;
      slicer.dispose();
      await prints.settled();
      lost.deleteSync();
      slicer = controllerFor(server, folder, prints: prints);
      await slicer.start();
      expect([for (final p in slicer.parts) p.name], ['lid.stl']);
      expect(slicer.partsNotice, contains('One part'));
      await saved();
      expect((jsonDecode(jsonOf(id).readAsStringSync()) as Map)['plates'], (jsonDecode(text) as Map)['plates']);
      await slicer.choosePrinter('round');
      expect(slicer.partsNotice, contains('One part'), reason: 'still missing');
    });

    test('nowhere to keep it: said once, and everything else works', () async {
      kept.parent.createSync();
      kept.writeAsFileInstead();
      await open();
      await waitUntil(() => slicer.keepProblem != null);
      await saved();
      expect(slicer.keepProblem, contains("can't be kept"));
      slicer.dropKeepProblem();
      await open();
      await saved();
      expect(slicer.keepProblem, isNull);
      expect(slicer.canSlice, isTrue);
      await slicer.slice();
      expect(slicer.canSave, isTrue);
    });
  });

  group('recent prints', () {
    test('a change made while New print waits for a slow save: not thrown away when it cannot be kept', () async {
      await open();
      await saved();
      slicer.dispose();
      Completer<void>? slow;
      var full = false;
      prints = PrintStore(folder: () async {
        if (full) throw const FileSystemException('full');
        if (slow case final wait?) {
          await wait.future;
          full = true;
        }
        return kept;
      });
      slicer = controllerFor(server, folder, prints: prints);
      await slicer.start();
      expect(slicer.parts, hasLength(1));
      // The first save of a store also tidies up.
      slicer.rename(slicer.parts.single, 'as it was');
      await saved();
      slow = Completer();
      slicer.rename(slicer.parts.single, 'first');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final gone = slicer.newPrint();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      slicer.rename(slicer.parts.single, 'second');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      slow.complete();
      expect(await gone, isFalse);
      expect(slicer.parts.single.name, 'second');
      expect(slicer.keepProblem, contains("can't be kept"));
    });

    test('a new print, back to the first, a name, and deleting', () async {
      await open();
      final first = slicer.printId!;
      await slicer.newPrint();
      expect((slicer.hasParts, slicer.printId, slicer.canUndo), (false, null, false));
      await open(name: 'lid.stl');
      final second = slicer.printId!;
      await slicer.renamePrint(first, ' Feet ');
      await slicer.renamePrint(second, 'Lid');
      expect([for (final p in (await slicer.recentPrints()).prints) p.label], containsAll(['Feet', 'Lid']));
      expect(await slicer.openPrint(first), isTrue);
      expect([for (final p in slicer.parts) p.name], ['bracket.stl']);
      // Its own name outlives the next change.
      slicer.rename(slicer.parts.single, 'x');
      await slicer.deletePrint(first); // open: not deleted
      expect([for (final p in (await slicer.recentPrints()).prints) p.label], ['Feet', 'Lid']);
      await slicer.deletePrint(second);
      expect([for (final p in (await slicer.recentPrints()).prints) p.label], ['Feet']);
      expect(kept.listSync(), hasLength(1));
      await restart();
      expect(slicer.printId, first);
    });

    test('delete all but the open one', () async {
      await open();
      await slicer.newPrint();
      await open();
      Directory('${kept.path}/pbroken').createSync();
      jsonOf('pbroken').writeAsStringSync('?');
      await slicer.deleteOtherPrints();
      final left = await slicer.recentPrints();
      expect((left.prints.single.id, left.unreadable), (slicer.printId, 0));
    });

    test('an emptied plate: the next visit begins empty, and the last plate is still among them', () async {
      await open();
      await saved();
      final id = slicer.printId!;
      slicer.remove(slicer.parts.single);
      await restart();
      expect(slicer.hasParts, isFalse);
      expect(await slicer.openPrint(id), isTrue);
      expect(slicer.parts, hasLength(1));
    });

    test('opened beside another filament: its own temperatures, speed and slider stay', () async {
      await slicer.chooseFilament('petg');
      await slicer.chooseQuality('fine');
      slicer.setSettings({SettingName.nozzle: 250.0, SettingName.speed: 44.0});
      await open();
      final id = slicer.printId!, was = slicer.settings;
      await slicer.newPrint();
      await slicer.chooseFilament('pla');
      await slicer.chooseQuality('normal');
      await open();
      expect(await slicer.openPrint(id), isTrue);
      expect((slicer.filament!.id, slicer.quality!.id), ('petg', 'fine'));
      expect(slicer.settings, was);
      expect(slicer.setupNotice, isNull);
    });

    test('the server fails while one is opened: shown as it was saved, and not written over', () async {
      await slicer.choosePrinter('square');
      slicer.setSetting(SettingName.nozzle, 222.0);
      await open();
      final id = slicer.printId!;
      await slicer.newPrint();
      await slicer.choosePrinter('tested');
      final text = jsonOf(id).readAsStringSync();
      server.instead['GET /printers/square'] = [FakeSlicer.json({'detail': 'down'}, 503)];
      expect(await slicer.openPrint(id), isTrue);
      expect((slicer.printer!.id, slicer.number(SettingName.nozzle), slicer.offline == null, slicer.setupProblem, slicer.settingUp), ('square', 222.0, false, null, false));
      expect((slicer.canSlice, slicer.canChangePrint), (false, true));
      await saved();
      Object setupIn(String text) => (jsonDecode(text) as Map)['setup'].toString();
      expect(setupIn(jsonOf(id).readAsStringSync()), setupIn(text));
      await slicer.start();
      expect((slicer.printer!.id, slicer.number(SettingName.nozzle), slicer.offline, slicer.canSlice), ('square', 222.0, null, true));
    });

    test('a printer the server lists but cannot set up: shown for another, and the slicer stays usable', () async {
      await slicer.choosePrinter('square');
      await open();
      await saved();
      final id = slicer.printId!, text = jsonOf(id).readAsStringSync();
      await slicer.newPrint();
      await slicer.choosePrinter('round');
      server.filaments['square'] = [];
      expect(await slicer.openPrint(id), isTrue);
      expect((slicer.offline, slicer.setupProblem, slicer.printer!.id, slicer.canSlice), (null, null, 'round', true));
      expect(slicer.setupNotice, contains("can't be used on this server"));
      await saved();
      expect(jsonOf(id).readAsStringSync(), text);
    });

    test('a printer the server always fails over: another can be chosen', () async {
      await slicer.choosePrinter('square');
      await open();
      final id = slicer.printId!;
      await slicer.newPrint();
      await slicer.choosePrinter('tested');
      server.instead['GET /printers/square'] = [for (var i = 0; i < 9; i++) FakeSlicer.json({'detail': 'down'}, 500)];
      await slicer.openPrint(id);
      await slicer.start();
      expect((slicer.offline == null, slicer.printer!.id), (false, 'square'));
      await slicer.choosePrinter('tested');
      expect((slicer.offline, slicer.printer!.id, slicer.canSlice, slicer.takesDesigns), (null, 'tested', true, true));
      await saved();
      expect((jsonDecode(jsonOf(id).readAsStringSync()) as Map)['setup'].toString(), contains(testedName), reason: 'the user chose it');
    });

    test('changed while another one is being read: the change is kept', () async {
      await open();
      final first = slicer.printId!;
      await slicer.newPrint();
      await open(name: 'lid.stl');
      final second = slicer.printId!;
      slicer.dispose();
      await prints.settled();
      // The save that runs by itself comes too late here.
      slicer = controllerFor(server, folder, prints: prints, saveAfter: const Duration(minutes: 1));
      await slicer.start();
      await slicer.recentPrints(); // writes it, so that all the time below goes into reading the other
      final opened = slicer.openPrint(first);
      await Future<void>.delayed(Duration.zero);
      expect(slicer.printId, second, reason: 'still being read');
      slicer
        ..select(slicer.parts.single)
        ..turnTo(30);
      expect(await opened, isTrue);
      await slicer.openPrint(second);
      expect(slicer.parts.single.placement.turn, 30);
    });

    test('one that is being opened is not deleted', () async {
      await open();
      final first = slicer.printId!;
      await slicer.newPrint();
      await open(name: 'lid.stl');
      final second = slicer.printId!;
      await saved();
      final opened = slicer.openPrint(first);
      expect((slicer.holdsPrint(first), slicer.holdsPrint(second)), (true, true));
      await slicer.deleteOtherPrints();
      await slicer.deletePrint(first);
      expect(await opened, isTrue);
      expect([for (final p in slicer.parts) p.name], ['bracket.stl']);
      expect(slicer.holdsPrint(second), isFalse);
      // Nor the one that comes back by itself once the server has answered.
      final gate = Completer<void>();
      server.hold['GET /printers'] = gate.future;
      slicer.dispose();
      await prints.settled();
      slicer = controllerFor(server, folder, prints: prints);
      final started = slicer.start();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await slicer.deleteOtherPrints();
      gate.complete();
      await started;
      expect([for (final p in slicer.parts) p.name], ['bracket.stl']);
    });

    test('a part that arrives while the server is asked again is kept', () async {
      await open();
      await saved();
      final gate = Completer<void>();
      server.hold['GET /defaults'] = gate.future;
      final started = slicer.start();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await open(name: 'lid.stl');
      gate.complete();
      await started;
      await restart();
      expect([for (final p in slicer.parts) p.name], ['bracket.stl', 'lid.stl']);
    });

    test('a very small part from an earlier version of the app can still be opened', () async {
      await open();
      await saved();
      final file = jsonOf(slicer.printId!);
      final text = file.readAsStringSync(), small = text.replaceFirst(RegExp(r'"scale":1(\.0)?'), '"scale":0.004');
      expect(small, isNot(text));
      file.writeAsStringSync(small);
      slicer.dispose();
      await prints.settled();
      file.writeAsStringSync(small);
      slicer = controllerFor(server, folder, prints: prints);
      await slicer.start();
      expect(slicer.parts.single.placement.scale, 0.004);
    });

    test('a last-used printer that this server can never set up: another is chosen, and said', () async {
      await slicer.choosePrinter('square');
      server.instead['GET /printers/square'] = [for (var i = 0; i < 9; i++) FakeSlicer.refusal('unknown_quality', message: 'No.')];
      await restart();
      expect((slicer.stage, slicer.printer!.id), (SlicerStage.ready, 'tested'));
      expect(slicer.setupNotice, allOf(contains('Acme Boxy'), contains("can't be used on this server")));
      // Sending something opens the slicer and adds it at once: the message must still be there.
      await open();
      expect(slicer.setupNotice, contains('Acme Boxy'));
      await slicer.choosePrinter('round');
      expect(slicer.setupNotice, isNull);
    });

    test('a last-used printer that failed only this once stays the one chosen', () async {
      await slicer.choosePrinter('square');
      server.instead['GET /printers/square'] = [FakeSlicer.json({'detail': 'down'}, 500)];
      await restart();
      expect(slicer.stage, SlicerStage.unavailable);
      await slicer.start();
      expect(slicer.printer!.id, 'square');
    });

    test('opened, shown for another printer and left: it is the one that comes back', () async {
      await slicer.choosePrinter('square');
      await open();
      final id = slicer.printId!;
      await slicer.newPrint();
      await slicer.choosePrinter('tested');
      await open(name: 'lid.stl');
      server.printers.remove('square');
      await slicer.start();
      await slicer.openPrint(id);
      await restart();
      expect((slicer.printId, slicer.parts.single.name), (id, 'bracket.stl'));
    });

    test('a save that fails while the list is being read: the plate is still not put away', () async {
      await open();
      await saved();
      final own = Directory('${kept.path}/${slicer.printId}')..deleteSync(recursive: true);
      File(own.path).writeAsStringSync('');
      slicer.rename(slicer.parts.single, 'arranged');
      // The first is on its way, and the list finds nothing left to write.
      final first = slicer.recentPrints(), second = slicer.recentPrints();
      expect(await slicer.newPrint(), isFalse);
      expect(slicer.parts.single.name, 'arranged');
      await (first, second).wait;
      File(own.path).deleteSync();
    });

    test('a plate that could not be kept is not put away', () async {
      await open();
      await saved();
      final other = slicer.printId!;
      await slicer.newPrint();
      await open(name: 'lid.stl');
      await saved();
      // From now on nothing can be written for this print.
      final own = Directory('${kept.path}/${slicer.printId}')..deleteSync(recursive: true);
      File(own.path).writeAsStringSync('');
      slicer.rename(slicer.parts.single, 'arranged');
      expect(await slicer.newPrint(), isFalse);
      expect(slicer.parts.single.name, 'arranged');
      expect(slicer.keepProblem, contains("can't be kept"));
      slicer.dropKeepProblem();
      expect(await slicer.openPrint(other), isFalse);
      expect(slicer.parts.single.name, 'arranged');
      expect(slicer.keepProblem, contains("can't be kept"));
      File(own.path).deleteSync();
    });

    test('a printer or a filament that this server does not have: said, also when it comes back by itself, and only a change writes it over', () async {
      await slicer.choosePrinter('square');
      slicer.setSettings({SettingName.infill: 40.0, SettingName.nozzle: 222.0});
      await open();
      await saved();
      final id = slicer.printId!, text = jsonOf(id).readAsStringSync();
      final square = server.printers.remove('square')!;
      await restart();
      expect(slicer.setupNotice, contains("made for Acme Boxy 0.6 nozzle, which can't be used on this server"));
      expect((slicer.printer!.id == 'square', slicer.number(SettingName.infill), slicer.number(SettingName.nozzle)), (false, 40.0, 240.0), reason: 'the same kind of plastic, at its own temperature');
      await saved();
      expect(jsonOf(id).readAsStringSync(), text);
      server.printers['square'] = square;
      await restart();
      expect((slicer.printer!.id, slicer.number(SettingName.nozzle), slicer.setupNotice), ('square', 222.0, null));

      // The same kind of plastic, not the kind on the screen.
      await slicer.choosePrinter('tested');
      await slicer.chooseFilament('petg');
      slicer.setSetting(SettingName.nozzle, 249.0);
      await saved();
      final plates = jsonOf(id).readAsStringSync();
      await slicer.newPrint();
      await slicer.chooseFilament('pla');
      final all = server.filaments['tested']!;
      server.filaments['tested'] = [for (final f in all) f['id'] == 'petg' ? {...f, 'id': 'petg-other', 'name': 'Other PETG'} : f];
      await slicer.start();
      expect(await slicer.openPrint(id), isTrue);
      expect((slicer.filament!.id, slicer.number(SettingName.nozzle)), ('petg-other', 240.0));
      expect(slicer.setupNotice, contains('Other PETG'));
      await saved();
      expect(jsonOf(id).readAsStringSync(), plates);
      slicer.setSetting(SettingName.infill, 55.0);
      await saved();
      expect(jsonOf(id).readAsStringSync(), contains('petg-other'));
      await slicer.chooseFilament('pla');
      expect(slicer.setupNotice, isNull, reason: 'it is not shown with that one any more');
    });

    test('a print for a printer this server does not have: shown for the one chosen, and said', () async {
      await slicer.choosePrinter('square');
      await open();
      final id = slicer.printId!;
      await slicer.newPrint();
      await slicer.choosePrinter('tested');
      server.printers.remove('square');
      await restart();
      expect(await slicer.openPrint(id), isTrue);
      expect(slicer.setupNotice, contains('This print was made for Acme Boxy'));
      expect((slicer.printer!.id, slicer.parts.single.problem), ('tested', null));
      // A choice that fails changes nothing, and the new print has the same printer.
      server.instead['GET /printers/round'] = [for (var i = 0; i < 9; i++) FakeSlicer.json({'detail': 'down'}, 500)];
      await slicer.choosePrinter('round');
      slicer.dropSetupProblem();
      expect(slicer.setupNotice, contains('This print was made for Acme Boxy'));
      await slicer.chooseFilament('pla');
      expect((slicer.printer!.id, slicer.filament!.id), ('tested', 'pla'));
      expect(slicer.setupNotice, startsWith('Acme Boxy'), reason: 'it is still another printer');
      expect(await slicer.newPrint(), isTrue);
      expect(slicer.setupNotice, allOf(startsWith('Acme Boxy'), contains('is chosen instead'), isNot(contains('This print'))));
      slicer.dropSetupNotice();
      expect(slicer.setupNotice, isNull);
    });

    test('files go once neither the plate nor undo needs them', () async {
      await open();
      await open(name: 'lid.stl');
      slicer.remove(slicer.parts.last);
      await saved();
      expect(filesOf(slicer.printId!).where((f) => f.endsWith('.stl')), hasLength(2), reason: 'undo would bring it back');
      slicer
        ..undo()
        ..undo();
      expect(slicer.parts, hasLength(1));
      slicer.rename(slicer.parts.single, 'x'); // the other can not be redone any more
      await saved();
      expect(filesOf(slicer.printId!).where((f) => f.endsWith('.stl')), hasLength(1));
      // What only undo needed goes when the screen is closed.
      await open(name: 'lid.stl');
      slicer.undo();
      await restart();
      expect(filesOf(slicer.printId!).where((f) => f.endsWith('.stl')), hasLength(1));
    });

    test('the oldest go beyond the limits, never the open one', () async {
      await open();
      await saved();
      final id = slicer.printId!;
      final json = jsonDecode(jsonOf(id).readAsStringSync()) as Map<String, dynamic>;
      void put(String name, int minutes, {int bytes = 0}) {
        Directory('${kept.path}/$name').createSync();
        jsonOf(name).writeAsStringSync(jsonEncode({...json, 'changed': minutes * 60000}));
        if (bytes > 0) (File('${kept.path}/$name/part-a-0.stl').openSync(mode: FileMode.write)..truncateSync(bytes)).closeSync(); // takes no room
      }

      for (var i = 0; i < kMostPrints + 4; i++) {
        put('pold$i', i);
      }
      await open(name: 'lid.stl');
      await saved();
      var left = await prints.all();
      expect(left.prints, hasLength(kMostPrints));
      expect(left.prints.first.id, id);
      expect(left.prints.last.id, 'pold5');

      put('pbig0', 1000000, bytes: kMostPrintBytes ~/ 2);
      put('pbig1', 1000001, bytes: kMostPrintBytes ~/ 2 + 1);
      await open(name: 'third.stl');
      await saved();
      left = await prints.all();
      expect({for (final p in left.prints) p.id}, {id, 'pbig1'});
    });

    test('a file opened and then left creates nothing', () async {
      final file = File('${folder.path}/tiny.stl')..writeAsBytesSync(boxStl(0.1, 0.1, 0.1));
      await slicer.openFile(path: file.path, name: 'tiny.stl', extension: 'stl', askUnit: (_) async => null);
      expect(slicer.hasParts, isFalse);
      await restart();
      expect(kept.existsSync() ? kept.listSync() : const <Object>[], isEmpty);
    });
  });
}

extension on Directory {
  /// A file where the folder should be: nothing can be written into it.
  void writeAsFileInstead() => File(path).writeAsStringSync('');
}
