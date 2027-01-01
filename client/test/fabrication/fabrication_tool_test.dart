import 'dart:async';

import 'package:didsa_cad_client/api/fabrication_api.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart' show ApiException;
import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/fabrication/fabrication_tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../sketch3d/fake_sketch_http.dart' show json;
import 'fake_fabrications.dart';

final SectionChoice _tube = FabricationAnswer(recorded['one'] as Map<String, dynamic>).state.sections.single.choice;
final SectionChoice _other = SectionChoice(SteelSection({..._tube.section.json, 'name': 'another'}), _tube.material);
FrameLine _line(String id) => FrameLine.ofSketch(sketchFeatureId: 'sk', lineId: id);

/// The tool on a fake server, with what it told `PartScreen`.
class _Bench {
  _Bench() {
    tool = FabricationTool(
      api: FabricationApi(httpClient: MockClient((r) async {
        if (r.method == 'POST') places.add(r.url.queryParameters['insert_before']);
        return (await server.handle(r))!;
      })),
      firstLeft: (_, ids) async => ids.where((id) => id != 'gone').firstOrNull,
      onMade: made.add,
      onTaken: () async => drawn++,
      findMade: (_, ids) async {
        for (final id in server.frames.keys) {
          final frame = FabricationAnswer(server.feature(id));
          if (frame.state.sources.any((s) => ids.contains(s.id))) return frame;
        }
        return null;
      },
      delete: (_, id) async {
        if (noDelete) throw ApiException('Could not reach the server');
        if (!agreed) return false;
        server.frames.remove(id);
        deleted.add(id);
        return true;
      },
      newId: () => 'src-${++_ids}',
    );
    addTearDown(tool.dispose);
  }

  final FakeFabrications server = FakeFabrications();
  final List<String> made = [], deleted = [];

  /// Before which feature each frame was made.
  final List<String?> places = [];
  bool noDelete = false, agreed = true;
  int drawn = 0, _ids = 0;
  late final FabricationTool tool;

  void tap(String line) {
    final s = tool.state, l = _line(line);
    tool.change(LinesTaken(s.sources).takes(l) ? s.withoutLine(l) : s.withLines([l], _tube, tool.newId));
  }

  /// The lines of the frame on the server.
  List<String?> get stored => [for (final s in FabricationState(server.frames.values.single).sources) s.line!.sketch3DLineId];
  List<String?> get wanted => [for (final s in tool.state.sources) s.line!.sketch3DLineId];
}

