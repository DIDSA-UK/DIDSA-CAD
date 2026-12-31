import 'dart:async';

import 'package:didsa_cad_client/api/fabrication_api.dart';
import 'package:didsa_cad_client/fabrication/cut_list.dart';
import 'package:didsa_cad_client/fabrication/cut_list_panel.dart';
import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../sketch3d/fake_sketch_http.dart' show json;
import 'fake_fabrications.dart';

Finder _key(String key) => find.byKey(ValueKey(key));

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  CutList recordedList([String name = 'cut_list']) => CutList.fromJson(realFrames[name] as Map<String, dynamic>);

  test('what a real server answers for a table', () {
    final list = recordedList();
    expect([for (final i in list.items) (i.number, i.quantity, i.lengthMm)], [(1, 2, 1150), (2, 4, 725), (3, 2, 550)]);
    expect(list.items.first.endsWords, 'both ends square');
    expect(list.pieceCount, 8);
    expect(list.massKg, isNotNull);
    expect(list.itemOf('${list.items[1].bodyIds.first}#0')?.number, 2, reason: 'cut through by a later feature');
    expect(recordedList('cut_list_short').tooLong.single.item, 1);
  });

  test('ends in words', () {
    String words(String cut, double angle) => CutItem.endWords((cut: cut, angleDeg: angle));
    expect([words('square', 0), words('mitre', 45), words('mitre', 22.5), words('cope', 0), words('compound', 12)],
        ['square', '45° mitre', '22.5° mitre', 'cope', '12°, several cuts']);
  });

  test('lengths as they are typed', () {
    expect(BuyingSettings.readLengths('6100, 7500'), [6100, 7500]);
    expect(BuyingSettings.readLengths('7500 6100;6100'), [6100, 7500]);
    expect(BuyingSettings.readLengths('6100,7500'), [6100, 7500]);
    expect(BuyingSettings.readLengths('6000,5'), [6000.5]);
    expect(BuyingSettings.readLengths(''), isEmpty);
    expect(BuyingSettings.readLengths('6 m'), isNull);
    expect(BuyingSettings.readLengths('-5'), isNull);
  });

  test('kept in the app, and a damaged note of it does no harm', () async {
    await const BuyingSettings(kerfMm: 2.5).withLengths('IPE 100', [6100, 12100]).save();
    final back = await BuyingSettings.load();
    expect(back.toJson(), {'stock_mm': 6000.0, 'by_section': {'IPE 100': [6100.0, 12100.0]}, 'kerf_mm': 2.5, 'trim_mm': 0.0});
    expect(back.withLengths('IPE 100', []).bySection, isEmpty);
    SharedPreferences.setMockInitialValues({BuyingSettings.key: '{"stock_mm": "x"'});
    expect((await BuyingSettings.load()).stockMm, 6000);
  });

  test('pieces lie along the bar with a saw cut between them', () {
    const bar = CutBar(
        of: (section: 's', standard: '', material: ''), stockMm: 100, quantity: 1, pieces: [(item: 1, lengthMm: 20), (item: 2, lengthMm: 30)], offcutMm: 41);
    expect(BarDrawing.places(bar, 3, 2), [(2, 22), (25, 55)]);
  });

  group('the page', () {
    late List<String> asked;
    late Future<http.Response> Function(http.Request) server;
    late CutListModel model;
    setUp(() {
      asked = [];
      server = (r) async => json(realFrames[r.body.contains('"stock_mm":1000.0') ? 'cut_list_short' : 'cut_list']);
      model = CutListModel(() => FabricationApi(httpClient: MockClient((r) {
            asked.add(r.body);
            return server(r);
          })));
    });

    Future<void> show(WidgetTester tester, {Size size = const Size(390, 844), ThemeData? theme}) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = size;
      addTearDown(tester.view.reset);
      model.open('p');
      await tester.pumpWidget(MaterialApp(
        theme: theme,
        home: LayoutModeScope(
          controller: LayoutModeController(preference: size.height > 700 && size.width > 800 ? LayoutPreference.desktop : LayoutPreference.phone),
          child: Scaffold(
            body: Stack(children: [
              Positioned.fill(
                child: CutListPanel(model: model, fileName: 'x.csv', featureName: (id) => 'Pattern 1', onClose: model.close),
              ),
            ]),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      addTearDown(model.dispose);
    }

    for (final size in const [Size(390, 844), Size(1280, 800), Size(844, 390)]) {
      testWidgets('rows, totals and bars at $size', (tester) async {
        await show(tester, size: size);
        expect(tester.widget<Text>(_key('frame-card-about')).data, startsWith('8 pieces  ·  6.30 m  ·  '));
        expect(find.text('2 × SHS 50x50x3'), findsWidgets);
        await tester.ensureVisible(_key('cut-item-2'));
        await tester.tap(_key('cut-item-2'));
        await tester.pump();
        expect(model.chosen, 2);
        await tester.ensureVisible(_key('cut-list-tabs'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Bars to buy'));
        await tester.pumpAndSettle();
        expect(tester.widget<Text>(_key('bars-count')).data, startsWith('2 bars'));
        expect(find.byType(BarDrawing), findsWidgets);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('a member that is tapped finds its row; again on the row lets go', (tester) async {
      await show(tester);
      expect(model.chooseBody('nobody'), isFalse);
      expect(model.chooseBody(model.list!.items[2].bodyIds.last), isTrue);
      await tester.pumpAndSettle();
      expect(model.chosen, 3);
      await tester.tap(_key('cut-item-3'));
      await tester.pump();
      expect(model.chosen, isNull);
    });

    testWidgets('a bar length is asked for once the typing rests, kept, and pieces that are too long are said', (tester) async {
      await show(tester);
      await tester.tap(find.text('Bars to buy'));
      await tester.pumpAndSettle();
      asked.clear();
      final field = find.descendant(of: _key('bars-stock'), matching: find.byType(TextField));
      for (final typed in ['1', '10', '100', '1000']) {
        await tester.enterText(field, typed);
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(asked, hasLength(1));
      expect(_key('bars-too-long-1'), findsOneWidget);
      expect((await BuyingSettings.load()).stockMm, 1000);
    });

    testWidgets('lengths of one section', (tester) async {
      await show(tester);
      await tester.tap(find.text('Bars to buy'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(_key('bars-lengths-SHS 50x50x3'));
      await tester.tap(_key('bars-lengths-SHS 50x50x3'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('bars-lengths'), 'long');
      await tester.pump();
      expect(tester.widget<FilledButton>(_key('bars-lengths-ok')).onPressed, isNull);
      await tester.enterText(_key('bars-lengths'), '6100, 12100');
      await tester.pump();
      await tester.tap(_key('bars-lengths-ok'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(asked.last, contains('"by_section":{"SHS 50x50x3":[6100.0,12100.0]}'));
      expect(find.text('6100, 12100 mm'), findsOneWidget);
    });

    testWidgets('a slow answer to an older question does not take the place of a newer one', (tester) async {
      await show(tester);
      final gates = <Completer<http.Response>>[];
      server = (_) => (gates..add(Completer())).last.future;
      unawaited(model.refresh());
      await tester.pump();
      unawaited(model.refresh());
      await tester.pump();
      gates.last.complete(json(realFrames['cut_list_short']));
      await tester.pump();
      gates.first.complete(json(realFrames['cut_list']));
      await tester.pumpAndSettle();
      expect(model.list!.tooLong, isNotEmpty);
      expect(model.loading, isFalse);
    });

    testWidgets('the server is away: it says so, keeps what it had and tries again', (tester) async {
      await show(tester);
      server = (_) async => http.Response('gone', 502);
      await model.refresh();
      await tester.pumpAndSettle();
      expect(_key('cut-list-error'), findsOneWidget);
      expect(_key('cut-item-1'), findsOneWidget);
      server = (_) async => json(realFrames['cut_list']);
      await tester.tap(_key('cut-list-retry'));
      await tester.pumpAndSettle();
      expect(_key('cut-list-error'), findsNothing);
    });

    testWidgets('a number the server would refuse is not taken, and one it did refuse can be put right', (tester) async {
      await show(tester);
      await tester.tap(find.text('Bars to buy'));
      await tester.pumpAndSettle();
      Finder field(String key) => find.descendant(of: _key(key), matching: find.byType(TextField));
      await tester.enterText(field('bars-kerf'), '300');
      await tester.enterText(field('bars-trim'), '20000');
      await tester.enterText(field('bars-stock'), '2000000');
      await tester.pump(const Duration(milliseconds: 500));
      expect((await BuyingSettings.load()).toJson(), const BuyingSettings().toJson());
      server = (_) async => json({'detail': 'no'}, 422);
      model.open('p');
      await tester.pumpAndSettle();
      expect(_key('cut-list-error'), findsOneWidget);
      server = (_) async => json(realFrames['cut_list']);
      await tester.tap(field('bars-kerf'));
      await tester.enterText(field('bars-kerf'), '2');
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(_key('cut-list-error'), findsNothing);
      expect(_key('bars-count'), findsOneWidget);
      expect(tester.widget<TextField>(field('bars-kerf')).focusNode!.hasFocus, isTrue);
    });

    test('settings out of range, as an earlier version could keep them, are the usual ones', () async {
      SharedPreferences.setMockInitialValues({BuyingSettings.key: '{"stock_mm": 5e9, "kerf_mm": 300, "trim_mm": -1, "by_section": {}}'});
      expect((await BuyingSettings.load()).toJson(), const BuyingSettings().toJson());
    });

    testWidgets('copies that are not counted are said; no pieces, no file', (tester) async {
      server = (_) async => json({
            ...realFrames['cut_list'] as Map<String, dynamic>,
            'items': <Object>[],
            'bars': <Object>[],
            'not_counted': [{'feature_id': 'f', 'count': 3}],
          });
      await show(tester);
      expect(find.textContaining('3 copies made by Pattern 1 are not counted'), findsOneWidget);
      expect(tester.widget<IconButton>(_key('cut-list-csv')).onPressed, isNull);
    });
  });
}
