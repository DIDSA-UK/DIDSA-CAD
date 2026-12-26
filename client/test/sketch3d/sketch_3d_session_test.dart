import 'dart:convert';
import 'dart:math' as math;

import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_session.dart';
import 'package:didsa_cad_client/sketch3d/view_fit.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'fake_sketch_http.dart';
import 'fake_sketch_server.dart';

/// The sketch `s1`, open on a phone.
Sketch3DSession _open(FakeAsync time, FakeSketchHttp server, {bool onPart = false}) {
  final api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
  Sketch3DAnswer? opened;
  api.get('p', 's1').then((a) => opened = a);
  time.flushMicrotasks();
  var n = 0;
  final s = Sketch3DSession(api: api, partId: 'p', opened: opened!, onPart: onPart, newId: () => 'n${n++}');
  final blank = blankFit(400, 500);
  final view = FlatView(width: 400, height: 500, middle: blank.middle, mmPerPixel: blank.mmPerPixel);
  s.viewChanged(view);
  s.onFit = (to) => s.viewChanged(view.at(middle: to.middle, mmPerPixel: to.mmPerPixel));
  return s;
}

/// A line of [length] along an axis.
void _line(Sketch3DSession s, int axis, int length) {
  s.set((d) => d.setLock(axis));
  s.fingerDown();
  s.swiped(40, -60);
  for (final k in '$length'.split('')) {
    s.key(k);
  }
  s.tap();
}

