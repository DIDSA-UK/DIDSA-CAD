import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/viewport3d/assembly_hover_link.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';

/// X4 (`docs/assembly-tree-overhaul-scope.md` 13.6): C4-7 (a mate row lights its own faces), F4 (no hover overlay on a selected entity) and
/// C10-4 (a hover hit kept from before the pointer left is dropped when it comes back elsewhere), as pure rules. The viewport's own drawing
/// of them needs a GPU (`part_viewport_test.dart`).

MateEntityRefDto _face(String occurrence, int index, {String shape = 'face'}) => MateEntityRefDto(
      occurrenceId: occurrence,
      subshapeRef: SubShapeRefDto(bodyId: 'body-$occurrence', shapeType: shape, index: index),
    );

MateDto _mate(List<MateEntityRefDto> references, {List<String> lost = const []}) =>
    MateDto(id: 'm1', type: 'coincident', references: references, lostReferences: lost);

List<String> _full(List<String> path) => ['root', ...path];

Set<String> _keys(Iterable<List<String>> paths) => {for (final p in paths) _full(p).join('/')};

SelectionEntityRef _entity(SelectionEntityKind kind, String occurrence, int id) =>
    SelectionEntityRef(kind: kind, bodyId: 'body-${occurrence.split('/').last}', id: id, occurrenceId: occurrence);

void main() {
  group('mateHoverLight (C4-7)', () {
    test('each sub-shape reference lights exactly that: the owner level, then the reference\'s own path, then the tree root', () {
      final light = mateHoverLight(
        _mate([_face('c1', 1), _face('c2/p', 2, shape: 'edge')]),
        owner: ['asm-2'],
        fullPath: _full,
        instanceKeysUnder: _keys,
      );
      expect(light.entities, {
        _entity(SelectionEntityKind.face, 'root/asm-2/c1', 1),
        const SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: 'body-c2/p', id: 2, occurrenceId: 'root/asm-2/c2/p'),
      });
      expect(light.instanceKeys, isEmpty);
    });

    test('a reference with no sub-shape, or a lost one, lights its component instead', () {
      final light = mateHoverLight(
        _mate([_face('c1', 1), _face('c2', 2)], lost: ['references[0].subshape_ref']),
        owner: const [],
        fullPath: _full,
        instanceKeysUnder: _keys,
      );
      expect(light.entities, {_entity(SelectionEntityKind.face, 'root/c2', 2)});
      expect(light.instanceKeys, {'root/c1'});

      final planes = mateHoverLight(
        _mate([const MateEntityRefDto(occurrenceId: 'c1'), _face('c2', 2)]),
        owner: const [],
        fullPath: _full,
        instanceKeysUnder: _keys,
      );
      expect(planes.instanceKeys, {'root/c1'}, reason: 'a plane or point side has no face to light');
    });

    test('an empty occurrence is the owner\'s own geometry: "" at the top level, the owner\'s placement below it', () {
      final top = mateHoverLight(_mate([_face('', 1), _face('c2', 2)]), owner: const [], fullPath: _full, instanceKeysUnder: _keys);
      expect(top.entities.map((e) => e.occurrenceId), containsAll(['', 'root/c2']));
      final nested = mateHoverLight(_mate([_face('', 1), _face('c2', 2)]), owner: ['asm-1'], fullPath: _full, instanceKeysUnder: _keys);
      expect(nested.entities.map((e) => e.occurrenceId), containsAll(['root/asm-1', 'root/asm-1/c2']));
    });

    test('a pattern copy\'s reference lights its source component when it has no sub-shape', () {
      final light = mateHoverLight(
        _mate([const MateEntityRefDto(occurrenceId: 'a#pattern:p:1'), _face('c2', 2)]),
        owner: const [],
        fullPath: _full,
        instanceKeysUnder: _keys,
      );
      expect(light.instanceKeys, {'root/a'});
    });
  });

  group('hoverOverlayWanted (F4)', () {
    test('no overlay on a selected entity, one on any other', () {
      final a = _entity(SelectionEntityKind.face, 'o', 1);
      final b = _entity(SelectionEntityKind.face, 'o', 2);
      expect(hoverOverlayWanted(a, {a}), isFalse);
      expect(hoverOverlayWanted(a, {b}), isTrue);
      expect(hoverOverlayWanted(a, const {}), isTrue);
      expect(hoverOverlayWanted(_entity(SelectionEntityKind.face, 'p', 1), {a}), isTrue, reason: 'the same face index on another placement is another entity');
    });
  });

  group('hoverHitSurvivesEnter (C10-4)', () {
    test('the hit holds only when the pointer comes back where it left', () {
      expect(hoverHitSurvivesEnter(exitedAt: const Offset(100, 100), enteredAt: const Offset(100, 100)), isTrue);
      expect(hoverHitSurvivesEnter(exitedAt: const Offset(100, 100), enteredAt: const Offset(100.5, 100)), isTrue);
      expect(hoverHitSurvivesEnter(exitedAt: const Offset(100, 100), enteredAt: const Offset(160, 100)), isFalse, reason: 'moved while a menu covered it');
      expect(hoverHitSurvivesEnter(exitedAt: null, enteredAt: const Offset(5, 5)), isTrue, reason: 'no position to compare: keep');
    });
  });
}
