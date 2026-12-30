import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/viewport3d/reference_planes.dart';
import 'package:didsa_cad_client/viewport3d/selection_actions.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';

const _face0 = SelectionEntityRef(kind: SelectionEntityKind.face, id: 0);
const _edge0 = SelectionEntityRef(kind: SelectionEntityKind.edge, id: 0);
const _vertex0 = SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 0);
const _planeXy = SelectionEntityRef(
  kind: SelectionEntityKind.referencePlane,
  referencePlaneKind: ReferencePlaneKind.xy,
);
const _planeXz = SelectionEntityRef(
  kind: SelectionEntityKind.referencePlane,
  referencePlaneKind: ReferencePlaneKind.xz,
);
const _createPlane1 = SelectionEntityRef(
  kind: SelectionEntityKind.createPlane,
  planeFeatureId: 'plane-1',
);

void main() {
  group('contextActionsFor', () {
    test('empty selection offers no actions', () {
      expect(contextActionsFor(const {}), isEmpty);
    });

    test(
      'Prompt D: edges only (all on the same Body) offers a real, enabled Chamfer and Fillet',
      () {
        final actions = contextActionsFor({_edge0});
        expect(actions, [
          const SelectionContextAction('Chamfer', enabled: true),
          const SelectionContextAction('Fillet', enabled: true),
        ]);
      },
    );

    test(
      'C2: exactly one face alone offers a real, enabled Create Plane (offset-from-face), plus '
      'on-device feedback\'s New Sketch on Face, Chamfer, and Fillet shortcuts, plus (Direct '
      'Editing family) Delete Face and Move Face - all require solid only (Shell is body-first, '
      'never offered for a face selection)',
      () {
        final actions = contextActionsFor({_face0});
        expect(actions, [
          const SelectionContextAction('Create Plane', enabled: true),
          const SelectionContextAction('New Sketch on Face', enabled: true),
          const SelectionContextAction('Chamfer', enabled: true),
          const SelectionContextAction('Fillet', enabled: true),
          const SelectionContextAction('Delete Face', enabled: true),
          const SelectionContextAction('Move Face', enabled: true),
        ]);
      },
    );

    test(
      'V2: a lone curved face offers Chamfer/Fillet/Delete Face/Move Face/Wrap (all solid-only), not '
      'Create Plane/New Sketch on Face (planar-only)',
      () {
        final actions = contextActionsFor({_face0}, isFacePlanar: (bodyId, faceId) => false);
        expect(actions, [
          const SelectionContextAction('Chamfer', enabled: true),
          const SelectionContextAction('Fillet', enabled: true),
          const SelectionContextAction('Delete Face', enabled: true),
          const SelectionContextAction('Move Face', enabled: true),
          const SelectionContextAction('Wrap', enabled: true),
        ]);
      },
    );

    test(
      'Bug fix: a lone Surface face offers only Create Plane/New Sketch on Face, not Chamfer/Fillet',
      () {
        final actions = contextActionsFor({_face0}, isSolidBody: (bodyId) => false);
        expect(actions, [
          const SelectionContextAction('Create Plane', enabled: true),
          const SelectionContextAction('New Sketch on Face', enabled: true),
        ]);
      },
    );

    test('Bug fix: a lone curved Surface face offers nothing at all', () {
      final actions = contextActionsFor(
        {_face0},
        isFacePlanar: (bodyId, faceId) => false,
        isSolidBody: (bodyId) => false,
      );
      expect(actions, isEmpty);
    });

    test(
      'C3/V2: exactly two faces (same Body) offers a real, enabled Create Plane (Midplane) '
      'alongside Delete Face/Move Face',
      () {
        const face1 = SelectionEntityRef(kind: SelectionEntityKind.face, id: 1);
        final actions = contextActionsFor({_face0, face1});
        expect(actions, [
          const SelectionContextAction('Create Plane (Midplane)', enabled: true),
          const SelectionContextAction('Delete Face', enabled: true),
          const SelectionContextAction('Move Face', enabled: true),
        ]);
      },
    );

    test('V2: three faces (same Body) offers a real, enabled Delete Face/Move Face', () {
      const face1 = SelectionEntityRef(kind: SelectionEntityKind.face, id: 1);
      const face2 = SelectionEntityRef(kind: SelectionEntityKind.face, id: 2);
      final actions = contextActionsFor({_face0, face1, face2});
      expect(actions, [
        const SelectionContextAction('Delete Face', enabled: true),
        const SelectionContextAction('Move Face', enabled: true),
      ]);
    });

    test('V2: two faces spanning different Bodies offers Delete Face/Move Face disabled, with a reason', () {
      const face1 = SelectionEntityRef(kind: SelectionEntityKind.face, id: 1, bodyId: 'body-2');
      final actions = contextActionsFor({_face0, face1});
      expect(actions, [
        const SelectionContextAction('Create Plane (Midplane)', enabled: true),
        const SelectionContextAction(
          'Delete Face',
          disabledReason: 'Selected faces must all belong to the same Body',
        ),
        const SelectionContextAction(
          'Move Face',
          disabledReason: 'Selected faces must all belong to the same Body',
        ),
      ]);
    });

    test('V2: two faces on the same Body but a non-solid Surface offers Delete Face/Move Face disabled', () {
      const face1 = SelectionEntityRef(kind: SelectionEntityKind.face, id: 1);
      final actions = contextActionsFor({_face0, face1}, isSolidBody: (bodyId) => false);
      expect(actions, [
        const SelectionContextAction('Create Plane (Midplane)', enabled: true),
        const SelectionContextAction(
          'Delete Face',
          disabledReason: 'Selected faces must belong to a solid Body',
        ),
        const SelectionContextAction(
          'Move Face',
          disabledReason: 'Selected faces must belong to a solid Body',
        ),
      ]);
    });

    test('vertices only offers Create Plane', () {
      final actions = contextActionsFor({_vertex0});
      expect(actions, [const SelectionContextAction('Create Plane')]);
    });

    test(
      'C4: exactly one edge and one vertex offers a real, enabled Create Plane '
      '(Normal to Edge Through Vertex)',
      () {
        final actions = contextActionsFor({_edge0, _vertex0});
        expect(actions, [
          const SelectionContextAction('Create Plane (Normal to Edge Through Vertex)', enabled: true),
        ]);
      },
    );

    test(
      'C4: exactly one face and one vertex offers a real, enabled Create Plane '
      '(Parallel to Face Through Vertex)',
      () {
        final actions = contextActionsFor({_face0, _vertex0});
        expect(actions, [
          const SelectionContextAction('Create Plane (Parallel to Face Through Vertex)', enabled: true),
        ]);
      },
    );

    test('two edges + one vertex still offers only the disabled scaffolded normal-to-edge option', () {
      const edge1 = SelectionEntityRef(kind: SelectionEntityKind.edge, id: 1);
      final actions = contextActionsFor({_edge0, edge1, _vertex0});
      expect(actions, [const SelectionContextAction('Create Plane (Normal to Edge Through Vertex)')]);
      expect(actions.single.enabled, isFalse);
    });

    test('one edge + two vertices still offers only the disabled scaffolded normal-to-edge option', () {
      const vertex1 = SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 1);
      final actions = contextActionsFor({_edge0, _vertex0, vertex1});
      expect(actions, [const SelectionContextAction('Create Plane (Normal to Edge Through Vertex)')]);
      expect(actions.single.enabled, isFalse);
    });

    test('two faces + one vertex still offers only the disabled scaffolded parallel-to-face option', () {
      const face1 = SelectionEntityRef(kind: SelectionEntityKind.face, id: 1);
      final actions = contextActionsFor({_face0, face1, _vertex0});
      expect(actions, [const SelectionContextAction('Create Plane (Parallel to Face Through Vertex)')]);
      expect(actions.single.enabled, isFalse);
    });

    test('edges + faces offers the full operation set', () {
      final actions = contextActionsFor({_edge0, _face0});
      expect(actions, [
        const SelectionContextAction('Create Plane'),
        const SelectionContextAction('Chamfer'),
        const SelectionContextAction('Fillet'),
      ]);
    });

    test('edges + faces + vertices also offers the full operation set', () {
      final actions = contextActionsFor({_edge0, _face0, _vertex0});
      expect(actions, [
        const SelectionContextAction('Create Plane'),
        const SelectionContextAction('Chamfer'),
        const SelectionContextAction('Fillet'),
      ]);
    });

    test('every scaffolded action is disabled', () {
      final actions = contextActionsFor({_edge0, _face0, _vertex0});
      expect(actions.every((a) => !a.enabled), isTrue);
    });
  });

  group('C2: contextActionsFor with sketch Point/Line entities', () {
    const line = SelectionEntityRef(
      kind: SelectionEntityKind.sketchLine,
      sketchFeatureId: 'f1',
      sketchEntityId: 'line-1',
    );
    const endpointPoint = SelectionEntityRef(
      kind: SelectionEntityKind.sketchPoint,
      sketchFeatureId: 'f1',
      sketchEntityId: 'point-1',
    );
    const otherPoint = SelectionEntityRef(
      kind: SelectionEntityKind.sketchPoint,
      sketchFeatureId: 'f1',
      sketchEntityId: 'point-2',
    );
    const differentFeaturePoint = SelectionEntityRef(
      kind: SelectionEntityKind.sketchPoint,
      sketchFeatureId: 'f2',
      sketchEntityId: 'point-1',
    );

    bool alwaysTrue(String sketchFeatureId, String lineId, String pointId) => true;
    bool alwaysFalse(String sketchFeatureId, String lineId, String pointId) => false;

    test('a Line + its own endpoint Point offers a real, enabled Create Plane', () {
      final actions = contextActionsFor({line, endpointPoint}, isPointOnLine: alwaysTrue);
      expect(actions, [const SelectionContextAction('Create Plane', enabled: true)]);
    });

    test('a Line + a Point that is not its endpoint offers nothing', () {
      final actions = contextActionsFor({line, otherPoint}, isPointOnLine: alwaysFalse);
      expect(actions, isEmpty);
    });

    test('no isPointOnLine callback supplied defaults to not-an-endpoint (offers nothing)', () {
      final actions = contextActionsFor({line, endpointPoint});
      expect(actions, isEmpty);
    });

    test('a Line + a Point from a different Sketch Feature offers nothing, regardless of the checker', () {
      final actions = contextActionsFor({line, differentFeaturePoint}, isPointOnLine: alwaysTrue);
      expect(actions, isEmpty);
    });

    test('a lone Sketch Point offers nothing', () {
      expect(contextActionsFor({endpointPoint}, isPointOnLine: alwaysTrue), isEmpty);
    });

    test('a lone Sketch Line offers nothing', () {
      expect(contextActionsFor({line}, isPointOnLine: alwaysTrue), isEmpty);
    });

    test('two Sketch Points and a Line offers nothing (not exactly one of each)', () {
      final actions = contextActionsFor({line, endpointPoint, otherPoint}, isPointOnLine: alwaysTrue);
      expect(actions, isEmpty);
    });

    test('a Sketch entity mixed with a Body sub-shape offers nothing', () {
      final actions = contextActionsFor({line, endpointPoint, _face0}, isPointOnLine: alwaysTrue);
      expect(actions, isEmpty);
    });

    test('a Body mixed with a Sketch entity still suppresses everything', () {
      const body = SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b1');
      final actions = contextActionsFor({body, line}, isPointOnLine: alwaysTrue);
      expect(actions, isEmpty);
    });
  });

  group('on-device feedback ("point and curve" plane, normal to arc): contextActionsFor with sketch '
      'Point/Arc entities', () {
    const arc = SelectionEntityRef(
      kind: SelectionEntityKind.sketchArc,
      sketchFeatureId: 'f1',
      sketchEntityId: 'arc-1',
    );
    const endpointPoint = SelectionEntityRef(
      kind: SelectionEntityKind.sketchPoint,
      sketchFeatureId: 'f1',
      sketchEntityId: 'point-1',
    );
    const otherPoint = SelectionEntityRef(
      kind: SelectionEntityKind.sketchPoint,
      sketchFeatureId: 'f1',
      sketchEntityId: 'point-2',
    );
    const differentFeaturePoint = SelectionEntityRef(
      kind: SelectionEntityKind.sketchPoint,
      sketchFeatureId: 'f2',
      sketchEntityId: 'point-1',
    );
    const line = SelectionEntityRef(
      kind: SelectionEntityKind.sketchLine,
      sketchFeatureId: 'f1',
      sketchEntityId: 'line-1',
    );

    bool alwaysTrue(String sketchFeatureId, String arcId, String pointId) => true;
    bool alwaysFalse(String sketchFeatureId, String arcId, String pointId) => false;

    test('an Arc + its own endpoint Point offers a real, enabled Create Plane', () {
      final actions = contextActionsFor({arc, endpointPoint}, isPointOnArc: alwaysTrue);
      expect(actions, [const SelectionContextAction('Create Plane', enabled: true)]);
    });

    test('an Arc + a Point that is not its endpoint (e.g. its own centre) offers nothing', () {
      final actions = contextActionsFor({arc, otherPoint}, isPointOnArc: alwaysFalse);
      expect(actions, isEmpty);
    });

    test('no isPointOnArc callback supplied defaults to not-an-endpoint (offers nothing)', () {
      final actions = contextActionsFor({arc, endpointPoint});
      expect(actions, isEmpty);
    });

    test('an Arc + a Point from a different Sketch Feature offers nothing, regardless of the checker', () {
      final actions = contextActionsFor({arc, differentFeaturePoint}, isPointOnArc: alwaysTrue);
      expect(actions, isEmpty);
    });

    test('a lone Sketch Arc offers nothing', () {
      expect(contextActionsFor({arc}, isPointOnArc: alwaysTrue), isEmpty);
    });

    test('an Arc, a Line, and a Point together offers nothing (not exactly one Arc + one Point)', () {
      final actions =
          contextActionsFor({arc, line, endpointPoint}, isPointOnLine: alwaysTrue, isPointOnArc: alwaysTrue);
      expect(actions, isEmpty);
    });

    test('a Sketch Arc mixed with a Body sub-shape offers nothing', () {
      final actions = contextActionsFor({arc, endpointPoint, _face0}, isPointOnArc: alwaysTrue);
      expect(actions, isEmpty);
    });
  });

  group('Pattern/Mirror scoping Phase 1/2/6: contextActionsFor Mirror/Pattern', () {
    test('a lone Body offers a real, enabled Mirror and a real, enabled Pattern, plus Delete '
        'Body and (single-Body-only v1 scope) a real, enabled Scale and Move Body (Direct '
        'Editing family - no target-vs-tool ambiguity, unlike the still-removed Merge/Subtract/'
        'Common/Split, so it is safe to offer directly from this ambient table; the guided '
        '"Add > Feature > Combine" entries, and each Feature\'s own long-press context menu, '
        'remain the only entry points for Merge/Subtract/Common/Split)', () {
      const body = SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b1');
      final actions = contextActionsFor({body});
      expect(actions, [
        const SelectionContextAction('Mirror', enabled: true),
        const SelectionContextAction('Pattern', enabled: true),
        const SelectionContextAction('Delete Body', enabled: true),
        const SelectionContextAction('Scale', enabled: true),
        const SelectionContextAction('Move Body', enabled: true),
        const SelectionContextAction('Shell', enabled: true),
      ]);
    });

    test('Shell (body-first): a lone Surface body offers Shell disabled, with a reason', () {
      const body = SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b1');
      final actions = contextActionsFor({body}, isSolidBody: (bodyId) => false);
      expect(
        actions.last,
        const SelectionContextAction('Shell', disabledReason: 'Only a solid body can be shelled'),
      );
    });

    test(
        'Phase 6: two or more Bodies together still offer Mirror and Pattern (Pattern widened '
        'from exactly-one-Body to 1+, mirroring Mirror), plus Delete Body for the whole '
        'selection - no Merge/Subtract/Common ambient entry either, same reasoning as the '
        'lone-Body case above; Scale and Move Body are each disabled with a reason for 2+ '
        'Bodies (v1 is single-Body only for both)', () {
      const bodyA = SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b1');
      const bodyB = SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b2');
      const bodyC = SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b3');
      final twoBodies = contextActionsFor({bodyA, bodyB});
      final threeBodies = contextActionsFor({bodyA, bodyB, bodyC});
      for (final actions in [twoBodies, threeBodies]) {
        expect(actions, [
          const SelectionContextAction('Mirror', enabled: true),
          const SelectionContextAction('Pattern', enabled: true),
          const SelectionContextAction('Delete Body', enabled: true),
          const SelectionContextAction(
            'Scale',
            disabledReason: 'Select exactly one body to scale',
          ),
          const SelectionContextAction(
            'Move Body',
            disabledReason: 'Select exactly one body to move',
          ),
          const SelectionContextAction(
            'Shell',
            disabledReason: 'Select exactly one body to shell',
          ),
        ]);
      }
    });

    test('a Body mixed with a Body sub-shape still suppresses everything', () {
      const body = SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b1');
      final actions = contextActionsFor({body, _face0});
      expect(actions, isEmpty);
    });
  });

  group('C4: contextActionsFor Three Points', () {
    const vertex1 = SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 1);
    const vertex2 = SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 2);
    const point1 = SelectionEntityRef(
      kind: SelectionEntityKind.sketchPoint,
      sketchFeatureId: 'f1',
      sketchEntityId: 'point-1',
    );
    const point2 = SelectionEntityRef(
      kind: SelectionEntityKind.sketchPoint,
      sketchFeatureId: 'f1',
      sketchEntityId: 'point-2',
    );

    test('three Body Vertices offers a real, enabled Create Plane (Three Points)', () {
      final actions = contextActionsFor({_vertex0, vertex1, vertex2});
      expect(actions, [const SelectionContextAction('Create Plane (Three Points)', enabled: true)]);
    });

    test('three Sketch Points offers a real, enabled Create Plane (Three Points)', () {
      const point3 = SelectionEntityRef(
        kind: SelectionEntityKind.sketchPoint,
        sketchFeatureId: 'f1',
        sketchEntityId: 'point-3',
      );
      final actions = contextActionsFor({point1, point2, point3});
      expect(actions, [const SelectionContextAction('Create Plane (Three Points)', enabled: true)]);
    });

    test('a mix of Body Vertices and Sketch Points (still exactly three) offers Three Points too', () {
      final actions = contextActionsFor({_vertex0, vertex1, point1});
      expect(actions, [const SelectionContextAction('Create Plane (Three Points)', enabled: true)]);
    });

    test('two points (not three) offers nothing for the vertex case', () {
      final actions = contextActionsFor({_vertex0, vertex1});
      expect(actions, [const SelectionContextAction('Create Plane')]);
      expect(actions.single.enabled, isFalse);
    });

    test('four points (not exactly three) offers nothing for the all-vertex case', () {
      const vertex3 = SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 3);
      final actions = contextActionsFor({_vertex0, vertex1, vertex2, vertex3});
      expect(actions, [const SelectionContextAction('Create Plane')]);
      expect(actions.single.enabled, isFalse);
    });

    test('three points plus an unrelated face offers nothing', () {
      final actions = contextActionsFor({_vertex0, vertex1, point1, _face0});
      expect(actions, isEmpty);
    });
  });

  group('C5: contextActionsFor with referencePlane/createPlane entities', () {
    test('a lone fixed reference plane offers a real, enabled Create Plane (offset) and New Sketch', () {
      final actions = contextActionsFor({_planeXy});
      expect(actions, [
        const SelectionContextAction('Create Plane', enabled: true),
        const SelectionContextAction('New Sketch', enabled: true),
      ]);
    });

    test('a lone existing Plane offers a real, enabled Create Plane (offset) and New Sketch', () {
      final actions = contextActionsFor({_createPlane1});
      expect(actions, [
        const SelectionContextAction('Create Plane', enabled: true),
        const SelectionContextAction('New Sketch', enabled: true),
      ]);
    });

    test('two fixed reference planes offers a real, enabled Create Plane (Midplane)', () {
      final actions = contextActionsFor({_planeXy, _planeXz});
      expect(actions, [const SelectionContextAction('Create Plane (Midplane)', enabled: true)]);
    });

    test('a fixed reference plane + a Body face offers a real, enabled Create Plane (Midplane)', () {
      final actions = contextActionsFor({_planeXy, _face0});
      expect(actions, [const SelectionContextAction('Create Plane (Midplane)', enabled: true)]);
    });

    test('a fixed reference plane + an existing Plane offers a real, enabled Create Plane (Midplane)', () {
      final actions = contextActionsFor({_planeXy, _createPlane1});
      expect(actions, [const SelectionContextAction('Create Plane (Midplane)', enabled: true)]);
    });

    test(
      'a fixed reference plane + one Vertex offers a real, enabled Create Plane '
      '(Parallel to Face Through Vertex)',
      () {
        final actions = contextActionsFor({_planeXy, _vertex0});
        expect(actions, [
          const SelectionContextAction('Create Plane (Parallel to Face Through Vertex)', enabled: true),
        ]);
      },
    );

    test('a fixed reference plane mixed with an Edge falls through to the full operation set', () {
      // A plane never composes with Chamfer/Fillet - this only exercises
      // that `hasFace`/`hasEdge` (the Chamfer/Fillet gate) stay strictly
      // Body-only and are unaffected by a plane-like entity also being
      // present, same as they already are for a plain face + edge.
      final actions = contextActionsFor({_planeXy, _edge0, _face0});
      expect(actions, [
        const SelectionContextAction('Create Plane'),
        const SelectionContextAction('Chamfer'),
        const SelectionContextAction('Fillet'),
      ]);
    });
  });

  group('Prompt D: contextActionsFor Fillet/Chamfer edge selection', () {
    const edge1SameBody = SelectionEntityRef(kind: SelectionEntityKind.edge, id: 1);
    const edgeOtherBody = SelectionEntityRef(
      kind: SelectionEntityKind.edge,
      id: 0,
      bodyId: 'body-2',
    );

    test('multiple edges on the same Body offers a real, enabled Chamfer and Fillet', () {
      final actions = contextActionsFor({_edge0, edge1SameBody});
      expect(actions, [
        const SelectionContextAction('Chamfer', enabled: true),
        const SelectionContextAction('Fillet', enabled: true),
      ]);
    });

    test('edges spanning two different Bodies offers Chamfer/Fillet disabled, with a reason', () {
      final actions = contextActionsFor({_edge0, edgeOtherBody});
      const reason = 'Selected edges must all belong to the same Body';
      expect(actions, [
        const SelectionContextAction('Chamfer', disabledReason: reason),
        const SelectionContextAction('Fillet', disabledReason: reason),
      ]);
      expect(actions.every((a) => !a.enabled), isTrue);
    });

    test('a same-Body edge selection has no disabledReason set', () {
      final actions = contextActionsFor({_edge0, edge1SameBody});
      expect(actions.every((a) => a.disabledReason == null), isTrue);
    });
  });

  group('a plane square to a line (the server lists plane.square_to_line)', () {
    SelectionEntityRef of(SelectionEntityKind kind, [String sketch = 'sketch-a', String entity = 'e']) =>
        SelectionEntityRef(kind: kind, bodyId: 'body', id: 1, sketchFeatureId: sketch, sketchEntityId: entity);
    const plane = SelectionContextAction('Create Plane', enabled: true);

    test('a line, an arc, a spline or a curve alone offers Create Plane; an edge alone keeps Chamfer and Fillet', () {
      for (final kind in [
        SelectionEntityKind.sketchLine,
        SelectionEntityKind.sketchArc,
        SelectionEntityKind.sketchSpline,
        SelectionEntityKind.curveFeature,
      ]) {
        expect(contextActionsFor({of(kind)}, squareToLine: true), [plane], reason: '$kind');
      }
      expect(contextActionsFor({of(SelectionEntityKind.edge)}, squareToLine: true), const [
        plane,
        SelectionContextAction('Chamfer', enabled: true),
        SelectionContextAction('Fillet', enabled: true),
      ]);
    });

    test('with any point, from any sketch, it offers Create Plane', () {
      for (final line in [SelectionEntityKind.sketchLine, SelectionEntityKind.sketchArc, SelectionEntityKind.edge]) {
        for (final point in [SelectionEntityKind.sketchPoint, SelectionEntityKind.vertex, SelectionEntityKind.originPoint]) {
          expect(contextActionsFor({of(line), of(point, 'sketch-b', 'p')}, squareToLine: true), [plane], reason: '$line, $point');
        }
      }
    });

    test('what is not one line and at most one point stays as it was', () {
      final three = {
        of(SelectionEntityKind.sketchPoint, 's', 'a'),
        of(SelectionEntityKind.sketchPoint, 's', 'b'),
        of(SelectionEntityKind.sketchPoint, 's', 'c'),
      };
      expect(contextActionsFor(three, squareToLine: true), const [SelectionContextAction('Create Plane (Three Points)', enabled: true)]);
      expect(contextActionsFor({of(SelectionEntityKind.sketchPoint)}, squareToLine: true), isEmpty);
      final circle = {of(SelectionEntityKind.sketchCircle)};
      expect(contextActionsFor(circle, squareToLine: true), contextActionsFor(circle));
      expect(
        contextActionsFor({of(SelectionEntityKind.sketchLine, 's', 'a'), of(SelectionEntityKind.sketchLine, 's', 'b')}, squareToLine: true),
        isEmpty,
      );
    });

    test('without it, a line alone offers nothing and an edge alone no plane', () {
      expect(contextActionsFor({of(SelectionEntityKind.sketchLine)}), isEmpty);
      expect(contextActionsFor({of(SelectionEntityKind.edge)}).map((a) => a.label), ['Chamfer', 'Fillet']);
    });
  });
}
