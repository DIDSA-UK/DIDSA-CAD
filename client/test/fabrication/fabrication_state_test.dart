import 'dart:convert';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/fabrication/frame_lines.dart';
import 'package:didsa_cad_client/fabrication/section_catalogue.dart';
import 'package:didsa_cad_client/viewport3d/sketch_geometry_3d.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'fake_fabrications.dart';

SectionChoice _section(String family, String name) {
  final catalogue = SectionCatalogue.fromJson(sections);
  final f = catalogue.family(family)!;
  return SectionChoice(f.sectionOf(f.sizes.singleWhere((s) => s.name == name)), catalogue.materialsOf(f).first);
}

final SectionChoice _tube = _section('shs_cold', 'SHS 50x50x3');
final SectionChoice _flat = _section('flat', 'Flat 50x3');

int _made = 0;
String _newId() => 'src-${++_made}';

FrameLine _line(String id, {String sketch = 'sk', String? flat}) => FrameLine.ofSketch(sketchFeatureId: sketch, sketchId: flat, lineId: id);
FrameLine _edge(int index, {String body = 'box'}) => FrameLine.ofEdge(bodyId: body, edge: index);

/// `line section` of every source; a whole sketch with what it leaves out.
List<String> _of(FabricationState s) => [
      for (final x in s.sources)
        x.isWholeSketch ? '${x.sketchFeatureId}-${x.except} ${x.section}' : '${x.lineKey} ${x.section}',
    ];

