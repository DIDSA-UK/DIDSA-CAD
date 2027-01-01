import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/fabrication/joint_words.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'fake_fabrications.dart';

/// Which joints are alike, and what they and their members are called, on frames that a real server built.
void main() {
  FabricationAnswer frame(String name) => FabricationAnswer(realFrames[name] as Map<String, dynamic>);
  Map<String, String> ids(String sketch) => {
        for (final l in ((realFrames['${sketch}_sketch'] as Map)['state'] as Map)['lines'] as List)
          (l as Map)['id'] as String: memberIdOf('${(realFrames['${sketch}_sketch'] as Map)['id']}/${l['id']}'),
      };

  test('a table: the other three corners, upright to upright and long rail to long rail', () {
    final table = frame('table'), id = ids('table');
    final layout = FrameLayout(table);
    final corner = table.joints.firstWhere((j) => j.memberIds.contains(id['ae']));
    final like = layout.like(corner);
    expect(like, hasLength(3));
    for (final one in like) {
      final members = {for (final e in one.ends.entries) memberOfEnd(e.key): memberOfEnd(e.value)};
      expect({id['bf'], id['cg'], id['dh']}, contains(members[id['ae']]));
      expect({id['ef'], id['gh']}, contains(members[id['ef']]));
      expect({id['fg'], id['he']}, contains(members[id['he']]));
      expect(one.ends.values.toSet(), one.joint.ends.toSet());
    }
  });

  test('a cage: the other seven, above and below', () {
    final cage = frame('cage');
    for (final joint in cage.joints) {
      expect(FrameLayout(cage).like(joint), hasLength(7));
    }
  });

  test('another section, or an angle that is out by more than a degree, is not alike', () {
    final id = ids('cage'), cage = frame('cage');
    final other = cage.state.withMemberSections(
        {id['ae']!: SectionChoice(SteelSection({...cage.state.sections.single.choice.section.json, 'name': 'SHS 40x40x3'}), null)}, (_) => 'all');
    final key = other.choiceOf(id['ae']!).section;
    final changed = FabricationAnswer({
      ...cage.json,
      'state': other.json,
      'members': [for (final m in cage.members) {...m.json, if (m.id == id['ae']) 'section': key}],
    });
    final far = changed.joints.firstWhere((j) => !j.memberIds.contains(id['ae']));
    expect(FrameLayout(changed).like(far), hasLength(5), reason: 'the two ends of the other section are left out');
    final near = changed.joints.firstWhere((j) => j.memberIds.contains(id['ae']));
    expect(FrameLayout(changed).like(near), hasLength(1));

    int leaning(double mm) {
      final bent = FabricationAnswer({
        ...cage.json,
        'members': [for (final m in cage.members) {...m.json, if (m.id == id['ae']) 'end': [mm, 700.0, 0.0]}],
      });
      return FrameLayout(bent).like(bent.joints.firstWhere((j) => !j.memberIds.contains(id['ae']))).length;
    }

    expect(leaning(8), 7, reason: 'two thirds of a degree');
    expect(leaning(20), 5, reason: 'more than a degree and a half');
  });

  test('a choice is made for the ones like it with their own ends and order, and taken back', () {
    final table = frame('table'), layout = FrameLayout(table);
    final corner = table.joints.first;
    final order = corner.order!.reversed.toList();
    final like = layout.like(corner);
    final state = FrameLayout.apply(table.state, corner, JointChoice.of(ends: corner.ends, kind: 'through', order: order, gap: 2), like);
    expect(state.joints, hasLength(4));
    for (final joint in table.joints) {
      final choice = state.choiceFor(joint.ends)!;
      expect(choice.ends.toSet(), joint.ends.toSet());
      expect(choice.order!.toSet(), joint.memberIds.toSet());
      expect(choice.gap, 2);
    }
    // Last in the order: the upright, at each.
    final id = ids('table');
    expect({for (final j in state.joints) j.order!.last}, {id['ae'], id['bf'], id['cg'], id['dh']});
  });

  test('two mitred and the third run into them: said by which one that is, and in the place of what was chosen for all three', () {
    final table = frame('table'), id = ids('table'), layout = FrameLayout(table);
    final corner = table.joints.firstWhere((j) => j.memberIds.contains(id['ae']));
    String endOf(String member) => corner.ends.firstWhere((e) => memberOfEnd(e) == member);
    final post = endOf(id['ae']!), rails = [for (final e in corner.ends) if (e != post) e];
    expect(layout.kindWords(corner, 'mitre', null, rails), 'Mitre, upright runs in');
    expect(layout.kindWords(corner, 'mitre', null, [post, endOf(id['ef']!)]), 'Mitre, along Z runs in');
    expect(layout.kindWords(corner, 'mitre', null, corner.ends), 'Mitre');

    final all = FrameLayout.apply(table.state, corner, JointChoice.of(ends: corner.ends, kind: 'open'), const []);
    expect(all.choiceFor(corner.ends)!.kind, 'open');
    final like = layout.like(corner);
    final two = FrameLayout.apply(all, corner, JointChoice.of(ends: rails, kind: 'mitre'), like);
    expect(two.joints, hasLength(4));
    for (final j in table.joints) {
      final choice = two.choiceFor(j.ends)!;
      expect(choice.kind, 'mitre');
      expect(choice.ends, hasLength(2));
      expect(choice.ends.map(memberOfEnd), isNot(contains(anyOf(id['ae'], id['bf'], id['cg'], id['dh']))));
    }
    expect(FrameLayout.apply(two, corner, JointChoice.of(ends: corner.ends, kind: 'mitre'), const []).choiceFor(corner.ends)!.ends, hasLength(3));
  });

  test('the server makes the corner as it was asked to', () {
    final changed = frame('changed');
    expect([for (final j in changed.joints) j.chosen], [true, false, false, false]);
    expect(changed.joints.first.order, changed.state.joints.single.order);
    expect(changed.members.every((m) => m.json['item'] == null), isTrue);
  });

  test('the ways are called by what they do there', () {
    final table = frame('table'), id = ids('table');
    final layout = FrameLayout(table);
    expect(layout.memberWords(id['ae']!), 'SHS 50x50x3, upright');
    expect(layout.memberWords(id['ef']!), 'SHS 50x50x3, level, along x');
    final two = FrameJoint({'ends': ['${id['ae']}:b', '${id['ef']}:a'], 'at': [0, 700, 0], 'kind': 'through', 'gap': 0.0});
    expect(layout.kindWords(two, 'through', [id['ae']!, id['ef']!]), 'Upright runs through');
    expect(layout.kindWords(two, 'through', [id['ef']!, id['ae']!]), 'Level runs through');
    expect(layout.kindWords(two, 'mitre'), 'Mitre');
    expect(layout.inLine(two), isFalse);
    expect(wayWords(vm.Vector3(1, 0, 1)), 'Level');
    expect(wayWords(vm.Vector3(1, 1, 0)), 'Sloping');
    expect(wayWords(vm.Vector3(0, 0, -3)), 'Level, along Z');
  });
}
