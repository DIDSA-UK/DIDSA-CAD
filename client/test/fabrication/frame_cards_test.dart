import 'dart:async';

import 'package:didsa_cad_client/api/fabrication_api.dart';
import 'package:didsa_cad_client/fabrication/corner_picture.dart';
import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/fabrication/fabrication_tool.dart';
import 'package:didsa_cad_client/fabrication/frame_card.dart';
import 'package:didsa_cad_client/fabrication/joint_card.dart';
import 'package:didsa_cad_client/fabrication/joint_words.dart';
import 'package:didsa_cad_client/fabrication/member_card.dart';
import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'fake_fabrications.dart';

Finder _key(String key) => find.byKey(ValueKey(key));
String _id(String line) => memberIdOf('s1/$line');

/// A square of four lines, a to d, each from the end of the one before.
final Map<String, (vm.Vector3, vm.Vector3)> _square = {
  _id('a'): (vm.Vector3(0, 0, 0), vm.Vector3(500, 0, 0)),
  _id('b'): (vm.Vector3(500, 0, 0), vm.Vector3(500, 500, 0)),
  _id('c'): (vm.Vector3(500, 500, 0), vm.Vector3(0, 500, 0)),
  _id('d'): (vm.Vector3(0, 500, 0), vm.Vector3(0, 0, 0)),
};