void main() {
  late _Bench b;
  setUp(() => b = _Bench());

  test('the first line makes the feature, the next ones change it', () async {
    b.tool.open('p', _tube);
    expect(b.server.calls, isEmpty);
    b.tap('a');
    await b.tool.settled();
    b.tap('b');
    await b.tool.settled();
    b.tap('a');
    await b.tool.settled();
    expect(b.server.calls, ['create 1', 'state 2', 'state 1']);
    expect(b.stored, ['b']);
    expect(b.made, ['frame-1']);
    expect(b.drawn, 3);
    expect(b.tool.answer!.members, hasLength(1));
    expect(await b.tool.finish(), isTrue);
    expect(b.server.calls, hasLength(3), reason: 'it was all there already');
  });

  test('taps while the server is slow go in one change, and the newest wins', () async {
    final gate = Completer<void>();
    b.server.before = (_) async {
      await gate.future;
      return null;
    };
    b.tool.open('p', _tube);
    for (final line in ['a', 'b', 'c', 'b', 'd']) {
      b.tap(line);
    }
    expect(b.wanted, ['a', 'c', 'd'], reason: 'at once');
    gate.complete();
    await b.tool.settled();
    expect(b.server.calls, ['create 1', 'state 3']);
    expect(b.stored, ['a', 'c', 'd']);
    expect(b.wanted, ['a', 'c', 'd']);
  });

  test('Done during a call waits for what was tapped last', () async {
    b.server.before = (_) => Future<http.Response?>.delayed(const Duration(milliseconds: 5));
    b.tool.open('p', _tube);
    b.tap('a');
    b.tap('b');
    expect(await b.tool.finish(), isTrue);
    expect(b.stored, ['a', 'b']);
  });

  test('Undo and Redo, also of the only member', () async {
    b.tool.open('p', _tube);
    b.tap('a');
    await b.tool.settled();
    b.tap('a');
    await b.tool.settled();
    expect(b.tool.state.isEmpty, isTrue);
    expect(b.server.frames, hasLength(1), reason: 'an empty frame is a frame');
    b.tool.undo();
    await b.tool.settled();
    expect(b.stored, ['a']);
    b.tool.undo();
    await b.tool.settled();
    expect(b.stored, isEmpty);
    expect(b.tool.canUndo, isFalse);
    b.tool.redo();
    await b.tool.settled();
    expect(b.stored, ['a']);
    b.tap('b');
    expect(b.tool.canRedo, isFalse);
    await b.tool.settled();
    expect(b.server.calls, everyElement(isNot(contains('DELETE'))));
  });

  test('Undo before the first answer makes nothing that stays', () async {
    b.tool.open('p', _tube);
    b.tap('a');
    b.tool.undo();
    await b.tool.settled();
    expect(b.stored, isEmpty);
    expect(await b.tool.finish(), isTrue);
    expect(b.server.frames, isEmpty);
  });

  test('Done with an empty frame takes the feature away; with none it does nothing', () async {
    b.tool.open('p', _tube);
    b.tap('a');
    b.tap('a');
    expect(await b.tool.finish(), isTrue);
    expect(b.server.frames, isEmpty);
    b.tool.open('p', _tube);
    expect(await b.tool.finish(), isTrue);
  });

  group('Cancel', () {
    test('of a new frame deletes it, also while a call is on its way', () async {
      b.server.before = (_) => Future<http.Response?>.delayed(const Duration(milliseconds: 5));
      b.tool.open('p', _tube);
      b.tap('a');
      b.tap('b');
      expect(await b.tool.cancel(), isTrue);
      expect(b.server.calls, ['create 1']);
      expect(b.server.frames, isEmpty);
    });

    test('of an edit puts back what was there', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      await b.tool.finish();
      final before = FabricationAnswer(b.server.feature('frame-1'));
      b.tool.open('p', _tube, edit: before);
      expect(b.tool.editing, isTrue);
      b.tap('a');
      b.tap('b');
      expect(await b.tool.cancel(), isTrue);
      expect(FabricationState(b.server.frames['frame-1']!), before.state);
      b.server.calls.clear();
      b.tool.open('p', _tube, edit: before);
      expect(await b.tool.cancel(), isTrue);
      expect(b.server.calls, isEmpty, reason: 'nothing changed');
    });

    test('stays open when the server cannot be reached', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      b.noDelete = true;
      expect(await b.tool.cancel(), isFalse);
      expect(b.tool.error, contains('reach'));
      expect(b.tool.closing, isFalse);
      b.noDelete = false;
      expect(await b.tool.cancel(), isTrue);
      expect(b.deleted, ['frame-1']);
    });
  });

  group('members and joints', () {
    MemberChoice first(FabricationState s) => s.choiceOf(_line('a').memberId);
    void turn(double by, {Object? step}) {
      final s = b.tool.state;
      b.tool.change(s.withMembers([_line('a').memberId], (_, was) => was.withTurn(was.turn + by)), step: step);
    }

    test('taps on one button are one step back; another one, or none, begins the next', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      for (var i = 0; i < 3; i++) {
        turn(5, step: 'turn');
      }
      turn(90);
      await b.tool.settled();
      expect(first(FabricationState(b.server.frames.values.single)).turn, 105);
      b.tool.undo();
      expect(first(b.tool.state).turn, 15);
      b.tool.undo();
      expect(first(b.tool.state).turn, 0);
      b.tool.redo();
      turn(5, step: 'turn');
      b.tool.undo();
      expect(first(b.tool.state).turn, 15, reason: 'Undo and Redo end a step');
      await b.tool.settled();
      expect(first(FabricationState(b.server.frames.values.single)).turn, 15);
    });

    test('a refused change of a member goes back, and stays out of Undo; a line tapped after it stays', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      final gate = Completer<void>();
      b.server.before = (call) async {
        if (!call.startsWith('state')) return null;
        b.server.before = null;
        await gate.future;
        return json({'detail': {'type': 'fabrication_failed'}}, 422);
      };
      turn(90);
      await Future<void>.delayed(Duration.zero);
      b.tap('c');
      gate.complete();
      await b.tool.settled();
      expect(b.stored, ['a', 'c']);
      expect(first(b.tool.state).turn, 0);
      expect(b.tool.error, isNotNull);
      b.tool.undo();
      expect(b.wanted, ['a']);
      expect(first(b.tool.state).turn, 0);
      b.tool.undo();
      expect(b.wanted, isEmpty, reason: 'the refused change is no step');
      await b.tool.settled();
    });

    test('what is typed after a refused number is a step of its own', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      turn(90);
      await b.tool.settled();
      b.server.before = (call) async {
        if (!call.startsWith('state')) return null;
        b.server.before = null;
        return json({'detail': {'type': 'fabrication_failed'}}, 422);
      };
      turn(1, step: 'turn');
      expect(b.tool.unsent, isTrue);
      await b.tool.settled();
      expect(b.tool.unsent, isFalse);
      turn(5, step: 'turn');
      b.tool.undo();
      expect(first(b.tool.state).turn, 90);
      await b.tool.settled();
    });

    test('the open card goes with its member', () async {
      b.tool.open('p', _tube);
      for (final l in ['a', 'b', 'c']) {
        b.tap(l);
      }
      await b.tool.settled();
      final ids = [_line('a').memberId, _line('b').memberId];
      b.tool.setFocus(MemberFocus({ids[0], ids[1]}));
      b.tap('a');
      await b.tool.settled();
      expect((b.tool.focus! as MemberFocus).ids, {ids[1]});
      b.tap('b');
      await b.tool.settled();
      expect(b.tool.focus, isNull);
    });

    test('the card of a joint follows it when an end is gone, and goes when the joint does', () async {
      String end(String line, String side) => '${_line(line).memberId}:$side';
      b.server.corners = [
        {'ends': [end('a', 'b'), end('b', 'a'), end('c', 'a')], 'at': [0, 0, 0], 'kind': 'mitre', 'order': null},
      ];
      b.tool.open('p', _tube);
      for (final l in ['a', 'b', 'c']) {
        b.tap(l);
      }
      await b.tool.settled();
      b.tool.setFocus(JointFocus(b.tool.answer!.joints.single.ends));
      b.tap('c');
      await b.tool.settled();
      expect((b.tool.focus! as JointFocus).ends, [end('a', 'b'), end('b', 'a')]);
      expect(b.tool.focusedJoint, isNotNull);
      b.tap('b');
      await b.tool.settled();
      expect(b.tool.focus, isNull);
    });
  });

  group('when it goes wrong', () {
    /// Answers the first call that sends a second line with [detail], once [gate] opens.
    Completer<void> refuseTheSecond(Map<String, dynamic> detail) {
      final gate = Completer<void>();
      b.server.before = (call) async {
        if (call != 'state 2') return null;
        b.server.before = null;
        await gate.future;
        return json({'detail': detail}, 422);
      };
      return gate;
    }

    test('a refusal takes nothing that was tapped after it', () async {
      for (final detail in [
        {'type': 'not_a_straight_line', 'source_id': 'src-2'},
        {'type': 'fabrication_failed'},
      ]) {
        for (final outAgain in [true, false]) {
          b = _Bench()..tool.open('p', _tube);
          b.tap('a');
          await b.tool.settled();
          final gate = refuseTheSecond(detail);
          b.tap('bad');
          await Future<void>.delayed(Duration.zero);
          if (outAgain) b.tap('bad');
          b.tap('c');
          b.tap('d');
          gate.complete();
          await b.tool.settled();
          expect(b.stored, ['a', 'c', 'd'], reason: '$detail $outAgain');
          expect(b.wanted, ['a', 'c', 'd']);
        }
      }
    });

    test('a whole sketch that is refused leaves the lines it took over', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      b.server.before = (_) async => json({'detail': {'type': 'fabrication_failed'}}, 422);
      b.tool.change(b.tool.state.withWholeSketch((featureId: 'sk', sketchId: null), _tube, b.tool.newId));
      await b.tool.settled();
      expect(b.wanted, ['a']);
    });

    test('a whole sketch that is refused takes nothing tapped after it, and Undo and Redo do not empty the frame', () async {
      for (final undoIt in [true, false]) {
        b = _Bench()..tool.open('p', _tube);
        b.tap('a');
        await b.tool.settled();
        final gate = Completer<void>();
        b.server.before = (_) async {
          b.server.before = null;
          await gate.future;
          return json({'detail': {'type': 'fabrication_failed'}}, 422);
        };
        b.tool.change(b.tool.state.withWholeSketch((featureId: 'sk', sketchId: null), _tube, b.tool.newId));
        await Future<void>.delayed(Duration.zero);
        if (undoIt) {
          b.tool.undo();
        } else {
          b.tool.change(b.tool.state.withLines([const FrameLine.ofSketch(sketchFeatureId: 'other', lineId: 'c')], _other, b.tool.newId));
        }
        gate.complete();
        await b.tool.settled();
        expect(b.stored, undoIt ? ['a'] : ['a', 'c']);
        expect(b.wanted, b.stored);
        expect(b.tool.canRedo, isFalse);
        if (undoIt) continue;
        expect(b.tool.state.sectionByKey(b.tool.state.sources.last.section)!.choice, _other);
        b.tool.undo();
        expect(b.wanted, ['a']);
      }
    });

    test('Done stays open when the last tap is refused; pressed again it goes', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      final gate = refuseTheSecond({'type': 'not_a_straight_line', 'source_id': 'src-2'});
      b.tap('bad');
      final done = b.tool.finish();
      gate.complete();
      expect(await done, isFalse);
      expect(b.tool.error, contains('straight'));
      expect(await b.tool.finish(), isTrue);
      expect(b.stored, ['a']);
    });

    test('Done with nothing left takes away a frame whose making was never answered', () async {
      b.tool.open('p', _tube);
      b.server.after = (_) async => throw http.ClientException('gone');
      b.tap('a');
      await b.tool.settled();
      b.server.after = null;
      b.tool.undo();
      expect(await b.tool.finish(), isTrue);
      expect(b.server.frames, isEmpty);
    });

    test('Done with an empty frame stays open when the user will not lose what is built on it', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      b.tap('a');
      b.agreed = false;
      expect(await b.tool.finish(), isFalse);
      expect(b.tool.active && !b.tool.closing, isTrue);
      expect(b.server.frames, hasLength(1));
    });

    test('a refused line goes out again, with the reason, and out of Undo', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      b.server.before = (_) async => json({'detail': {'type': 'not_a_straight_line', 'source_id': 'src-2'}}, 422);
      b.tap('b');
      await b.tool.settled();
      expect(b.wanted, ['a']);
      expect(b.tool.error, contains('straight'));
      expect(b.tool.canRetry, isFalse);
      b.server.before = null;
      b.tool.undo();
      await b.tool.settled();
      expect(b.stored, isEmpty, reason: 'one step: the first line');
    });

    test('a refusal that names no line goes back to what the server has', () async {
      b.tool.open('p', _tube);
      b.tap('a');
      await b.tool.settled();
      b.server.before = (_) async => json({'detail': {'type': 'fabrication_failed'}}, 422);
      b.tap('b');
      await b.tool.settled();
      expect(b.wanted, ['a']);
      expect(b.tool.working, isFalse);
    });

    test('without an answer the taps stay, and Try again sends them', () async {
      b.tool.open('p', _tube);
      b.server.before = (_) async => throw http.ClientException('gone');
      b.tap('a');
      await b.tool.settled();
      expect(b.tool.canRetry, isTrue);
      expect(b.wanted, ['a']);
      expect(await b.tool.finish(), isFalse);
      b.server.before = null;
      b.tool.retry();
      await b.tool.settled();
      expect(b.stored, ['a']);
      expect(b.tool.error, isNull);
    });

    group('a frame that another device deleted while it is open here', () {
      setUp(() async {
        b.tool.open('p', _tube);
        b.tap('a');
        await b.tool.finish();
        final was = FabricationAnswer(b.server.feature('frame-1'));
        b.tool.open('p', _tube, edit: was, after: ['gone', 'fillet', 'hole']);
        b.server.frames.clear();
      });

      test('is made again by the next change', () async {
        b.tap('b');
        await b.tool.settled();
        expect(b.tool.error, isNull);
        expect(b.server.frames.keys, [isNot('frame-1')]);
        expect(b.stored, ['a', 'b']);
        expect(b.places, [null, 'fillet'], reason: 'where it was');
        expect(b.made.last, b.tool.featureId);
        expect(await b.tool.finish(), isTrue);
      });

      test('stays away after Cancel', () async {
        b.server.before = (_) async => http.Response('{"detail": "down"}', 500);
        b.tap('b');
        await b.tool.settled();
        b.server.before = null;
        expect(await b.tool.cancel(), isTrue);
        expect(b.server.frames, isEmpty);
      });

      test('is put back by Cancel when making it again was done but not answered', () async {
        b.server.after = (call) async => call.startsWith('create') ? throw http.ClientException('gone') : null;
        b.tap('b');
        await b.tool.settled();
        b.server.after = null;
        expect(await b.tool.cancel(), isTrue);
        expect(b.stored, ['a']);
      });

      test('is made again without the line that is gone with it', () async {
        b.server.before = (call) async => call == 'create 2' ? json({'detail': {'type': 'line_missing', 'source_id': 'src-1'}}, 422) : null;
        b.tap('b');
        await b.tool.settled();
        expect(b.stored, ['b']);
        expect(b.tool.error, isNotNull);
      });

      test('is not asked for again for ever when it was made just now, and its sketch is gone too', () async {
        b.tool.open('p', _tube);
        b.tool.change(b.tool.state.withWholeSketch((featureId: 'sk', sketchId: null), _tube, b.tool.newId));
        await b.tool.settled();
        b.server.frames.clear();
        final whole = b.tool.state.sources.single.id;
        var asked = 0;
        b.server.before = (call) async {
          if (!call.startsWith('create')) return null;
          if (++asked > 9) throw http.ClientException('this would go on for ever');
          return json({'detail': {'type': 'line_missing', 'source_id': whole}}, 422);
        };
        b.tool.change(b.tool.state.withGap(2));
        await b.tool.settled();
        expect(asked, 1);
        expect(b.tool.state.isEmpty, isTrue);
        expect(await b.tool.finish(), isTrue);
      });

      test('stays open when it is refused altogether', () async {
        var asked = 0;
        b.server.before = (call) async {
          if (!call.startsWith('create')) return null;
          if (++asked > 9) throw http.ClientException('this would go on for ever');
          return json({'detail': {'type': 'fabrication_failed'}}, 422);
        };
        b.tap('b');
        await b.tool.settled();
        expect((asked, b.tool.canRetry), (2, true));
        expect(b.wanted, ['a']);
        expect(await b.tool.finish(), isFalse);
        expect(await b.tool.cancel(), isTrue);
        expect(b.server.frames, isEmpty);
      });
    });

    test('a frame that was made but never answered is not made twice', () async {
      b.tool.open('p', _tube);
      b.server.after = (_) async => throw http.ClientException('gone');
      b.tap('a');
      await b.tool.settled();
      b.server.after = null;
      b.tap('b');
      await b.tool.settled();
      expect(b.server.frames, hasLength(1));
      expect(b.stored, ['a', 'b']);
      expect(b.server.calls, ['create 1', 'state 2']);
    });

    test('undone after a call without an answer: unsaved until the server has it right', () async {
      b.tool.open('p', _tube);
      b.server.after = (_) async => throw http.ClientException('gone');
      b.tap('a');
      await b.tool.settled();
      b.tool.undo();
      await b.tool.settled();
      expect(b.server.frames, hasLength(1));
      expect(b.tool.unsent, isTrue);
      b.server.after = null;
      b.tool.redo();
      await b.tool.settled();
      expect(b.tool.unsent, isFalse);

      b.server.after = (_) async => throw http.ClientException('gone');
      b.tap('b');
      await b.tool.settled();
      expect(b.stored, ['a', 'b']);
      b.server.after = null;
      b.tool.undo();
      await b.tool.settled();
      expect(b.stored, ['a']);
      expect(b.tool.unsent, isFalse);
    });

    test('nor left behind by Cancel', () async {
      b.tool.open('p', _tube);
      b.server.after = (_) async => throw http.ClientException('gone');
      b.tap('a');
      await b.tool.settled();
      expect(await b.tool.cancel(), isTrue);
      expect(b.server.frames, isEmpty);
    });
  });
}
