// Parts sent from a design: on the plate, and swapped for a newer version in place.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/mesh_viewer/mesh_data.dart';
import 'package:didsa_cad_client/mesh_viewer/send_mesh.dart';
import 'package:didsa_cad_client/slicer/design_link.dart';
import 'package:didsa_cad_client/slicer/incoming.dart';
import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/place_as.dart';
import 'package:didsa_cad_client/slicer/send_from_design.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:vector_math/vector_math.dart' as vm;

import 'support/fake_slicer.dart';
import 'support/waits.dart';

void main() {
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;
  late OpenDesign design;

  final plate = BodyRef(const [], 'plate'), left = BodyRef(const ['a'], 'peg'), right = BodyRef(const ['b'], 'peg');

  setUp(() async {
    await useFakeServer();
    folder = Directory.systemTemp.createTempSync('slicer-design-');
    server = FakeSlicer();
    // A plate, and one peg placed twice: 100 mm apart, on top of it.
    server.design.addAll({
      '|plate': DesignBody('Plate', 'plate-1', boxStl(140, 40, 5)),
      'a|peg': DesignBody('Peg', 'peg-1', boxStl(10, 10, 30, at: [10, 15, 5])),
      'b|peg': DesignBody('Peg', 'peg-1', boxStl(10, 10, 30, at: [110, 15, 5])),
    });
    OpenDesign.current = design = OpenDesign('design', sessionId: 'session', name: 'Rack');
    slicer = controllerFor(server, folder);
    await slicer.start();
  });

  tearDown(() async {
    OpenDesign.current = null;
    slicer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });

  Future<bool> send(List<BodyRef> bodies, {PlaceAs placeAs = PlaceAs.apart}) => slicer.addFromDesign(design, bodies, placeAs: placeAs);

  Future<void> until(bool Function() done) => waitUntil(done);

  /// What a part looks like on the plate: its middle, and how wide, deep and tall it stands.
  List<double> stands(PlatePart part) => [part.placement.x, part.placement.y, part.placement.bounds.width, part.placement.bounds.depth, part.topMm];
  Matcher near(List<double> values) => pairwiseCompare<double, double>(values, (a, b) => (a - b).abs() < 1e-3, 'close to');

  group('sending', () {
    test('a part placed twice is two parts, each standing on the plate in free space, sent once and undone in one step', () async {
      expect(await send([plate, left, right]), isTrue);
      expect([for (final part in slicer.parts) part.name], ['Plate', 'Peg', 'Peg 2']);
      expect(slicer.misplaced, isEmpty);
      expect([for (final part in slicer.parts) part.placement.matrix.transform3(vm.Vector3(part.model.min.x, part.model.min.y, part.model.min.z)).z.abs() < 1e-3], everyElement(isTrue));
      expect(slicer.parts.first.placement.x, closeTo(100, 1e-3), reason: 'the largest has the middle');
      expect(slicer.canSlice, isTrue);
      await slicer.slice();
      expect(server.calls.where((c) => c == 'POST /models'), isEmpty, reason: 'the server has them already');
      expect([for (final item in server.orders.single['items'] as List) (item as Map)['model_id']], ['model-1', 'model-2', 'model-3']);
      slicer.undo();
      expect(slicer.hasParts, isFalse);
    });

    test('side by side: as they are in the design, each on the plate', () async {
      await send([left, right, plate], placeAs: PlaceAs.sideBySide);
      final [a, b, p] = slicer.parts;
      expect(b.placement.x - a.placement.x, closeTo(100, 1e-3));
      expect(b.placement.y, closeTo(a.placement.y, 1e-3));
      expect(p.placement.x - a.placement.x, closeTo(70 - 15, 1e-3));
      expect([a.topMm, p.topMm], near([30, 5]));
      // The pegs stood on the plate in the design. Here all three stand on the printer's, in each other, and that is said.
      expect(slicer.misplaced, hasLength(3));
    });

    test('side by side beside what is there: moved as one', () async {
      await send([left]);
      await send([left, right], placeAs: PlaceAs.sideBySide);
      final [_, a, b] = slicer.parts;
      final dx = b.placement.x - a.placement.x, dy = b.placement.y - a.placement.y;
      expect(dx * dx + dy * dy, closeTo(100 * 100, 1e-2));
      expect(slicer.misplaced, isEmpty);
    });

    test('for a new plate that is left meanwhile: still on a plate of their own', () async {
      await send([plate]);
      final first = slicer.plate;
      slicer.addPlate();
      final gate = Completer<void>();
      server.hold['POST /document/parts/design/slicer-models'] = gate.future;
      final sent = send([left, right]);
      slicer.showPlate(first);
      expect(slicer.plates, [first]);
      gate.complete();
      expect(await sent, isTrue);
      expect([for (final p in slicer.plates) p.parts.length], [1, 2]);
      expect(slicer.parts, hasLength(2), reason: 'the plate they are on is shown');
      slicer.undo();
      expect([for (final p in slicer.plates) p.parts.length], [1]);
    });

    test('a surface is refused in words, and nothing is left behind', () async {
      server.design['|skin'] = DesignBody('Skin', 's', null);
      expect(await send([plate, BodyRef(const [], 'skin')]), isFalse);
      expect(slicer.openProblem, contains('Skin is a surface, not a solid'));
      expect((slicer.hasParts, slicer.opening), (false, false));
    });

    test('too many, a server that is too old, and one that forgets the model: said, not half done', () async {
      expect(await send(List.filled(201, plate)), isFalse);
      expect(slicer.openProblem, contains('200 parts at most'));
      server.instead['GET /models/model-2'] = [FakeSlicer.refusal('model_expired', message: 'Gone.', status: 404)];
      expect(await send([plate, left]), isFalse);
      expect(slicer.hasParts, isFalse);
      server.features = ['slicer', 'slicer.send'];
      await slicer.start();
      expect(await send([plate]), isFalse);
      expect(slicer.openProblem, contains('too old'));
    });
  });

  group('a newer version', () {
    Future<void> comeBack() => slicer.checkDesign();
    void grow() => server.design['a|peg']!
      ..stl = boxStl(12, 10, 50, at: [10, 15, 5])
      ..fingerprint = 'peg-2';

    test('is not offered while there is no server to fetch it from', () async {
      await send([plate, left]);
      grow();
      await comeBack();
      expect(slicer.partsWith(DesignNews.newer), hasLength(1));
      server.instead['GET /info'] = [http.Response('', 502)];
      await slicer.start();
      expect(slicer.takesDesigns, isFalse);
      expect(slicer.partsWith(DesignNews.newer), isEmpty);
      await slicer.start();
      await comeBack();
      expect(slicer.partsWith(DesignNews.newer), hasLength(1));
    });

    test('is offered and swapped in: place, turn, size, side and copies stay, in one undo step', () async {
      await send([plate, left]);
      final peg = slicer.parts.last;
      slicer
        ..select(peg)
        ..turnTo(30)
        ..resizeTo(2)
        ..mirror()
        ..chooseTool(PartTool.copies)
        ..chooseCopies(way: CopyWay.number, count: 2)
        ..addCopies()
        ..rename(peg, 'my peg');
      final before = [for (final part in slicer.parts) (part.name, part.placement.x, part.placement.y, part.placement.turn, part.placement.scale, part.placement.mirrored)];
      await comeBack();
      expect(slicer.partsWith(DesignNews.newer), isEmpty);

      grow();
      await comeBack();
      expect(slicer.partsWith(DesignNews.newer), hasLength(3), reason: 'the peg and its two copies');
      await slicer.updateFromDesign();
      expect([for (final part in slicer.parts) (part.name, part.placement.x, part.placement.y, part.placement.turn, part.placement.scale, part.placement.mirrored)], before);
      expect(peg.topMm, closeTo(100, 1e-3));
      expect({for (final part in slicer.parts.skip(1)) part.model}, hasLength(1), reason: 'one model for all copies');
      expect(slicer.linkedTo(peg), hasLength(2));
      expect(slicer.partsWith(DesignNews.newer), isEmpty);
      // The copies still change together.
      slicer
        ..select(peg)
        ..resizeTo(1);
      expect([for (final part in slicer.parts.skip(1)) part.topMm], near([50, 50, 50]));
      slicer
        ..undo()
        ..undo();
      expect(peg.topMm, closeTo(60, 1e-3));
      expect(slicer.partsWith(DesignNews.newer), hasLength(3), reason: 'it is the old one again');
      slicer.redo();
      expect(peg.topMm, closeTo(100, 1e-3));
    });

    test('of a body placed twice: each is asked for by its own place, and one can be updated alone', () async {
      await send([left, right]);
      for (final key in ['a|peg', 'b|peg']) {
        server.design[key]!
          ..stl = boxStl(10, 10, 40)
          ..fingerprint = 'peg-2';
      }
      await comeBack();
      expect(server.asked.last.$2, ['a|peg', 'b|peg']);
      await slicer.updateFromDesign(slicer.parts.first);
      expect([for (final part in slicer.parts) part.topMm], near([40, 30]));
      expect(slicer.partsWith(DesignNews.newer), [slicer.parts.last]);
    });

    test('only moved in the design: nothing to say', () async {
      await send([left]);
      server.design['a|peg']!.stl = boxStl(10, 10, 30, at: [60, 60, 60]);
      await comeBack();
      expect(slicer.newsOf(slicer.parts.single), DesignNews.none);
    });

    test('changed and turned over in the design: it stays the way up it was', () async {
      await send([left]);
      // Its 30 mm now lie along the design's y, and one side is 12.
      server.design['a|peg']!
        ..stl = boxStl(12, 30, 10)
        ..matrix = [1, 0, 0, 0, 0, 0, -1, 0, 0, 1, 0, 0]
        ..fingerprint = 'peg-2';
      await comeBack();
      await slicer.updateFromDesign();
      expect(stands(slicer.parts.single).sublist(2), near([12, 10, 30]));
    });

    test('laid on its side here: the new one lies on the same side', () async {
      await send([left]);
      slicer
        ..select(slicer.parts.single)
        ..tip(TipWay.sideways);
      await until(() => !slicer.tipping);
      expect(slicer.parts.single.topMm, closeTo(10, 1e-3));
      grow();
      await comeBack();
      await slicer.updateFromDesign();
      expect(stands(slicer.parts.single).sublist(2), near([50, 10, 12]));
    });

    test('that no longer fits is put there all the same, and said', () async {
      await send([left]);
      server.design['a|peg']!
        ..stl = boxStl(250, 10, 30)
        ..fingerprint = 'peg-2';
      await comeBack();
      await slicer.updateFromDesign();
      expect(slicer.parts.single.problem, isNotNull);
      expect(slicer.toolProblem, contains('no longer fits'));
      expect(slicer.canSlice, isFalse);
    });

    test('a body that has gone: said once, and the part stays', () async {
      await send([plate, left, right]);
      server.design.remove('a|peg');
      server.design['b|peg']!.stl = null; // became a surface
      server.design['|plate']!.fingerprint = 'plate-2';
      await comeBack();
      expect([for (final part in slicer.parts) slicer.newsOf(part)], [DesignNews.newer, DesignNews.gone, DesignNews.gone]);
      expect(slicer.newlyGone, hasLength(2));
      slicer.dropGone();
      await comeBack();
      expect(slicer.newlyGone, isEmpty);
      final was = slicer.parts[1].model;
      await slicer.updateFromDesign();
      expect(slicer.parts[1].model, was);
      expect(slicer.newsOf(slicer.parts[0]), DesignNews.none);
    });

    test('another design with the same ids is never taken for it', () async {
      await send([left]);
      grow();
      // The same file, opened again: another document in the same session.
      OpenDesign.current = OpenDesign('design', sessionId: 'session');
      final before = server.asked.length;
      await comeBack();
      expect(server.asked, hasLength(before));
      expect(slicer.newsOf(slicer.parts.single), DesignNews.none);
      await slicer.updateFromDesign();
      expect(slicer.parts.single.topMm, closeTo(30, 1e-3));

      // Closed altogether.
      OpenDesign.current = null;
      await comeBack();
      expect(server.asked, hasLength(before));
    });

    test('news of a design that was closed since is forgotten', () async {
      await send([left]);
      grow();
      await comeBack();
      expect(slicer.partsWith(DesignNews.newer), hasLength(1));
      OpenDesign.current = null;
      await comeBack();
      expect(slicer.partsWith(DesignNews.newer), isEmpty);
    });

    test('a server that has lost the design, or does not answer: quiet, and an Update that fails changes nothing', () async {
      await send([left]);
      grow();
      await comeBack();
      server.openDesign = 'other|design';
      await comeBack();
      await slicer.updateFromDesign();
      expect(slicer.toolProblem, contains("Couldn't update"));
      expect((slicer.updating, slicer.canEdit, slicer.canUndo), (false, true, true));
      expect(slicer.parts.single.topMm, closeTo(30, 1e-3));
    });

    test('nothing can be changed while it is fetched', () async {
      await send([left]);
      grow();
      await comeBack();
      final done = slicer.updateFromDesign();
      expect((slicer.updating, slicer.canEdit, slicer.canSlice), (true, false, false));
      await done;
      expect(slicer.canSlice, isTrue);
    });
  });

  group('one object', () {
    final all = [plate, left, right];

    setUp(() async {
      server.features = [...server.features, kJoinFeature];
      // The pegs are where the assembly puts them, not only where their models are.
      server.design['a|peg']!.matrix = [1, 0, 0, 10, 0, 1, 0, 15, 0, 0, 1, 5];
      server.design['b|peg']!.matrix = [1, 0, 0, 110, 0, 1, 0, 15, 0, 0, 1, 5];
      await slicer.start();
    });

    Future<bool> join([List<BodyRef>? bodies]) => send(bodies ?? all, placeAs: PlaceAs.oneObject);
    DesignNews news() => slicer.newsOf(slicer.parts.first);
    List<Object> places() => [for (final p in slicer.parts) (p.name, p.placement.x, p.placement.y, p.placement.turn, p.placement.scale, p.placement.mirrored, p.kept)];

    void grow() => server.design['a|peg']!
      ..stl = boxStl(10, 10, 50, at: [10, 15, 5])
      ..fingerprint = 'peg-2';

    test('one part with the name of the assembly and its true height, sliced from the one model the server made, and undone in one step', () async {
      expect(await join(), isTrue);
      final part = slicer.parts.single;
      expect((part.name, part.model.name), ('Rack', 'Rack'));
      expect(stands(part), near([100, 100, 140, 40, 35]));
      expect(server.joins, [['model-1', 'model-2', 'model-3']]);
      expect(server.calls.where((c) => c.startsWith('GET /models/')), ['GET /models/model-4'], reason: 'the separate ones are not fetched');
      expect((slicer.opening, slicer.openingOnServer, slicer.partsNotice, slicer.misplaced.length), (false, null, null, 0));
      await slicer.slice();
      expect([for (final item in server.orders.single['items'] as List) (item as Map)['model_id']], ['model-4']);
      expect(server.calls.where((c) => c == 'POST /models'), isEmpty);
      slicer.undo();
      expect(slicer.hasParts, isFalse);
      slicer.redo();
      expect(slicer.parts.single.topMm, closeTo(35, 1e-3));
    });

    test('several placed otherwise, and one alone, are never joined', () async {
      await send(all);
      await send(all, placeAs: PlaceAs.sideBySide);
      await join([left]);
      expect(server.joins, isEmpty);
      expect(slicer.parts.last.source, isA<DesignLink>());
    });

    test('in pieces that do not touch: said', () async {
      server.pieces = 2;
      expect(await join([left, right]), isTrue);
      expect(slicer.partsNotice, startsWith('Rack is in 2 pieces that do not touch each other.'));
      // This server has no setting for the gaps between them.
      expect(slicer.partsNotice, endsWith('or on supports.'));
      server.more = {...kMadeUpSettings};
      await slicer.start();
      expect(await join([left, right]), isTrue);
      expect(slicer.partsNotice, endsWith('"Close gaps up to" in All settings, now 0.1 mm, says how narrow.'));
    });

    test('a design without a name', () async {
      OpenDesign.current = design = OpenDesign('design', sessionId: 'session');
      await join();
      expect(slicer.parts.single.name, 'Assembly');
    });

    test('what cannot be done is said, and nothing is left behind', () async {
      server.joinError = (code: 'not_joined', message: 'The server could not join these.');
      expect(await join(), isFalse);
      expect(slicer.openProblem, "Couldn't get the parts from the design. The server could not join these.");
      expect((slicer.hasParts, slicer.opening, slicer.openingOnServer), (false, false, null));
      expect(await join(List.filled(201, plate)), isFalse);
      expect(slicer.openProblem, contains('made of 200 parts at most'));
      server.features = ['slicer', kSendFeature, kModelFilesFeature];
      await slicer.start();
      expect(await join(), isFalse);
      expect(slicer.openProblem, contains('Update the server first'));
    });

    test('cancel while the server joins: it is told to stop, and the plate is as it was', () async {
      server.readsFor = 1 << 30;
      final joining = join();
      await until(() => server.calls.where((c) => c == 'GET /files/join-1').length > 2);
      expect((slicer.opening, slicer.openingOnServer), (true, 'Joining 3 parts…'));
      slicer.cancelOpening();
      expect((slicer.opening, slicer.openingOnServer), (false, null));
      expect(await joining, isFalse);
      await until(() => server.deleted.isNotEmpty);
      expect(server.deleted, ['join-1']);
      expect((slicer.hasParts, slicer.openProblem), (false, null));
    });

    test('a changed part: the whole is swapped where it stands, with its copies, in one undo step', () async {
      await join();
      final whole = slicer.parts.single;
      slicer
        ..select(whole)
        ..turnTo(90)
        ..resizeTo(0.5)
        ..mirror()
        ..chooseTool(PartTool.copies)
        ..chooseCopies(way: CopyWay.number, count: 1)
        ..addCopies()
        ..rename(whole, 'my rack')
        ..keepHere(whole, true);
      final before = places();
      await slicer.checkDesign();
      expect(news(), DesignNews.none);
      grow();
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), hasLength(2));
      expect(slicer.goneFrom(whole), isEmpty);
      await slicer.updateFromDesign();
      expect(server.joins, hasLength(2), reason: 'joined once for both');
      expect(places(), before);
      expect([for (final p in slicer.parts) p.topMm], near([27.5, 27.5]));
      final [a, b] = slicer.parts;
      expect((identical(a.model, b.model), identical(a.placement.foot, b.placement.foot), slicer.linkedTo(a).single), (true, true, b));
      expect(slicer.partsWith(DesignNews.newer), isEmpty);
      slicer.undo();
      expect([for (final p in slicer.parts) p.topMm], near([17.5, 17.5]));
      expect(slicer.partsWith(DesignNews.newer), hasLength(2));
      slicer.redo();
      expect(news(), DesignNews.none);
    });

    test('a part that moved in the assembly is news. All of it moved, or put back by the mates a hair off, is not', () async {
      await join();
      for (final body in server.design.values) {
        // A quarter turn about z and a push, all of them alike.
        final [_, _, _, x, _, _, _, y, _, _, _, z] = body.matrix;
        body.matrix = [0, -1, 0, 7 - y, 1, 0, 0, x + 3, 0, 0, 1, z + 20 + 1e-6];
      }
      await slicer.checkDesign();
      expect(news(), DesignNews.none);
      server.design['b|peg']!
        ..matrix = ([...server.design['b|peg']!.matrix]..[11] += 2)
        ..stl = boxStl(10, 10, 30, at: [110, 15, 7]);
      await slicer.checkDesign();
      expect(news(), DesignNews.newer);
      await slicer.updateFromDesign();
      expect(slicer.parts.single.topMm, closeTo(37, 1e-3));
      expect(news(), DesignNews.none);
    });

    test('a part that has gone: named, and left out by Update. When all have gone the object stays', () async {
      await join();
      server.design.remove('a|peg');
      await slicer.checkDesign();
      expect(news(), DesignNews.newer);
      expect(slicer.goneFrom(slicer.parts.single), ['Peg']);
      await slicer.updateFromDesign();
      expect(server.joins.last, hasLength(2));
      expect((news(), slicer.goneFrom(slicer.parts.single).length), (DesignNews.none, 0));

      // One left needs no joining, and is still that object.
      server.design.remove('b|peg');
      await slicer.checkDesign();
      await slicer.updateFromDesign();
      expect(server.joins, hasLength(2));
      expect(slicer.parts.single.topMm, closeTo(5, 1e-3));

      slicer.undo();
      server.design.clear();
      await slicer.checkDesign();
      expect(news(), DesignNews.gone);
      expect(slicer.newlyGone, hasLength(1));
      slicer.dropGone();
      expect(slicer.newlyGone, isEmpty);
      final was = slicer.parts.single.model;
      await slicer.updateFromDesign();
      expect(slicer.parts.single.model, was);
    });

    test('beside a part of its own of the same body: each has its own version, and one can be updated alone', () async {
      await join();
      await send([left]);
      grow();
      await slicer.checkDesign();
      expect(slicer.partsWith(DesignNews.newer), hasLength(2));
      await slicer.updateFromDesign(slicer.parts.last);
      expect([for (final p in slicer.parts) p.topMm], near([35, 50]));
      await slicer.updateFromDesign();
      expect([for (final p in slicer.parts) p.topMm], near([55, 50]));
    });

    test('one object that cannot be joined again does not hold up the others, and is named', () async {
      await join();
      await send([left]);
      grow();
      await slicer.checkDesign();
      server.joinError = (code: 'not_joined', message: 'It could not be joined.');
      await slicer.updateFromDesign();
      expect([for (final p in slicer.parts) p.topMm], near([35, 50]));
      expect(slicer.toolProblem, "Couldn't update Rack. It could not be joined.");
      expect(slicer.partsWith(DesignNews.newer), [slicer.parts.first]);
      expect((slicer.updating, slicer.canEdit), (false, true));
    });

    test('a server that fails over the object still gives the others; one that is gone is not waited for again and again, and all that it kept are counted', () async {
      final others = [for (var i = 0; i < 5; i++) BodyRef(['m$i'], 'peg')];
      for (final ref in others) {
        server.design['$ref'] = DesignBody('Peg', 'peg-1', boxStl(5, 5, 10));
      }
      await join();
      await send(others);
      for (final body in server.design.values) {
        body.fingerprint += '+';
      }
      await slicer.checkDesign();
      server.instead['POST /join'] = [http.Response('', 500)];
      await slicer.updateFromDesign();
      expect(slicer.toolProblem, startsWith("Couldn't update Rack. "));
      expect(slicer.partsWith(DesignNews.newer), [slicer.parts.first]);

      for (final body in server.design.values) {
        body.fingerprint += '+';
      }
      await slicer.checkDesign();
      // The first of the five comes, and then the connection is gone.
      final first = server.models.length + 4; // after the three bodies of the object
      for (var i = 1; i < 5; i++) {
        server.instead['GET /models/model-${first + i}'] = [http.Response('', 502)];
      }
      server.instead['POST /join'] = [http.Response('', 502)];
      server.calls.clear();
      await slicer.updateFromDesign();
      expect(server.calls.where((c) => c.startsWith('GET /models/')), hasLength(3), reason: 'two in a row did not come');
      expect(slicer.partsWith(DesignNews.newer), hasLength(5));
      expect(slicer.toolProblem, startsWith("Couldn't update 5 parts. "));
    });

    test('cancelled while many bodies are asked for: the rest are not', () async {
      final many = [for (var i = 0; i < 230; i++) BodyRef(['m$i'], 'peg')];
      for (final ref in many) {
        server.design['$ref'] = DesignBody('Peg', 'peg-1', boxStl(1, 1, 1));
      }
      await join(many.sublist(0, 115));
      await join(many.sublist(115));
      for (final ref in many) {
        server.design['$ref']!.fingerprint = 'peg-2';
      }
      await slicer.checkDesign();
      server.asked.clear();
      final gate = Completer<void>();
      server.hold['POST /document/parts/design/slicer-models'] = gate.future;
      final updating = slicer.updateFromDesign();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      slicer.cancelOpening();
      gate.complete();
      await updating;
      expect(server.asked, hasLength(1));
      expect((slicer.updating, slicer.toolProblem, slicer.partsWith(DesignNews.newer).length), (false, null, 2));
    });

    test('more bodies than the server takes at once are asked about in turns', () async {
      final many = [for (var i = 0; i < 230; i++) BodyRef(['m$i'], 'peg')];
      for (final ref in many) {
        server.design['$ref'] = DesignBody('Peg', 'peg-1', boxStl(1, 1, 1));
      }
      await join(many.sublist(0, 115));
      await join(many.sublist(115));
      server.design['m3|peg']!.fingerprint = 'peg-2';
      server.design.remove('m229|peg');
      server.asked.clear();
      await slicer.checkDesign();
      expect([for (final (_, bodies) in server.asked) bodies.length], [200, 30, 29]);
      expect(slicer.partsWith(DesignNews.newer), hasLength(2));
      expect(slicer.goneFrom(slicer.parts.last), ['Peg']);
      await slicer.updateFromDesign();
      expect((slicer.toolProblem, slicer.partsWith(DesignNews.newer).length), (null, 0));
    });

    for (final updating in [false, true]) {
      test('leaving the screen while the server ${updating ? 'joins for an Update' : 'joins'}: it is told to stop before the connection closes', () async {
        if (updating) {
          await join();
          grow();
          await slicer.checkDesign();
        }
        final id = updating ? 'join-2' : 'join-1';
        server.readsFor = 1 << 30;
        unawaited(updating ? slicer.updateFromDesign() : join());
        await until(() => server.calls.where((c) => c == 'GET /files/$id').length > 1);
        final told = Completer<void>();
        server.hold['DELETE /files/*'] = told.future;
        slicer.dispose();
        await until(() => server.calls.contains('DELETE /files/$id'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(server.closed, isFalse);
        told.complete();
        await until(() => server.closed);
        expect(server.deleted, [id]);
        slicer = controllerFor(server, folder);
      });
    }

    test('changed, and all of it turned over in the design: it keeps the way up it has here', () async {
      await join();
      // A quarter turn about x of the whole: what was up is now along -y.
      server.design['|plate']!
        ..stl = boxStl(140, 5, 40, at: [0, -5, 0])
        ..matrix = [1, 0, 0, 0, 0, 0, -1, 0, 0, 1, 0, 0];
      for (final (key, x) in [('a|peg', 10.0), ('b|peg', 110.0)]) {
        server.design[key]!
          ..stl = boxStl(10, 45, 10, at: [x, -50, 15])
          ..matrix = [1, 0, 0, x, 0, 0, -1, -5, 0, 1, 0, 15]
          ..fingerprint = 'peg-2';
      }
      await slicer.checkDesign();
      await slicer.updateFromDesign();
      expect(stands(slicer.parts.single).sublist(2), near([140, 40, 50]));
    });

    test('one of them turned over: the object stands as the assembly does', () async {
      await join();
      server.design['a|peg']!
        ..stl = boxStl(30, 10, 10, at: [10, 15, 5])
        ..matrix = [0, 0, 1, 10, 0, 1, 0, 15, -1, 0, 0, 15];
      await slicer.checkDesign();
      expect(news(), DesignNews.newer);
      await slicer.updateFromDesign();
      expect(stands(slicer.parts.single).sublist(2), near([140, 40, 35]));
    });

    test('an Update can be cancelled, and one that fails changes nothing', () async {
      await join();
      grow();
      await slicer.checkDesign();
      server.readsFor = 1 << 30;
      final updating = slicer.updateFromDesign();
      await until(() => server.calls.where((c) => c == 'GET /files/join-2').length > 1);
      expect(slicer.updateCanStop, isTrue);
      slicer.cancelOpening();
      await updating;
      expect((slicer.updating, slicer.updateCanStop, slicer.toolProblem, slicer.canEdit), (false, false, null, true));
      expect(slicer.parts.single.topMm, closeTo(35, 1e-3));
      expect(news(), DesignNews.newer);
      server
        ..readsFor = 0
        ..joinError = (code: 'too_large', message: 'Too much detail.');
      await slicer.updateFromDesign();
      expect(slicer.toolProblem, "Couldn't update from the design. Too much detail.");
      expect(slicer.parts.single.topMm, closeTo(35, 1e-3));
    });
  });

  group('the list to choose from', () {
    BodyMeshDto body(String id, {bool hidden = false, bool surface = false, bool curve = false}) =>
        BodyMeshDto(bodyId: id, source: 'computed', mesh: MeshDto(vertices: const [], normals: const [], triangleIndices: const []), hidden: hidden, isSurface: surface, isCurve: curve);
    AssemblyOccurrenceInstanceDto at(List<String> path, String part, {bool hidden = false}) => AssemblyOccurrenceInstanceDto(
          occurrencePath: path,
          partId: part,
          worldTransform: RigidTransformDto(translation: [0, 0, 0], rotationAxis: [0, 0, 1], rotationAngleDegrees: 0),
          hidden: hidden,
        );
    final mesh = AssemblyMeshDto(
      geometry: [
        AssemblyBodyGeometryDto(partId: 'root', bodies: [body('one'), body('two', hidden: true), body('skin', surface: true), body('wire', curve: true)]),
        AssemblyBodyGeometryDto(partId: 'peg', bodies: [body('peg')]),
      ],
      instances: [at([], 'root'), at(['a'], 'peg'), at(['b'], 'peg', hidden: true), at(['sub', 'c'], 'peg')],
    );
    List<SendableBody> list({Set<String> hiddenPaths = const {}}) => sendableBodies(mesh, rootName: 'Rack', names: const {'a': 'Peg <1>', 'b': 'Peg <2>'}, hiddenPaths: hiddenPaths);

    test('every body in every place, with what is hidden and what is no solid; hidden rows of the tree count', () {
      expect([for (final b in list()) (b.name, b.shown, b.solid)], [
        ('Rack 1', true, true),
        ('Rack 2', false, true),
        ('Rack 3', true, false),
        ('Peg <1>', true, true),
        ('Peg <2>', false, true),
        ('Component', true, true),
      ]);
      expect([for (final b in list(hiddenPaths: {'sub'})) if (b.shown) b.name], ['Rack 1', 'Rack 3', 'Peg <1>']);
    });

    test('all that are shown and solid are chosen; taps and the list are one choice', () async {
      final session = SendSession(design, () async => list());
      await until(() => session.bodies != null);
      expect([for (final ref in session.toSend.bodies) '$ref'], ['|one', 'a|peg', 'sub/c|peg']);
      SelectionEntityRef tap(String body, [String path = '']) => SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: body, occurrenceId: path);
      session
        ..tapped(tap('one'), const [])
        ..tapped(tap('two'), const [])
        ..tapped(tap('skin'), const [])
        ..tapped(tap('peg', 'sub/c'), const [])
        ..tapped(tap('peg'), const ['b']); // the component being edited is `b`
      expect([for (final ref in session.toSend.bodies) '$ref'], ['|two', 'a|peg', 'b|peg']);
      expect(session.lit(const ['b']), {tap('peg'), tap('peg', 'a'), tap('two')});
      session.chooseAll(true);
      expect(session.chosen, hasLength(5));
      session.dispose();
    });
  });

  test('looking for newer versions makes no models, and not at every turn', () async {
    slicer.dispose();
    slicer = controllerFor(server, folder, designPause: const Duration(minutes: 1));
    await slicer.start();
    server.design['|b'] = DesignBody('Plate', 'f1', boxStl(30, 20, 10));
    final design = OpenDesign.current = OpenDesign('design', sessionId: 'session');
    await slicer.addFromDesign(design, [BodyRef(const [], 'b')]);
    final models = server.models.length, asked = server.asked.length;
    await slicer.checkDesign();
    await slicer.checkDesign(unlessJustNow: true);
    expect((server.models.length, server.asked.length), (models, asked + 1));
    await slicer.checkDesign();
    expect(server.asked, hasLength(asked + 2));
  });

  test('a box drawn round bodies adds them, and takes none away', () async {
    final a = BodyRef(const ['x'], 'b'), b = BodyRef(const [], 'b'), skin = BodyRef(const [], 'skin');
    final session = SendSession(OpenDesign('design', sessionId: 'session'), () async => [
          (ref: a, name: 'A', shown: true, solid: true),
          (ref: b, name: 'B', shown: false, solid: true),
          (ref: skin, name: 'Skin', shown: true, solid: false),
        ]);
    await Future<void>.delayed(Duration.zero);
    expect(session.chosen, {a});
    session.boxed(const [
      SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b', occurrenceId: 'x'),
      SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b'),
      SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'skin'),
      SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'b', id: 1),
    ], const []);
    expect(session.chosen, {a, b});
    session.dispose();
  });

  test('a turned or mirrored STL is lit as it stands, not as its file has it', () async {
    final bytes = boxStl(30, 20, 10), data = ByteData.sublistView(bytes);
    // As a CAD program writes it: with facet normals.
    final corners = decodeStl(bytes);
    for (var t = 0; t < corners.triangleCount; t++) {
      for (var i = 0; i < 3; i++) {
        data.setFloat32(84 + t * 50 + i * 4, corners.normals[t * 9 + i], Endian.little);
      }
    }
    final file = File('${folder.path}/box.stl')..writeAsBytesSync(bytes);
    for (final pose in const [ModelPose(yUp: true), ModelPose(yUp: false, mirrored: true), ModelPose(yUp: true, mirrored: true)]) {
      await slicer.openFile(path: file.path, name: 'box.stl', extension: 'stl', pose: pose, unit: ModelUnit.millimetres, askUnit: (_) async => null);
      final drawn = slicer.parts.last.model.mesh, p = drawn.positions, n = drawn.normals;
      for (var i = 0; i < p.length; i += 9) {
        final a = [for (var k = 0; k < 3; k++) p[i + 3 + k] - p[i + k]], b = [for (var k = 0; k < 3; k++) p[i + 6 + k] - p[i + k]];
        final up = [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
        final size = math.sqrt(up[0] * up[0] + up[1] * up[1] + up[2] * up[2]);
        expect([n[i], n[i + 1], n[i + 2]], [for (final v in up) closeTo(v / size, 1e-4)]);
      }
    }
  });

  group('from the mesh viewer', () {
    // Not the same whichever way it is turned or mirrored.
    final points = Float32List.fromList([0, 0, 0, 30, 0, 0, 0, 20, 0, 0, 0, 0, 0, 20, 0, 0, 0, 10, 0, 0, 0, 0, 0, 10, 30, 0, 0, 30, 0, 0, 0, 0, 10, 0, 20, 0]);

    for (final axis in MeshUpAxis.values) {
      for (final mirror in [false, true]) {
        for (final extension in ['stl', 'obj']) {
          test('$extension, ${axis.name} up${mirror ? ', mirrored' : ''}: on the plate as it was shown', () async {
            final file = File('${folder.path}/shape.$extension');
            extension == 'stl'
                ? file.writeAsBytesSync(encodeSliceStl(points))
                : file.writeAsStringSync([
                    for (var i = 0; i < 36; i += 3) 'v ${points[i]} ${points[i + 1]} ${points[i + 2]}',
                    for (var i = 1; i < 13; i += 3) 'f $i ${i + 1} ${i + 2}',
                  ].join('\n'));
            final sent = ShownFile(file.path, 'shape.$extension', extension).incoming(axis, mirror) as IncomingFile;
            expect((sent.path, sent.unit), (file.path, null), reason: 'the file itself, and the slicer finds out its unit');
            await slicer.openFile(path: sent.path, name: sent.name, extension: sent.extension, unit: sent.unit, pose: sent.pose, askUnit: (_) async => null);

            final raw = switch (extension) { 'stl' => decodeStl(file.readAsBytesSync()), _ => decodeObj(file.readAsStringSync()) };
            final shown = applyMirror(applyUpAxis(raw, axis), mirror).positions;
            // The viewer has y up and the plate z: the same thing seen from the front.
            Set<String> corners(Iterable<List<double>> of) => {for (final p in of) p.map((v) => (v + 0.0).toStringAsFixed(3).replaceFirst('-0.000', '0.000')).join(' ')};
            final printed = stlCorners(slicer.parts.single.model.stl.readAsBytesSync());
            expect(
              corners([for (var i = 0; i < printed.length; i += 3) printed.sublist(i, i + 3)]),
              corners([for (var i = 0; i < shown.length; i += 3) [shown[i], -shown[i + 2], shown[i + 1]]]),
            );
            // Not inside out: the volume keeps its sign.
            double volume(List<double> p) {
              var sum = 0.0;
              for (var i = 0; i < p.length; i += 9) {
                vm.Vector3 at(int k) => vm.Vector3(p[i + k], p[i + k + 1], p[i + k + 2]);
                sum += at(0).dot(at(3).cross(at(6))) / 6;
              }
              return sum;
            }

            expect(volume(printed), closeTo(volume(points), 0.01));
          });
        }
      }
    }

    test('a STEP file goes as it is, for the server to make a finer model of', () {
      final sent = const ShownFile('/some/such.step', 'such.step', 'step').incoming(MeshUpAxis.y, true) as IncomingFile;
      expect((sent.path, sent.name, sent.extension, sent.unit), ('/some/such.step', 'such.step', 'step', null));
      expect((sent.pose!.mirrored, sent.pose!.yUp), (true, true));
    });
  });
}