void main() {
  late FakeFabrications server;
  late FabricationTool tool;
  late FrameCardKeys keys;
  late Set<String>? takenOut;
  late SectionChoice? otherSection;

  final tube = FabricationAnswer(recorded['one'] as Map<String, dynamic>).state.sections.single.choice;
  final angle = SectionChoice(
      SteelSection(const {'key': null, 'family': null, 'name': 'L 80x40x6', 'standard': null, 'shape': 'angle', 'dims': {'h': 80.0, 'b': 40.0, 't': 6.0, 'r1': 7.0, 'r2': 3.5}, 'source': 'custom', 'outline': null}),
      tube.material);

  setUp(() {
    keys = FrameCardKeys();
    takenOut = null;
    otherSection = null;
    server = FakeFabrications()
      ..corners = [
        for (final (one, other) in const [('a', 'b'), ('b', 'c'), ('c', 'd'), ('d', 'a')])
          {'ends': ['${_id(one)}:b', '${_id(other)}:a'], 'at': [0, 0, 0], 'kind': 'mitre', 'order': null},
      ];
    var n = 0;
    tool = FabricationTool(
      api: FabricationApi(httpClient: MockClient((r) async => (await server.handle(r))!)),
      onMade: (_) {},
      onTaken: () async {},
      findMade: (_, __) async => null,
      isThere: (_, id) async => server.frames.containsKey(id),
      delete: (_, __) async => true,
      newId: () => 'src-${++n}',
    );
  });

  Future<void> show(WidgetTester tester, {Size size = const Size(390, 844), SectionChoice? section, List<String> lines = const ['a', 'b', 'c', 'd']}) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
    addTearDown(tool.dispose);
    tool
      ..open('p', section ?? tube)
      ..change(tool.state.withLines([for (final l in lines) FrameLine.ofSketch(sketchFeatureId: 's1', lineId: l)], section ?? tube, tool.newId));
    await tool.settled();
    final desktop = size.width > 900;
    await tester.pumpWidget(MaterialApp(
      home: LayoutModeScope(
        controller: LayoutModeController(preference: desktop ? LayoutPreference.desktop : LayoutPreference.phone),
        child: Scaffold(
          body: ListenableBuilder(
            listenable: tool,
            builder: (context, _) {
              final layout = FrameLayout(tool.answer!, lineOf: (id) => _square[id]);
              return Stack(children: [
                Positioned.fill(
                  child: switch (tool.focus) {
                    JointFocus() when tool.focusedJoint != null =>
                      JointCard(key: ValueKey(tool.focusedJoint!.ends.join()), tool: tool, joint: tool.focusedJoint!, layout: layout, keys: keys),
                    MemberFocus(:final ids) => MemberCard(
                        tool: tool,
                        ids: ids,
                        layout: layout,
                        keys: keys,
                        onSection: (_) async => otherSection,
                        onTakeOut: (ids) => takenOut = ids,
                      ),
                    _ => const SizedBox(),
                  },
                ),
              ]);
            },
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> focus(WidgetTester tester, FrameFocus to) async {
    tool.setFocus(to);
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.ensureVisible(_key(key));
    await tester.pumpAndSettle();
    await tester.tap(_key(key));
    await tester.pumpAndSettle();
  }

  Future<void> type(WidgetTester tester, String key, String text) async {
    final field = find.descendant(of: _key(key), matching: find.byType(TextField));
    await tester.ensureVisible(field);
    await tester.enterText(field, text);
    await tester.pumpAndSettle();
  }

  FabricationState stored() => FabricationState(server.frames.values.single);
  JointFocus corner(int i) => JointFocus((server.corners[i]['ends'] as List).cast<String>());
  MemberChoice choice(String line) => stored().choiceOf(_id(line));

  for (final size in const [Size(390, 844), Size(1280, 800)]) {
    testWidgets('a corner at $size: its ways, the one it has marked; a tap makes it so and the card stays', (tester) async {
      await show(tester, size: size);
      await focus(tester, corner(0));
      expect(tester.widget<Text>(_key('frame-card-about')).data, 'Mitre, the usual way');
      expect(find.byIcon(Icons.check_circle), findsOneWidget);
      expect(find.text('Level runs through'), findsOneWidget);
      await tap(tester, 'joint-option-1');
      expect(stored().joints.single.kind, 'through');
      expect(_key('joint-card'), findsOneWidget);
      expect(tester.widget<Text>(_key('frame-card-about')).data, isNot(contains('usual')));
      await tap(tester, 'joint-usual');
      expect(stored().joints, isEmpty);
      await tap(tester, 'frame-card-undo');
      expect(stored().joints.single.kind, 'through');
      expect(tester.takeException(), isNull);
      await tap(tester, 'frame-card-close');
      expect(tool.focus, isNull);
    });

    testWidgets('a member at $size: size, turn, place', (tester) async {
      await show(tester, size: size);
      await focus(tester, MemberFocus({_id('b')}));
      expect(tester.widget<Text>(_key('frame-card-title')).data, 'Member');
      expect(tester.widget<Text>(_key('frame-card-about')).data, '500 mm  ·  upright  ·  2.0 kg');
      await tap(tester, 'member-size-up');
      expect(stored().sectionByKey(choice('b').section!)!.choice.section.name, 'SHS 60x60x6');
      expect(choice('a').section, isNull);
      await tap(tester, 'member-size-down');
      expect(choice('b').section, isNull, reason: 'the section of its source again');
      expect(stored().sections, hasLength(1));
      await tap(tester, 'member-turn-left');
      expect(choice('b').turn, 90);
      await tap(tester, 'member-turn-right');
      await tap(tester, 'member-turn-right');
      expect(choice('b').turn, 270);
      await tap(tester, 'member-centroid');
      expect(choice('b').anchor, 'centroid');
      expect(_key('member-mirror'), findsNothing, reason: 'a square tube is its own mirror image');
      expect(tester.takeException(), isNull);
      await tap(tester, 'member-take-out');
      expect(takenOut, {_id('b')});
    });
  }

  testWidgets('the same for the others like it, also what is changed after that', (tester) async {
    await show(tester);
    await focus(tester, corner(0));
    expect(find.text('Same for the 3 others like this'), findsOneWidget);
    await tap(tester, 'joint-option-1');
    expect(stored().joints, hasLength(1));
    await tap(tester, 'joint-same');
    expect([for (final j in stored().joints) j.kind], List.filled(4, 'through'));
    await type(tester, 'joint-gap', '2');
    expect([for (final j in stored().joints) j.gap], List.filled(4, 2));
    tool.undo();
    await tester.pumpAndSettle();
    expect([for (final j in stored().joints) j.gap], List.filled(4, null));
    tool.undo();
    await tester.pumpAndSettle();
    expect(stored().joints, hasLength(1));
  });

  testWidgets('a number that is typed is one step of Undo, and nonsense is not sent', (tester) async {
    await show(tester);
    await focus(tester, corner(1));
    server.calls.clear();
    for (final typed in ['1', '12', '12.', '12.5', '12.5x']) {
      await type(tester, 'joint-gap', typed);
    }
    expect(stored().joints.single.gap, 12.5);
    tool.undo();
    await tester.pumpAndSettle();
    expect(stored().joints, isEmpty);
    expect(tool.canUndo, isTrue, reason: 'the lines');
  });

  testWidgets('who runs through first is dragged into order', (tester) async {
    server.corners = [
        {'ends': [for (final l in ['a', 'b', 'c']) '${_id(l)}:a'], 'at': [0, 0, 0], 'kind': 'through', 'order': [_id('a'), _id('b'), _id('c')]},
      ];
    await show(tester);
    // Chosen before c came to the corner.
    tool.change(tool.state.withJoint(JointChoice.of(ends: ['${_id('a')}:a', '${_id('b')}:a'], kind: 'through', order: [_id('a'), _id('b')])));
    await tester.pumpAndSettle();
    await focus(tester, corner(0));
    final last = _key('joint-order-${_id('c')}');
    await tester.ensureVisible(last);
    await tester.pumpAndSettle();
    final drag = await tester.startGesture(tester.getCenter(last));
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 6; i++) {
      await drag.moveBy(const Offset(0, -16));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await drag.up();
    await tester.pumpAndSettle();
    expect(stored().joints.single.order, [_id('c'), _id('a'), _id('b')]);
    expect(stored().joints.single.ends, unorderedEquals(server.corners.single['ends'] as List));
  });

  testWidgets('the arrow keys go through the ways, and through the sizes', (tester) async {
    await show(tester);
    await focus(tester, corner(0));
    for (final kind in ['through', 'open', 'mitre']) {
      keys.next!();
      await tester.pumpAndSettle();
      expect(stored().joints.single.kind, kind);
    }
    keys.previous!();
    await tester.pumpAndSettle();
    expect(stored().joints.single.kind, 'open');
    expect(tester.getRect(_key('joint-option-2')).right, lessThanOrEqualTo(390), reason: 'the one the keys come to is in sight');
    await focus(tester, MemberFocus({_id('a')}));
    keys.next!();
    await tester.pumpAndSettle();
    expect(choice('a').section, isNotNull);
    await focus(tester, const CutListFocus());
    expect((keys.next, keys.previous), (null, null));
  });

  testWidgets('a slow server: fast taps show at once, and only the last is waited for', (tester) async {
    await show(tester);
    await focus(tester, corner(0));
    var gate = Completer<void>();
    server.before = (call) async {
      if (call.startsWith('state')) await gate.future;
      return null;
    };
    server.calls.clear();
    for (final i in [1, 2, 1, 2]) {
      await tester.tap(_key('joint-option-$i'));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.descendant(of: _key('joint-option-2'), matching: find.byIcon(Icons.check_circle)), findsOneWidget);
    expect(_key('frame-card-busy'), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(server.calls.where((c) => c.startsWith('state')), hasLength(2));
    expect(stored().joints.single.kind, 'open');
    expect(find.descendant(of: _key('joint-option-2'), matching: find.byIcon(Icons.check_circle)), findsOneWidget);
  });

  testWidgets('no pictures: it says why and can ask again', (tester) async {
    await show(tester);
    server.before = (call) async => call == 'options' ? http.Response('gone', 502) : null;
    await focus(tester, corner(0));
    server.before = null;
    await tap(tester, 'joint-retry');
    expect(_key('joint-option-2'), findsOneWidget);
  });

  testWidgets('a change the server does not take is said in the card, and can be sent again', (tester) async {
    await show(tester);
    await focus(tester, MemberFocus({_id('a')}));
    server.before = (call) async => call.startsWith('state') ? http.Response('gone', 502) : null;
    await tap(tester, 'member-turn-left');
    expect(_key('frame-card-error'), findsOneWidget);
    server.before = null;
    await tap(tester, 'frame-card-retry');
    expect(choice('a').turn, 90);
    expect(_key('frame-card-error'), findsNothing);
  });

  testWidgets('an angle: mirrored, and the line put on the corner between its legs by a tap there', (tester) async {
    await show(tester, section: angle);
    await focus(tester, MemberFocus({_id('a')}));
    await tap(tester, 'member-mirror');
    expect(choice('a').mirror, isTrue);
    await tap(tester, 'member-mirror');
    final drawing = _key('member-place');
    await tester.ensureVisible(drawing);
    // 80 mm in the 150 high drawing with 18 left free at the edges.
    const scale = (150 - 36) / 80;
    await tester.tapAt(tester.getRect(drawing).center + const Offset(-14, 34) * scale);
    await tester.pumpAndSettle();
    expect(choice('a').anchor, 5);
    expect((choice('a').shift.x, choice('a').shift.y), (14, 34));
    await tester.tapAt(tester.getRect(drawing).center + const Offset(20, 40) * scale);
    await tester.pumpAndSettle();
    expect(choice('a').anchor, 9);
    expect(choice('a').shift.length, 0);
    await type(tester, 'member-shift-x', '-5');
    expect((choice('a').anchor, choice('a').shift.x), (9, -5));
  });

  testWidgets('several members: one shift is typed for all, and each keeps its own point and its other shift', (tester) async {
    await show(tester, section: angle);
    await focus(tester, MemberFocus({_id('b')}));
    await type(tester, 'member-shift-y', '10');
    await tap(tester, 'member-centroid');
    await type(tester, 'member-shift-y', '10');
    await focus(tester, MemberFocus({_id('a'), _id('b')}));
    await type(tester, 'member-shift-x', '5');
    expect((choice('a').anchor, choice('a').shift.x, choice('a').shift.y), (5, 5, 0));
    expect((choice('b').anchor, choice('b').shift.x, choice('b').shift.y), ('centroid', 5, 10));
    await type(tester, 'member-shift-y', '3');
    expect((choice('a').anchor, choice('a').shift.x, choice('a').shift.y), (5, 5, 3));
    expect((choice('b').anchor, choice('b').shift.x, choice('b').shift.y), ('centroid', 5, 3));
  });

  testWidgets('a section the user drew: drawn on the card, and the line put on the origin of their sketch', (tester) async {
    final outline = {'loops': ownSection['from_plan']['loops'], 'origin': ownSection['from_plan']['origin']};
    final drawn = SectionChoice(
        SteelSection.of(
            key: 'own-1', family: 'My sections', name: 'Strip', standard: null, shape: 'own', dims: const {}, source: 'own', outline: outline),
        tube.material);
    await show(tester, section: drawn);
    await focus(tester, MemberFocus({_id('a')}));
    expect(server.drawn.map((d) => d.$2['outline']), contains(equals(outline)));
    final drawing = _key('member-place');
    await tester.ensureVisible(drawing);
    // 30 x 20 in the 150 high drawing with 18 left free at the edges; the origin is 11 left of and 4 below the middle.
    const scale = (150 - 36) / 20;
    await tester.tapAt(tester.getRect(drawing).center + const Offset(-11, 4) * scale);
    await tester.pumpAndSettle();
    expect(choice('a').anchor, 'origin');
    expect(choice('a').shift.length, 0);
    await tap(tester, 'member-mirror');
    expect(choice('a').anchor, 'origin');
  });

  testWidgets('the origin of a sketch far from the section: a button, as no dot can show it', (tester) async {
    final outline = {'loops': ownSection['from_plan']['loops'], 'origin': ownSection['from_plan']['origin']};
    final far = {...ownSection['outline'] as Map<String, dynamic>};
    far['anchors'] = {...far['anchors'] as Map<String, dynamic>, 'origin': [-100.0, -40.0]};
    server.ownOutline = far;
    await show(
        tester,
        section: SectionChoice(
            SteelSection.of(
                key: 'own-1', family: 'My sections', name: 'Strip', standard: null, shape: 'own', dims: const {}, source: 'own', outline: outline),
            tube.material));
    await focus(tester, MemberFocus({_id('a')}));
    await tap(tester, 'member-origin');
    expect((choice('a').anchor, choice('a').shift.length), ('origin', 0));
    // The section is not shrunk to take the line in: its corner can still be tapped.
    final drawing = _key('member-place');
    await tester.ensureVisible(drawing);
    const scale = (150 - 36) / 20;
    await tester.tapAt(tester.getRect(drawing).center + const Offset(-15, 10) * scale);
    await tester.pumpAndSettle();
    expect(choice('a').anchor, 7);
  });

  testWidgets('several at once, and another section for all of them', (tester) async {
    await show(tester);
    await focus(tester, MemberFocus({_id('a'), _id('c')}));
    expect(tester.widget<Text>(_key('frame-card-title')).data, '2 members');
    otherSection = angle;
    await tap(tester, 'member-section');
    expect({choice('a').section, choice('c').section}, hasLength(1));
    expect(choice('b').section, isNull);
    await focus(tester, MemberFocus({_id('a'), _id('b')}));
    expect(find.text('Several sections'), findsOneWidget);
    await tap(tester, 'member-turn-left');
    expect([for (final l in ['a', 'b', 'c']) choice(l).turn], [90, 90, 0]);
  });

  testWidgets('from a member to the joint at its end', (tester) async {
    await show(tester);
    await focus(tester, MemberFocus({_id('b')}));
    expect(find.text('Start joint').hitTestable(), findsOneWidget);
    await tap(tester, 'member-joint-${(server.corners[1]['ends'] as List).join(',')}');
    expect(_key('joint-card'), findsOneWidget);
  });

  testWidgets('a bent piece is one: turned as one, also where its lines run against each other', (tester) async {
    server
      ..kinds = ['mitre', 'bend']
      ..corners = [
        {'ends': ['${_id('a')}:b', '${_id('b')}:b'], 'at': [0, 0, 0], 'kind': 'bend', 'order': null},
      ]
      ..bent = [[_id('a'), _id('b')]];
    await show(tester);
    await focus(tester, MemberFocus({_id('a'), _id('b')}));
    expect(tester.widget<Text>(_key('frame-card-title')).data, 'Member');
    expect(tester.widget<Text>(_key('frame-card-about')).data, contains('one bent piece'));
    await tap(tester, 'member-turn-left');
    expect((choice('a').turn, choice('b').turn), (90, 270));
    await tap(tester, 'member-take-out');
    expect(takenOut, {_id('a'), _id('b')});
    await focus(tester, corner(0));
    expect(_key('joint-gap'), findsNothing);
    await type(tester, 'joint-radius', '80');
    expect(stored().joints.single.radius, 80);
    await type(tester, 'joint-radius', '');
    expect(stored().joints.single.radius, isNull);
  });

  testWidgets('a bent piece of two sources keeps one section, a size up and down again', (tester) async {
    server.bent = [[_id('a'), _id('b')]];
    await show(tester, lines: const ['a']);
    // b has a source of its own with another section, and was made like a to be bent with it.
    tool.change(tool.state.withLines([const FrameLine.ofSketch(sketchFeatureId: 's1', lineId: 'b')], angle, tool.newId).withMemberSections({_id('b'): tube}, (_) => null));
    await tester.pumpAndSettle();
    await focus(tester, MemberFocus({_id('a'), _id('b')}));
    keys.next!();
    await tester.pumpAndSettle();
    keys.previous!();
    await tester.pumpAndSettle();
    expect(find.text(tube.section.name), findsOneWidget);
    expect(stored().sectionByKey(choice('b').section!)!.choice.section.name, tube.section.name);
  });

  testWidgets('who runs through first: without one that was taken out since', (tester) async {
    final ends = [for (final l in ['a', 'b', 'c', 'd']) '${_id(l)}:a'];
    server
      ..kinds = ['mitre', 'through']
      ..corners = [
        {'ends': ends, 'at': [0, 0, 0], 'kind': 'through', 'order': [for (final l in ['a', 'b', 'c', 'd']) _id(l)]},
      ];
    await show(tester);
    tool.change(tool.state
        .withJoint(JointChoice.of(ends: ends, kind: 'through', order: [for (final l in ['d', 'c', 'b', 'a']) _id(l)]))
        .withoutLine(const FrameLine.ofSketch(sketchFeatureId: 's1', lineId: 'd')));
    await tester.pumpAndSettle();
    await focus(tester, JointFocus(ends.sublist(0, 3)));
    expect(find.text('Joint of 3 members'), findsOneWidget);
    final rows = [for (final l in ['c', 'b', 'a']) tester.getTopLeft(_key('joint-order-${_id(l)}')).dy];
    expect(rows, orderedEquals([...rows]..sort()));
    expect(_key('joint-order-${_id('d')}'), findsNothing);
  });

  testWidgets('of the mitres of two, the one that was tapped is the one in use', (tester) async {
    final ends = [for (final l in ['a', 'b', 'c']) '${_id(l)}:a'];
    server
      ..mitresOfTwo = true
      ..corners = [
        {'ends': ends, 'at': [0, 0, 0], 'kind': 'through', 'order': [for (final l in ['a', 'b', 'c']) _id(l)]},
      ];
    await show(tester);
    await focus(tester, JointFocus(ends));
    Future<void> take(int option) async {
      final tile = _key('joint-option-$option');
      await tester.scrollUntilVisible(tile, 100, scrollable: find.descendant(of: _key('joint-options'), matching: find.byType(Scrollable)));
      await tester.ensureVisible(tile);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pump();
      expect(find.descendant(of: tile, matching: find.byIcon(Icons.check_circle)), findsOneWidget);
      await tester.pumpAndSettle();
    }

    await take(0); // all three: a choice for two must come in its place
    expect(stored().joints.single.ends, unorderedEquals(ends));
    await take(4);
    expect(stored().joints.single.ends, unorderedEquals([ends[0], ends[2]]));
    await take(5);
    expect(stored().joints.single.ends, unorderedEquals([ends[0], ends[1]]));
  });

  testWidgets('a bent piece has the colour of its line at the corner', (tester) async {
    server
      ..kinds = ['mitre', 'open']
      ..bent = [[_id('a'), _id('b')]]
      ..corners = [
        {'ends': ['${_id('c')}:a', '${_id('b')}:b', '${_id('d')}:a'], 'at': [0, 0, 0], 'kind': 'mitre', 'order': null},
      ];
    await show(tester);
    await focus(tester, corner(0));
    final colourOf = tester.widgetList<CornerPicture>(find.byType(CornerPicture)).first.colourOf;
    expect({for (final piece in ['c', 'a', 'd']) colourOf(_id(piece))}, hasLength(3));
    expect(colourOf(_id('a')), colourOf(_id('b')));
  });

  testWidgets('a member that goes takes its card with it', (tester) async {
    await show(tester);
    await focus(tester, MemberFocus({_id('a')}));
    tool.change(tool.state.withoutLine(const FrameLine.ofSketch(sketchFeatureId: 's1', lineId: 'a')));
    await tester.pumpAndSettle();
    expect(tool.focus, isNull);
  });
}