void main() {
  setUp(() => _made = 0);

  test('every answer of the real server is read and goes back as it was', () {
    for (final name in ['one', 'two', 'lost']) {
      final json = recorded[name] as Map<String, dynamic>;
      final a = FabricationAnswer(json);
      expect(sameJson(jsonDecode(jsonEncode(a.state.json)), json['state']), isTrue, reason: name);
      expect(a.members, isNotEmpty);
      for (final m in a.members) {
        expect(a.state.members.keys, contains(m.id));
        expect(m.bodyId, '${a.id}#${m.id}');
      }
      final f = FeatureDto.fromJson(json);
      expect(f.fabrication!.state, a.state);
    }
  });

  test('a section made here is the one the server stores', () {
    final stored = FabricationAnswer(recorded['one'] as Map<String, dynamic>).state.sections.single.choice;
    expect(_tube, stored);
    // So a line in it does not make a second section.
    final state = FabricationAnswer(recorded['one'] as Map<String, dynamic>).state.withLines([_line('new')], _tube, _newId);
    expect(state.sections, hasLength(1));
  });

  test('what a newer server adds stays, through every change', () {
    final json = jsonDecode(jsonEncode((recorded['one'] as Map)['state'])) as Map<String, dynamic>
      ..['finish'] = 'zinc'
      ..['joints'] = [
        {'members': ['a', 'b'], 'glue': true}
      ];
    ((json['sources'] as List).first as Map)['note'] = 'mine';
    ((json['sections'] as List).first as Map)['colour'] = 'red';
    final state = FabricationState(json).withLines([_line('x')], _flat, _newId).withoutLine(_line('x'));
    expect(sameJson(state.json, json), isTrue);
  });

  test('a member id is the server\'s', () {
    final a = FabricationAnswer(recorded['one'] as Map<String, dynamic>);
    final line = a.state.sources.single.line!;
    expect(memberIdOf('${line.sketch3DFeatureId}/${line.sketch3DLineId}'), a.members.single.id);
  });

  test('a line comes in once and goes out with what was chosen for it', () {
    final one = FabricationState.empty.withLines([_line('a'), _line('b'), _line('a')], _tube, _newId);
    expect(_of(one), ['sk/a s1', 'sk/b s1']);
    expect(one.withLines([_line('a')], _flat, _newId), one, reason: 'it keeps its section');
    final chosen = FabricationState({
      ...one.json,
      'members': {_line('a').memberId: {'turn': 90.0}, _line('b').memberId: {'turn': 0.0}},
    });
    final out = chosen.withoutLine(_line('a'));
    expect(_of(out), ['sk/b s1']);
    expect(out.members.keys, [_line('b').memberId]);
    final none = out.withoutLine(_line('b'));
    expect(none.isEmpty, isTrue);
    expect(none.sections, isEmpty, reason: 'nothing uses it');
  });

  test('an edge and a line of a 2D sketch', () {
    final s = FabricationState.empty.withLines([_edge(3), _line('a', flat: 'k')], _tube, _newId);
    expect(_of(s), ['edge:box/3 s1', 'k/a s1']);
    expect(s.sources.first.line!.edgeRef!.index, 3);
    expect(s.sources.last.line!.sketchId, 'k');
    final taken = LinesTaken(s.sources);
    expect(taken.takes(_edge(3)), isTrue);
    expect(taken.takes(_edge(4)), isFalse);
    expect(taken.takes(_line('a', flat: 'k')), isTrue);
    expect(s.withoutLine(_edge(3)).sources.single.line!.sketchId, 'k');
  });

  test('the next lines get another section', () {
    final s = FabricationState.empty.withLines([_line('a')], _tube, _newId).withLines([_line('b')], _flat, _newId);
    expect(_of(s), ['sk/a s1', 'sk/b s2']);
    // The key of a section that has gone is free, but one in use is never given again.
    final t = s.withoutLine(_line('a')).withLines([_line('c')], _tube, _newId);
    expect(_of(t), ['sk/b s2', 'sk/c s1']);
  });

  group('a whole sketch', () {
    const sketch = (featureId: 'sk', sketchId: null);

    test('takes over its lines of the same section and leaves the others', () {
      final s = FabricationState.empty
          .withLines([_line('a')], _tube, _newId)
          .withLines([_line('b')], _flat, _newId)
          .withWholeSketch(sketch, _tube, _newId);
      expect(_of(s), ['sk-[] s1', 'sk/b s2']);
      expect(LinesTaken(s.sources).takes(_line('drawn later')), isTrue);
    });

    test('a line taken out is an exception, and comes back as part of it', () {
      final whole = FabricationState.empty.withWholeSketch(sketch, _tube, _newId);
      final out = whole.withoutLine(_line('a'));
      expect(_of(out), ['sk-[a] s1']);
      expect(LinesTaken(out.sources).takes(_line('a')), isFalse);
      expect(out.withLines([_line('a')], _tube, _newId), whole);
      expect(_of(out.withLines([_line('a')], _flat, _newId)), ['sk-[a] s1', 'sk/a s2']);
      expect(out.withWholeSketch(sketch, _tube, _newId), whole);
      expect(_of(out.withWholeSketch(sketch, _flat, _newId)), ['sk-[a] s1', 'sk/a s2']);
    });

    test('goes out with its own lines, also those of a 2D sketch', () {
      const flat = (featureId: 'f', sketchId: 'k');
      final s = FabricationState.empty
          .withLines([_line('a', sketch: 'f', flat: 'k'), _edge(1)], _flat, _newId)
          .withWholeSketch(flat, _tube, _newId);
      expect(_of(s), ['f-[] s2', 'k/a s1', 'edge:box/1 s1']);
      expect(_of(s.withoutSketch(flat)), ['edge:box/1 s1']);
    });
  });

  test('a lost line is told with its reason and can be taken out', () {
    final a = FabricationAnswer(recorded['lost'] as Map<String, dynamic>);
    expect(a.lostSources, {'src-3': 'line_missing'});
    expect(a.warnings.map((w) => w.code), contains('line_lost'));
    expect(a.state.withoutSource('src-3').sources.map((s) => s.id), ['src-2']);
  });

  test('how many members go with a sketch', () {
    final a = FabricationAnswer(recorded['lost'] as Map<String, dynamic>);
    final sketch = a.state.sources.first.sketchFeatureId!;
    expect(a.membersLostWith({sketch}), a.members.length);
    expect(a.membersLostWith({'other'}), 0);
    final fake = FakeFabrications()
      ..linesOf = ((_) => ['p', 'q'])
      ..frames['f'] = FabricationState.empty
          .withWholeSketch((featureId: 'sk', sketchId: null), _tube, _newId)
          .withLines([_line('a', sketch: 'g', flat: 'k'), _edge(1, body: 'x#1')], _tube, _newId)
          .json;
    final b = FabricationAnswer(fake.feature('f'));
    expect(b.members, hasLength(4));
    expect(b.membersLostWith({'sk'}), 2);
    expect(b.membersLostWith({'g'}, sketchIds: {'k'}), 1);
    expect(b.membersLostWith({'x'}), 1);
  });

  group('what is chosen', () {
    late FabricationState three;
    String at(int i) => memberIdOf(three.sources[i].id);
    setUp(() => three = FabricationState.empty.withLines([_line('a'), _line('b'), _line('c')], _tube, _newId));

    test('for several members at once, and nothing is kept for one that is as usual again', () {
      final turned = three.withMembers([at(0), at(2)], (id, was) => was.withTurn(was.turn - 90));
      expect([for (var i = 0; i < 3; i++) turned.choiceOf(at(i)).turn], [270, 0, 270]);
      expect(turned.withMembers([at(0)], (_, was) => was.withPlace(1, vm.Vector2(2, 3))).choiceOf(at(0)).shift, vm.Vector2(2, 3));
      expect(turned.withMembers([at(0), at(2)], (_, was) => was.withTurn(0)).sections, hasLength(1));
    });

    test('a member of another section; its own again needs no choice', () {
      String? sourceOf(String id) => three.sources.firstWhere((s) => memberIdOf(s.id) == id).id;
      final other = three.withMemberSections({at(1): _flat}, sourceOf);
      expect(other.sectionByKey(other.choiceOf(at(1)).section!)!.choice, _flat);
      expect(other.sections, hasLength(2));
      final back = other.withMemberSections({at(1): _tube}, sourceOf);
      expect(back.choiceOf(at(1)).section, isNull);
      expect(back.sections, hasLength(1), reason: 'no member has the other one any more');
    });

    test('the joint in force at a corner is the one the server takes', () {
      JointChoice joint(String kind, List<String> ends) => JointChoice.of(ends: ends, kind: kind);
      final s = three.withJoint(joint('mitre', ['x:a', 'y:b'])).withJoint(joint('open', ['x:a', 'y:b', 'z:a']));
      expect(s.joints.map((j) => j.kind), ['open'], reason: 'it names all that the first one did');
      final two = three.withJoint(joint('open', ['x:a', 'y:b', 'z:a'])).withJoint(joint('mitre', ['x:a', 'y:b']));
      expect(two.choiceFor(['x:a', 'y:b'])!.kind, 'mitre', reason: 'as many of its ends are here, and none is elsewhere');
      expect(two.choiceFor(['x:a', 'y:b', 'z:a'])!.kind, 'open');
      expect(two.choiceFor(['x:a', 'q:b']), isNull, reason: 'one end is no corner');
      expect(two.withoutJoint(['x:a', 'y:b', 'z:a']).joints, isEmpty);
    });

    test('changes go on top of what another change made', () {
      final before = three.withMembers([at(0)], (_, was) => was.withTurn(90));
      final after = before
          .withMembers([at(0)], (_, was) => was.withMirror(true))
          .withJoint(JointChoice.of(ends: const ['x:a', 'y:b'], kind: 'open'))
          .withGap(2);
      // Meanwhile the line c went, and a turned by another 90.
      final now = before.withoutSource(three.sources[2].id).withMembers([at(0)], (_, was) => was.withTurn(180));
      final both = now.withChanges(before, after);
      expect(both.sources, hasLength(2));
      expect((both.choiceOf(at(0)).turn, both.choiceOf(at(0)).mirror), (180, true));
      expect((both.joints.single.kind, both.gap), ('open', 2));
      expect(both.withChanges(after, before).joints, isEmpty);
    });

    test('a joint chosen here counts before one that another change chose for that corner', () {
      JointChoice joint(String kind, List<String> ends) => JointChoice.of(ends: ends, kind: kind);
      final after = three.withJoint(joint('mitre', ['x:a', 'y:b']));
      final now = three.withJoint(joint('open', ['x:a', 'y:b', 'z:a'])).withJoint(joint('open', ['p:on', 'q:on']));
      final both = now.withChanges(three, after);
      expect(both.choiceFor(['x:a', 'y:b', 'z:a'])!.kind, 'mitre');
      expect(both.choiceFor(['p:on', 'q:on'])!.kind, 'open', reason: 'another corner');
      final other = three.withJoint(joint('open', ['x:a', 'z:a'])).withChanges(three, after);
      expect(other.choiceFor(['x:a', 'y:b', 'z:a'])!.kind, 'mitre');
    });
  });

  group('the lines in view', () {
    SketchGeometry3D geometry(Map<String, (double, double)> lines, {Set<String> construction = const {}}) => SketchGeometry3D(
          lineSegments: [for (final (from, to) in lines.values) (vm.Vector3(from, 0, 0), vm.Vector3(to, 0, 0))],
          lineIds: [...lines.keys],
          constructionIds: construction,
          circleIds: const [],
          circlePolygons: const [],
          pointIds: const [],
          points: const [],
        );
    FrameLines view(SketchGeometry3D g) => FrameLines(sketches: {'sk': g}, sketchIds: const {'sk': 'k'}, count2: const {'pat': 3});

    test('a construction line is none', () {
      final v = view(geometry({'a': (0, 1), 'b': (1, 2)}, construction: {'b'}));
      expect(v.linesOf('sk').map((l) => l.lineId), ['a']);
      expect(v.lineOf(FrameLines.entityOf('sk', 'b')), isNull);
    });

    test('a pattern\'s copy goes by row and column, one on another line by that line', () {
      final v = view(geometry({'a': (0, 1), 'pat#4#a': (5, 6), 'pat#5#a': (1, 0)}));
      expect(v.linesOf('sk').map((l) => l.lineId), {'a', 'pat#1,1#a'});
      expect(v.lineOf(FrameLines.entityOf('sk', 'pat#5#a'))!.lineId, 'a');
      final lit = v.entitiesOf(FabricationState.empty.withLines([_line('a', flat: 'k')], _tube, _newId));
      expect(lit, {FrameLines.entityOf('sk', 'a'), FrameLines.entityOf('sk', 'pat#5#a')});
    });

    test('a copy is on another line within 0.01 mm, as the server has it', () {
      final v = view(geometry({'a': (0, 1), 'pat#4#a': (0.009, 1), 'pat#5#a': (0.011, 1)}));
      expect(v.linesOf('sk').map((l) => l.lineId), {'a', 'pat#1,2#a'});
    });
  });

  group('the catalogue', () {
    final catalogue = SectionCatalogue.fromJson(sections);
    List<String> found(String text) => [for (final h in catalogue.search(text)) '${h.family.id} ${h.size.name}'];

    test('a size is found however it is written', () {
      for (final text in ['50x50x3', '50 x 50 x 3', '50×50×3', 'shs 50x50x3.0', 'SHS50x50x3']) {
        expect(found(text).first, 'shs_cold SHS 50x50x3', reason: text);
      }
      expect(found('12,7x12,7').first, 'ss_shs SHS 12.7 x 12.7 x 1.2');
      expect(found('ipe 100').first, 'ipe IPE 100');
      expect(found('999'), isEmpty);
      expect(catalogue.search('shs').map((h) => '${h.size.common} ${h.family.metal.name}').toSet(), ['true steel', 'true stainless', 'false steel']);
    });

    test('the common sizes come first, and a family may have none', () {
      expect(catalogue.family('shs_cold')!.commonFirst.map((s) => s.common).toList().indexOf(false), 5);
      expect(catalogue.family('ipe')!.commonFirst.first.name, 'IPE 80');
    });

    test('materials are those the family is sold in', () {
      expect(catalogue.materialsOf(catalogue.family('ss_shs')!).map((m) => m.materialId), everyElement(contains('stainless')));
      expect(catalogue.materialsOf(catalogue.family('shs_cold')!).first.name, 'S235JRH Steel');
    });
  });
}
