import 'dart:convert';

import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch3d/points_csv.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:flutter/foundation.dart' show ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import 'fake_sketch_http.dart';
import 'hand.dart' show near, piece, pieces, x;
import 'screen_hand.dart';

void main() {
  group('a file', () {
    void gives(String name, String text, List<List<double>> want) => test(name, () {
          final got = pointsFromCsv(utf8.encode(text)).points;
          expect(got, hasLength(want.length));
          for (final (i, p) in got.indexed) {
            expect(p, near(Vector3.array(want[i])));
          }
        });
    const two = [[0.0, 0.0, 0.0], [1.5, -20.0, 3000.0]];
    gives('commas, no heading', '0,0,0\n1.5,-20,3e3\n', two);
    gives('Windows line ends, a mark at the start, empty lines and remarks', '\uFEFFx,y,z\r\n# a remark\r\n0,0,0\r\n\r\n1.5, -20, 3000\r\n', two);
    gives('semicolons with decimal commas', '0;0;0\n1,5;-20;3000', two);
    gives('tabs', '0\t0\t0\n1.5\t-20\t3000', two);
    gives('spaces', '0 0 0\n 1.5   -20  3000', two);
    gives('named columns in another order, beside others', 'name,Z,"X",y\n"a, b",0,0,0\nc,3000,1.5,-20', two);
    gives('units in the heading', 'x (mm),y [cm],z_m\n0,0,0\n1.5,-2,3', two);
    gives('empty columns at the end', '0,0,0,,\n1.5,-20,3000,', two);

    void refuses(String name, String text, String why) =>
        test(name, () => expect(() => pointsFromCsv(utf8.encode(text)), throwsA(isA<PointsCsvException>().having((e) => e.message, 'why', contains(why)))));
    refuses('nothing', '\n# only this\n', 'no points');
    refuses('only a heading', 'x,y,z\n', 'no points');
    refuses('a word for a number, by its line in the file', 'x,y,z\n\n1,2,3\n1,two,3', 'Line 4: "two" is not a number');
    refuses('a number that is missing', '1,2,3\n1,2', 'Line 2: there is no Z');
    refuses('not a number', '1,2,NaN', 'is not a number');
    refuses('more columns without a heading', '1,0,0,0\n2,1,1,1', 'Add a first line');
    refuses('a heading without Y', 'x,z\n1,2', 'no column Y');
    refuses('an unknown unit', 'x (furlong),y,z\n1,2,3', 'furlong');
    refuses('too far', '1,2,30000000', 'further out');
    const six = 'x1,y1,z1,x2,y2,z2';
    test('a heading with two ends makes every row a line', () {
      final got = pointsFromCsv(utf8.encode('Z2 (m);x1;y1;z1;x2;y2;mark\n3;0;0;0;1,5;0;a\n0;1,5;0;3000;0;0;b'));
      expect(got.areLines, isTrue);
      expect(got.points, [near(Vector3(0, 0, 0)), near(Vector3(1.5, 0, 3000)), near(Vector3(1.5, 0, 3000)), near(Vector3(0, 0, 0))]);
      expect(got.joined(), [(0, 1), (2, 3)]);
    });
    refuses('a line without an end', '$six\n0,0,0,1,1,1\n0,0,0,5,5', 'Line 3: there is no Z2');
    refuses('a line of no length', '$six\n1,2,3,1,2,3', 'Line 2: it starts and ends at the same place');
    refuses('half a heading for lines', 'x1,y1,z1,x2,y2\n0,0,0,1,1', 'no column Z2');
    refuses('six columns without a heading', '0,0,0,1,1,1', 'x1, y1, z1, x2, y2, z2 for lines');
    refuses('too many lines', [six, ...List.filled(1001, '0,0,0,1,2,3')].join('\n'), 'more than 1,000 lines');
    refuses('too many', List.filled(1001, '1,2,3').join('\n'), 'more than 1,000');
    test('what is not text', () => expect(() => pointsFromCsv([0xFF, 0xFE, 0x31, 0x00]), throwsA(isA<PointsCsvException>())));
  });

  group('in the sketcher', () {
    late FakeSketchHttp server;
    var n = 0;
    setUpAll(findThereIsNoGpu);
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      server = FakeSketchHttp()..add();
    });
    Sketch3DState there() => server.sketches['s1']!.state;
    Set<String> lines(Sketch3DState s) => {for (final l in s.lines) piece(s.placeOf(l.a)!, s.placeOf(l.b)!)};

    Future<ScreenHand> open(WidgetTester tester, String? csv, {bool desktop = false}) async {
      final h = ScreenHand(tester);
      final api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
      await h.open(api, 'p1', await api.get('p1', 's1'), size: desktop ? deskSize : phoneSize, newId: () => 'n${n++}', csv: csv);
      return h;
    }

    testWidgets('joined points are lines, on the origin that is there, and one Undo takes them away', (tester) async {
      final h = await open(tester, '0,0,0\n0,2500,0\n6000,2500,0\n6000,0,0\n');
      await h.press('csv');
      expect(find.text('4 points'), findsOneWidget);
      expect(find.text('They reach over X 6000, Y 2500, Z 0 mm.'), findsOneWidget);
      await h.press('csv-add');
      await h.answered();
      final want = pieces([([0, 0, 0], [0, 2500, 0]), ([0, 2500, 0], [6000, 2500, 0]), ([6000, 2500, 0], [6000, 0, 0])]);
      expect(lines(there()), want);
      expect(there().points, hasLength(3), reason: 'the origin is one of them');
      expect(server.calls, ['edit'], reason: 'all at once');
      expect(h.drawing.isDrawing, isFalse);
      expect(h.drawing.selection, hasLength(3), reason: 'ready for Pull');
      await h.press('undo');
      await h.answered();
      expect(there().points, isEmpty);
      expect(there().lines, isEmpty);
      await h.press('redo');
      await h.answered();
      expect(lines(there()), want);
    });

    testWidgets('points only, with Z up in the file, from the ribbon', (tester) async {
      final h = await open(tester, 'x,y,z\n0,0,1000\n0,300,1000', desktop: true);
      await tester.tap(find.byKey(const ValueKey('ribbon-CSV')));
      await h.settle();
      await h.press('csv-join');
      await h.press('csv-z-up');
      expect(find.text('They reach over X 0, Y 0, Z 300 mm.'), findsOneWidget);
      await h.press('csv-add');
      await h.answered();
      expect(there().lines, isEmpty);
      expect([for (final p in there().points) p.at], [near(Vector3(0, 1000, 0)), near(Vector3(0, 1000, -300))]);
    });

    testWidgets('lines in any order: branches, a brace and a loose piece, each corner once', (tester) async {
      final h = await open(tester, 'x1,y1,z1,x2,y2,z2\n6000,2500,0,6000,0,0\n0,0,0,0,2500,0\n0,2500,0,6000,2500,0\n0,2500,0,6000,0,0\n6000,0,0,0,2500,0\n0,2500,0,0,2500,4000\n9000,0,0,9000,0,500');
      await h.press('csv');
      expect(find.text('7 lines'), findsOneWidget);
      expect(find.byKey(const ValueKey('sketch3d-csv-join')), findsNothing);
      await h.press('csv-add');
      await h.answered();
      expect(
          lines(there()),
          pieces([
            ([6000, 2500, 0], [6000, 0, 0]),
            ([0, 0, 0], [0, 2500, 0]),
            ([0, 2500, 0], [6000, 2500, 0]),
            ([0, 2500, 0], [6000, 0, 0]),
            ([0, 2500, 0], [0, 2500, 4000]),
            ([9000, 0, 0], [9000, 0, 500]),
          ]));
      expect(there().lines, hasLength(6), reason: 'the one that was there twice is there once');
      expect(there().points, hasLength(6));
      await h.press('undo');
      await h.answered();
      expect(there().points, isEmpty);
    });

    testWidgets('a second time adds nothing; a closed outline closes on its first point', (tester) async {
      final h = await open(tester, '10,0,0\n90,0,0\n90,50,0\n10,0,0');
      for (var i = 0; i < 2; i++) {
        await h.press('csv');
        await h.press('csv-add');
        await h.answered();
        expect(there().points, hasLength(3));
        expect(there().lines, hasLength(3));
      }
      expect(server.calls, ['edit']);
      expect(h.says, contains('there already'));
    });

    testWidgets('in the middle of a run: the run ends and stays', (tester) async {
      final h = await open(tester, '0,100,0\n0,200,0');
      await h.towards(x);
      await h.type('600');
      await h.press('line');
      await h.press('csv');
      await h.press('csv-add');
      await h.answered();
      expect(lines(there()), pieces([([0, 0, 0], [600, 0, 0]), ([0, 100, 0], [0, 200, 0])]));
    });

    testWidgets('a file that is wrong says why and adds nothing; none picked does nothing', (tester) async {
      var h = await open(tester, '1,2,3\n1,b,3');
      await h.press('csv');
      expect(find.text('Line 2: "b" is not a number.'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await h.settle();
      expect(h.drawing.state.points, isEmpty);
      h = await open(tester, null);
      await h.press('csv');
      expect(find.byKey(const ValueKey('sketch3d-csv-add')), findsNothing);
      expect(server.calls, isEmpty);
    });
  });
}
