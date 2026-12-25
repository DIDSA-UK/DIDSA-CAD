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

/// Anything a user can do, in any order, while the server is slow, refuses and drops out. Once it is quiet, the screen shows what the server has.
void main() {
  for (var seed = 1; seed <= 40; seed++) {
    test('what is shown is what the server has, seed $seed', () {
      fakeAsync((time) {
        final random = math.Random(seed), server = FakeSketchHttp()..add();
        final log = <String>[];
        var trouble = true;
        server.before = (call) async {
          await Future<void>.delayed(Duration(milliseconds: random.nextInt(300)));
          if (!trouble) return null;
          switch (random.nextInt(12)) {
            case 0 when call == 'edit':
              return json({'detail': {'type': 'cannot_solve', 'blamed': <String>[]}}, 422);
            case 1:
              throw http.ClientException('gone');
            case 2:
              return http.Response('oops', 500);
          }
          return null;
        };
        final api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
        Sketch3DAnswer? opened;
        api.get('p', 's1').then((a) => opened = a);
        time.flushMicrotasks();
        var n = 0;
        final s = Sketch3DSession(api: api, partId: 'p', opened: opened!, newId: () => 'n${n++}');
        final blank = blankFit(400, 500);
        final view = FlatView(width: 400, height: 500, middle: blank.middle, mmPerPixel: blank.mmPerPixel);
        s.viewChanged(view);
        s.onFit = (to) => s.viewChanged(view.at(middle: to.middle, mmPerPixel: to.mmPerPixel));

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
