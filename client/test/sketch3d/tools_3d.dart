import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/viewport3d/extrude_panel.dart';
import 'package:didsa_cad_client/viewport3d/picker_ribbon.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math_64.dart';

import 'part_hand.dart';

/// Lines for the tools to take: a up from the origin, b along y, c along x, d back to the origin, e from there along y.
Sketch3DState linesForTools() => Sketch3DState(
      points: [Sketch3DPoint('p', Vector3(0, 0, 50)), Sketch3DPoint('q', Vector3(0, 60, 50)), Sketch3DPoint('r', Vector3(40, 60, 50)), Sketch3DPoint('s', Vector3(0, 80, 0))],
      lines: const [Sketch3DLine('a', originId, 'p'), Sketch3DLine('b', 'p', 'q'), Sketch3DLine('c', 'q', 'r'), Sketch3DLine('d', 'q', originId), Sketch3DLine('e', originId, 's')],
    );

SelectionEntityRef lineOf(String sketch, String id) => SelectionEntityRef(kind: SelectionEntityKind.sketchLine, sketchFeatureId: sketch, sketchEntityId: id);

SelectionEntityRef pointOf(String sketch, String id) =>
    SelectionEntityRef(kind: SelectionEntityKind.sketchPoint, sketchFeatureId: sketch, sketchEntityId: id);

/// What the part holds before the tool, in this order: a box from [profile] (its [top] face), two sketches to loft between, a round one
/// around the origin, and the 3D sketch.
typedef Before = ({String profile, String body, int top, String low, String high});

/// The rows of the tree the tools below pick: the round sketch to sweep, and one of the box to turn.
const String roundRow = 'Sketch 4', boxRow = 'Sketch 1';

/// A feature that is made with an Origin axis or no guide, and is then edited to take a line of a 3D sketch.
class EditedTool {
  const EditedTool(this.row, this.path, this.field, this.line, this.body, {this.begin, this.guide = false});

  final String row, path, field, line;
  final Map<String, dynamic> Function(Before it) body;
  final Future<void> Function(PartHand p)? begin;
  final bool guide;

  Object wanted(String sketch) => guide
      ? [
          [
            {'sketch_3d_feature_id': sketch, 'sketch_3d_line_id': line},
          ],
        ]
      : {
          'sketch_3d_ref': {'feature_id': sketch, 'entity_type': 'line', 'entity_id': line},
        };

  /// Opens it, picks the line, keeps it, and opens it again. [stored] reads the feature.
  Future<void> run(PartHand p, String sketch, Future<Map<String, dynamic>> Function() stored) async {
    final tester = p.tester;
    Map<String, dynamic> set(Object? value) => {for (final e in (value as Map).entries) if (e.value != null) e.key as String: e.value};
    Future<Object?> now() async {
      final value = (await stored())[field];
      return guide ? [for (final g in value as List) [for (final r in g as List) set(r)]] : set(value);
    }

    Future<void> press(String label) async {
      final button = find.text(label).last;
      await tester.ensureVisible(button);
      await tester.tap(button);
      await p.settle();
    }

    await p.editRow(row);
    await begin?.call(p);
    await p.tapInView(sketch, line);
    expect(find.textContaining('3D sketch'), findsNothing);
    if (guide) await press('Done');
    await press('Confirm');
    await p.until(() => find.text('Confirm').evaluate().isEmpty);
    expect(await now(), wanted(sketch));

    await p.editRow(row);
    if (guide) {
      expect(find.text('Guide curves (1)'), findsOneWidget);
    } else {
      await begin?.call(p);
      expect(p.viewport.selectedEntities, contains(lineOf(sketch, line)));
      if (begin != null) await press('Stop picking');
    }
    await press('Cancel');
    await p.until(() => find.text('Confirm').evaluate().isEmpty);
    expect(await now(), wanted(sketch));
    expect(tester.takeException(), isNull);
  }
}

Future<void> _addGuide(PartHand p) async {
  for (final label in ['Guide curves', 'Add guide']) {
    await p.tester.ensureVisible(find.text(label));
    await p.settle();
    await p.tester.tap(find.text(label));
    await p.settle();
  }
}

Map<String, dynamic> _loft(Before it) => {
      'sections': [
        {'sketch_feature_id': it.low},
        {'sketch_feature_id': it.high},
      ],
    };