/// Anything a user can do, in any order, while the server is slow, refuses and drops out. Once it is quiet, the screen shows what the server has.
void main() {
  group('when the server has trouble', () {
    late FakeSketchHttp server;
    setUp(() => server = FakeSketchHttp()..add());

    void run(void Function(FakeAsync time, Sketch3DSession s) body, {bool onPart = false}) => fakeAsync((time) {
          final s = _open(time, server, onPart: onPart);
          body(time, s);
          s.dispose();
          time.flushTimers();
        });

    /// [answer] after a second, for each [call].
    void slow(Map<String, http.Response?> answers) => server.before = (call) async {
          await Future<void>.delayed(const Duration(seconds: 1));
          return answers[call];
        };
    const wait = Duration(seconds: 20);

    test('Cancel that fails does not show lines nobody will send', () {
      run((time, s) {
        slow({'state': http.Response('', 503)});
        _line(s, 1, 750);
        _line(s, 0, 900);
        _line(s, 2, 500);
        expect(s.drawing.state.lines, hasLength(3));
        bool? done;
        s.cancel().then((d) => done = d);
        time.elapse(wait);
        expect(done, isFalse);
        expect(s.drawing.state.lines, hasLength(1));
        server.before = null;
        s.save().then((d) => done = d);
        time.elapse(wait);
        expect(done, isTrue);
        expect(server.sketches['s1']!.state.lines, hasLength(1));
      });
    });

    test('Cancel that fails still hears what became of the line on its way', () {
      run((time, s) {
        slow({'edit': json({'detail': {'type': 'invalid_step', 'reason': 'line_over_line', 'index': 1}}, 422), 'state': http.Response('', 503)});
        _line(s, 1, 750);
        _line(s, 0, 900);
        s.cancel();
        time.elapse(wait);
        expect(s.drawing.state.lines, isEmpty, reason: 'the server refused it');
        expect(s.drawing.waiting, 0);
      });
    });

    test('a server that keeps failing on the sketch as it is here: its own is taken over, and drawing goes on', () {
      run((time, s) {
        _line(s, 1, 750);
        _line(s, 0, 900);
        time.elapse(wait);
        server.before = (call) async => call == 'state' ? http.Response('', 500) : null;
        s.undo();
        time.elapse(wait);
        _line(s, 2, 500);
        time.elapse(wait);
        expect(s.isInStep, isTrue);
        expect(s.drawing.state.lines, hasLength(2));
        _line(s, 2, 500);
        time.elapse(wait);
        expect(server.sketches['s1']!.state.lines, hasLength(3));
      });
    });

    test('an undo that does not arrive holds, also for the line drawn after it', () {
      for (final trouble in [http.Response('', 502), json({'detail': 'no'}, 422)]) {
        server.sketches['s1'] = FakeSketchServer();
        server.before = null;
        run((time, s) {
          _line(s, 1, 750);
          _line(s, 0, 900);
          time.elapse(wait);
          slow({'state': trouble, 'get': http.Response('', 502)});
          s.undo();
          _line(s, 2, 500);
          time.elapse(wait);
          expect(s.drawing.state.lines, hasLength(1));
          expect(s.isInStep, isFalse);
          server.before = null;
          _line(s, 2, 500);
          time.elapse(wait);
          expect(server.sketches['s1']!.state.lines, hasLength(2));
          expect(s.drawing.state.lines, hasLength(2));
          expect(s.isInStep, isTrue);
        });
      }
    });

    test('a second undo before the first is answered is not lost', () {
      run((time, s) {
        for (final (axis, length) in [(1, 750), (0, 900), (2, 500)]) {
          _line(s, axis, length);
        }
        time.elapse(wait);
        expect(s.drawing.state.lines, hasLength(3));
        slow({});
        s.undo();
        time.elapse(const Duration(milliseconds: 300));
        s.undo();
        time.elapse(const Duration(milliseconds: 900));
        expect(s.drawing.state.lines, hasLength(1), reason: 'the answer to the first');
        time.elapse(wait);
        expect(s.drawing.state.lines, hasLength(1));
        expect(server.sketches['s1']!.state.lines, hasLength(1));
        s.redo();
        s.redo();
        time.elapse(wait);
        expect(server.sketches['s1']!.state.lines, hasLength(3));
      });
    });

    test('a hiccup during an undo leaves the history', () {
      run((time, s) {
        _line(s, 1, 750);
        _line(s, 0, 900);
        time.elapse(wait);
        server.before = (call) async => call == 'state' ? http.Response('', 502) : null;
        s.undo();
        time.elapse(wait);
        expect(s.drawing.state.lines, hasLength(1));
        expect((s.canUndo, s.canRedo), (true, true));
        server.before = null;
        s.redo();
        time.elapse(wait);
        expect(server.sketches['s1']!.state.lines, hasLength(2));
      });
    });

    test('Cancel still has something to lose when the history is gone', () {
      run((time, s) {
        expect(s.isChanged, isFalse);
        _line(s, 1, 750);
        _line(s, 0, 900);
        time.elapse(wait);
        server.before = (call) async => call == 'state' ? json({'detail': 'no'}, 422) : null;
        s.undo();
        time.elapse(wait);
        expect(s.drawing.state.lines, hasLength(2));
        expect(s.canUndo, isFalse);
        expect(s.isChanged, isTrue);
      });
    });

    test('a deletion undone before it is answered is not done again from a guess', () {
      run((time, s) {
        _line(s, 1, 750);
        time.elapse(wait);
        slow({});
        s.mode = Sketch3DMode.select;
        s.drawing.selection = {s.drawing.state.lines.single.id};
        s.deleteSelection();
        s.undo();
        expect(s.canRedo, isFalse);
        time.elapse(wait);
        expect(server.sketches['s1']!.state.lines, hasLength(1));
      });
    });

    test('on a part, the view stays on it while nothing is drawn', () {
      run(onPart: true, (time, s) {
        var sketch = 0, part = 0;
        s
          ..onFit = ((_) => sketch++)
          ..onFitPart = () => part++;
        s
          ..tap()
          ..key('1')
          ..key('<')
          ..fitAll();
        expect((sketch, part), (0, 1));
        _line(s, 1, 7500);
        time.elapse(wait);
        expect(sketch, greaterThan(0));
        s.fitAll();
        expect(part, 1);
        s.undo();
        time.elapse(wait);
        expect(s.drawing.state.lines, isEmpty);
        expect(part, 2, reason: 'the view was on the line that is gone');
        s.tap();
        expect(part, 2);
      });
    });
  });

  for (var seed = 1; seed <= 40; seed++) {
    test('what is shown is what the server has, seed $seed', () {
      fakeAsync((time) {
        final random = math.Random(seed), server = FakeSketchHttp()..add();
        final s = _open(time, server);
        final log = <String>[];
        var trouble = true;
        server.before = (call) async {
          await Future<void>.delayed(Duration(milliseconds: random.nextInt(300)));
          if (!trouble) return null;
          switch (random.nextInt(12)) {
            case 0 when call == 'edit':
              return json({'detail': {'type': 'cannot_solve', 'blamed': <String>[]}}, 422);
            case 0 when call == 'state':
              return json({'detail': 'no'}, 422);
            case 1:
              throw http.ClientException('gone');
            case 2:
              return http.Response('oops', 500);
          }
          return null;
        };
        void act() {
          final what = random.nextInt(14);
          log.add('$what');
          switch (what) {
            case < 5:
              s.fingerDown();
              s.swiped(random.nextDouble() * 200 - 100, random.nextDouble() * 200 - 100);
              if (random.nextBool()) {
                for (final k in '${100 + random.nextInt(900)}'.split('')) {
                  s.key(k);
                }
              }
              s.tap();
            case 5:
              s.finishRun();
            case 6:
              s.walk();
            case 7:
              s.startHere();
            case 8 || 9:
              s.undo();
            case 10 || 11:
              s.redo();
            case 12:
              s.togglePlane();
            case 13:
              s.mode = Sketch3DMode.select;
              s.tap();
              if (s.drawing.selection.isNotEmpty) s.deleteSelection();
              s.mode = Sketch3DMode.draw;
          }
          s.look;
        }

        for (var round = 0; round < 6; round++) {
          for (var i = 0; i < 12; i++) {
            act();
            time.elapse(Duration(milliseconds: random.nextInt(200)));
          }
          time.elapse(const Duration(seconds: 30));
          expect(s.isSettled, isTrue, reason: log.join(' '));
          if (s.isInStep) {
            expect(jsonEncode(s.drawing.state), jsonEncode(server.sketches['s1']!.state), reason: log.join(' '));
          }
          expect(s.drawing.waiting, 0);
        }
        trouble = false;
        act();
        bool? saved;
        s.save().then((v) => saved = v);
        time.elapse(const Duration(seconds: 30));
        if (saved != true) {
          s.save().then((v) => saved = v);
          time.elapse(const Duration(seconds: 30));
        }
        expect(saved, isTrue);
        expect(jsonEncode(s.drawing.state), jsonEncode(server.sketches['s1']!.state));
        bool? back;
        s.cancel().then((v) => back = v);
        time.elapse(const Duration(seconds: 30));
        expect(back, isTrue);
        expect(server.sketches['s1']!.state.points, isEmpty);
        s.dispose();
      });
    });
  }
}
