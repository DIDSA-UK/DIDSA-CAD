import 'package:didsa_cad_client/api/fabrication_api.dart';
import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/fabrication/section_sheet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../sketch3d/fake_sketch_http.dart' show json;
import 'fake_fabrications.dart';

Finder _key(String key) => find.byKey(ValueKey(key));

void main() {
  late FakeFabrications server;
  late bool down;
  late bool outlines;
  SectionChoice? chosen;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server = FakeFabrications();
    down = false;
    outlines = true;
    chosen = null;
  });

  Future<void> open(WidgetTester tester, {Size size = const Size(390, 844), SectionChoice? current}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    final api = FabricationApi(
        httpClient: MockClient((r) async => down || !outlines && r.url.path.endsWith('/outline')
            ? json({'detail': 'no'}, 500)
            : (await server.handle(r)) ?? http.Response('', 404)));
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => chosen = await showSectionSheet(context, api: api, current: current),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.ensureVisible(_key(key));
    await tester.pumpAndSettle();
    await tester.tap(_key(key));
    await tester.pumpAndSettle();
  }

  String facts(WidgetTester tester) => tester.widget<Text>(_key('section-facts')).data!;

  for (final size in const [Size(390, 844), Size(1280, 800), Size(360, 560)]) {
    testWidgets('family, size, use, at $size', (tester) async {
      await open(tester, size: size);
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(_key('section-family-ipe'), 60, scrollable: find.descendant(of: _key('section-families'), matching: find.byType(Scrollable)));
      await tap(tester, 'section-family-ipe');
      await tap(tester, 'section-size-ipe-IPE 100');
      expect(tester.widget<Text>(_key('section-chosen')).data, 'IPE 100');
      expect(facts(tester), contains('kg/m'));
      await tap(tester, 'section-use');
      expect(chosen!.section.key, 'IPE 100');
      expect(chosen!.material!.name, 'S235JR Steel');
    });
  }

  testWidgets('the one used last is chosen: one tap goes on', (tester) async {
    await open(tester);
    await tester.enterText(_key('section-search'), '50x50x3');
    await tester.pumpAndSettle();
    await tap(tester, 'section-size-shs_cold-SHS 50x50x3');
    await tap(tester, 'section-use');
    final first = chosen;
    expect(first!.section.name, 'SHS 50x50x3');
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(_key('section-recent-0'), findsOneWidget);
    await tap(tester, 'section-use');
    expect(chosen, first);
  });

  testWidgets('a favourite is there the next time', (tester) async {
    await open(tester);
    await tap(tester, 'section-favourite');
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(chosen, isNull);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(_key('section-favourite-0'), findsOneWidget);
  });

  testWidgets('a material the family is not sold in is offered after those it is', (tester) async {
    await open(tester);
    await tap(tester, 'section-material');
    expect(find.text('Sold in'), findsOneWidget);
    await tap(tester, 'section-material-seed-s355j2h-steel');
    await tap(tester, 'section-use');
    expect(chosen!.material!.materialId, 'seed-s355j2h-steel');
  });

  testWidgets('a typed size: drawn, refused with the reason, then used', (tester) async {
    await open(tester);
    await tap(tester, 'section-type');
    await tester.enterText(_key('section-dim-h'), '60');
    await tester.enterText(_key('section-dim-t'), '40');
    await tester.pumpAndSettle(const Duration(milliseconds: 400));
    expect(find.text('The wall is too thick to leave a hole.'), findsOneWidget);
    expect(tester.widget<FilledButton>(_key('section-use')).onPressed, isNull);
    await tester.enterText(_key('section-dim-t'), '4');
    await tester.pump();
    expect(tester.widget<FilledButton>(_key('section-use')).onPressed, isNull, reason: 'the server has not drawn it yet');
    await tester.pumpAndSettle(const Duration(milliseconds: 400));
    await tap(tester, 'section-use');
    expect(chosen!.section.name, 'RHS 60x50x4');
    expect(chosen!.section.source, 'typed');
    expect(chosen!.section.json['standard'], isNull, reason: 'the server takes no empty text');
    expect(chosen!.section.dims, {'h': 60, 'b': 50, 't': 4, 'ro': 8, 'ri': 4});
  });

  testWidgets('a size that was refused does not stand in the way of another section', (tester) async {
    await open(tester);
    await tap(tester, 'section-type');
    await tester.enterText(_key('section-dim-h'), '60');
    await tester.enterText(_key('section-dim-t'), '40');
    await tester.pumpAndSettle(const Duration(milliseconds: 400));
    expect(tester.widget<FilledButton>(_key('section-use')).onPressed, isNull);
    await tap(tester, 'section-back');
    await tester.enterText(_key('section-search'), '50x50x3');
    await tester.pumpAndSettle();
    outlines = false;
    await tap(tester, 'section-size-shs_cold-SHS 50x50x3');
    expect(find.text('The wall is too thick to leave a hole.'), findsNothing);
    await tap(tester, 'section-use');
    expect(chosen!.section.name, 'SHS 50x50x3', reason: 'a size of the catalogue needs no drawing');
  });

  testWidgets('a phone held sideways, with the keyboard up: the field and what it finds', (tester) async {
    await open(tester, size: const Size(800, 360));
    expect(tester.takeException(), isNull);
    // "My sections" comes first, so so low a screen has to be scrolled to the families.
    await tester.scrollUntilVisible(_key('section-family-shs_cold'), 60,
        scrollable: find.descendant(of: _key('section-families'), matching: find.byType(Scrollable)));
    await tap(tester, 'section-family-shs_cold');
    await tap(tester, 'section-back');
    await tap(tester, 'section-search');
    tester.view.viewInsets = const FakeViewPadding(bottom: 200);
    await tester.enterText(_key('section-search'), '50x50x3');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
    expect(_key('section-size-shs_cold-SHS 50x50x3').hitTestable(), findsOneWidget);
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    await tap(tester, 'section-type');
    await tester.showKeyboard(_key('section-dim-t'));
    tester.view.viewInsets = const FakeViewPadding(bottom: 200);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue, reason: 'the field keeps the keyboard when the title goes');
    expect(tester.takeException(), isNull);
  });

  testWidgets('no server: says so, and Try again reads it', (tester) async {
    down = true;
    await open(tester);
    expect(_key('section-use'), findsNothing);
    down = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(_key('section-use'), findsOneWidget);
  });
}