final List<EditedTool> editedTools = [
  EditedTool('Revolve 1', 'revolve-features', 'axis', 'e', (it) => {
        'sketch_feature_id': it.profile,
        'axis': {'fixed_axis': 'y'},
        'angle': 90,
        'mode': 'boss',
      }),
  EditedTool('Revolve Surface 1', 'revolve-surface-features', 'axis', 'e', (it) => {
        'sketch_feature_id': it.profile,
        'axis': {'fixed_axis': 'y'},
        'angle': 90,
      }),
  EditedTool('Extrude 2', 'extrude-features', 'direction_ref', 'd', (it) => {
        'sketch_feature_id': it.profile,
        'extrude_type': 'boss',
        'start_distance': 0,
        'end_distance': 5,
        'direction_ref': {'fixed_axis': 'z'},
      }, begin: (p) async {
    p.tester.widget<ExtrudePanel>(find.byType(ExtrudePanel)).onDirectionPickingChanged!(true);
    await p.settle();
  }),
  EditedTool('Pattern 1', 'pattern-features', 'direction_1', 'c', (it) => {
        'source_body_ids': [it.body],
        'direction_1': {'fixed_axis': 'y'},
        'count_1': 2,
        'spacing_1': 50,
      }),
  EditedTool('Pattern 1', 'pattern-features', 'axis', 'a', (it) => {
        'source_body_ids': [it.body],
        'pattern_type': 'circular',
        'axis': {'fixed_axis': 'x'},
        'count_angular': 3,
      }),
  EditedTool('Move Body 1', 'move-body-features', 'rotation_axis', 'a', (it) => {
        'body_id': it.body,
        'rotation_axis': {'fixed_axis': 'x'},
        'rotation_angle_degrees': 30,
      }),
  EditedTool('Move Face 1', 'move-face-features', 'direction_ref', 'a', (it) => {
        'face_refs': [
          {'body_id': it.body, 'shape_type': 'face', 'index': it.top},
        ],
        'direction_ref': {'fixed_axis': 'z'},
        'direction_distance': 5,
      }),
  EditedTool('Loft 1', 'loft-features', 'guide_curves', 'a', (it) => {..._loft(it), 'mode': 'boss'}, begin: _addGuide, guide: true),
  EditedTool('Loft Surface 1', 'loft-surface-features', 'guide_curves', 'a', _loft, begin: _addGuide, guide: true),
];

/// Through the Start menu.
Future<void> startTool(PartHand p, String name) async {
  await p.start();
  await p.tester.tap(find.byKey(const ValueKey('ribbon-tab-features')));
  await p.settle();
  final tile = find.byKey(ValueKey('start-tile-$name'));
  await p.tester.ensureVisible(tile);
  await p.tester.tap(tile);
  await p.settle();
}

/// Makes a Sweep, or a Swept Surface, of the round sketch along a, b and c.
Future<void> sweepAlong(PartHand p, String tool, String sketch) async {
  final tester = p.tester;
  await startTool(p, tool);
  await tester.tap(find.text(roundRow));
  await p.until(() => find.text('Path').evaluate().isNotEmpty);
  await p.tapInView(sketch, 'a');
  await p.tapInView(sketch, 'c');
  expect(find.textContaining("doesn't connect"), findsOneWidget, reason: 'as with lines of a 2D sketch');
  await p.tapInView(sketch, 'b');
  await p.tapInView(sketch, 'c');
  expect(p.viewport.selectedEntities, {for (final id in ['a', 'b', 'c']) lineOf(sketch, id)});
  // The last one again takes it off, and once more puts it back.
  await p.tapInView(sketch, 'c');
  expect(p.viewport.selectedEntities, hasLength(2));
  await p.tapInView(sketch, 'c');
  await tester.tap(find.byTooltip('Confirm'));
  await p.settle();
  await p.until(() => find.text('Confirm').evaluate().isNotEmpty);
  await tester.ensureVisible(find.text('Confirm'));
  await tester.tap(find.text('Confirm'));
  await p.until(() => find.text('Confirm').evaluate().isEmpty);
}

/// Makes a Plane through three points of the 3D sketch.
Future<void> planeThrough(PartHand p, String sketch) async {
  await startTool(p, 'Plane');
  await p.pick(lineOf(sketch, 'a'));
  expect(find.text('Plane does not take a line of a 3D sketch'), findsOneWidget);
  for (final id in ['p', 'q', 'r']) {
    await p.pick(pointOf(sketch, id));
  }
  await p.tester.tap(find.text('Create Plane (Three Points)'));
  await p.until(() => find.text('Confirm').evaluate().isNotEmpty);
  await p.tester.tap(find.text('Confirm'));
  await p.until(() => find.text('Confirm').evaluate().isEmpty);
}

/// Makes a Fill Surface in the triangle of a, b and d.
Future<void> fillBetween(PartHand p, String sketch) async {
  await startTool(p, 'Fill Surface');
  for (final id in ['a', 'b', 'd']) {
    await p.pick(lineOf(sketch, id));
  }
  await startTool(p, 'Fill Surface');
  expect(find.textContaining('3D Sketch 1'), findsWidgets);
  await p.tester.tap(find.text('Confirm'));
  await p.settle();
  await p.until(() => find.text('Confirm').evaluate().isEmpty);
}

/// Gives the 2D sketch in [row] the point r as its origin. Its X axis takes no 3D line.
Future<void> orientSketch(PartHand p, String row, String sketch) async {
  final tester = p.tester;
  await p.showTree();
  await tester.longPress(find.text(row));
  await p.settle();
  await tester.tap(find.byTooltip('More actions'));
  await p.settle();
  await tester.tap(find.text('Sketch Orientation'));
  await p.until(() => find.byKey(const ValueKey('sketch-orientation-pick-origin')).evaluate().isNotEmpty);
  await tester.tap(find.byKey(const ValueKey('sketch-orientation-pick-origin')));
  await p.settle();
  await p.pick(pointOf(sketch, 'r'));
  await p.until(() => find.byKey(const ValueKey('sketch-orientation-align')).evaluate().isNotEmpty);
  await tester.tap(find.byKey(const ValueKey('sketch-orientation-align')));
  await p.settle();
  await p.pick(lineOf(sketch, 'b'));
  expect(find.text('The X axis of a sketch does not take a line of a 3D sketch here'), findsOneWidget);
  // The message lies over its Cancel for a moment.
  tester.widget<PickerRibbon>(find.byType(PickerRibbon)).onCancel();
  await p.settle();
  await tester.tap(find.text('Done'));
  await p.settle();
}
