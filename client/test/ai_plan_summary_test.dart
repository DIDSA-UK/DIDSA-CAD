import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/ai/ai_plan.dart';
import 'package:didsa_cad_client/ai/ai_plan_summary.dart';

/// AI Modelling workstream 2: [summarizeAiPlan]'s literal-value rendering -
/// a hard requirement from `03-structured-plan-schema.md`'s "Spike
/// findings" section, not a nice-to-have: a real, reproduced LLM
/// hallucination silently changed a stated `end_distance` from 5mm to
/// 40mm past every structural/referential check workstream 5's validator
/// runs. Schema/referential validity does not imply dimensional
/// correctness - a human skimming real numbers next to what they just
/// typed is the one layer that would have caught it, so this summary must
/// show literal values ("Extrude 0->10mm"), never just step *types*
/// ("Extrude").
void main() {
  AiGenerationPlan lockedExamplePlan() => AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 60, 'y': 0},
          {'local_id': 'p3', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 60, 'y': 40},
          {'local_id': 'p4', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 40},
          {
            'local_id': 'r1',
            'kind': 'sketch_rectangle',
            'sketch_feature_id': 'sk1',
            'corner_point_ids': ['p1', 'p2', 'p3', 'p4'],
          },
          {
            'local_id': 'f1',
            'kind': 'extrude',
            'sketch_feature_id': 'sk1',
            'extrude_type': 'boss',
            'start_distance': 0,
            'end_distance': 10,
          },
          {
            'local_id': 'f2',
            'kind': 'fillet',
            'edges': {'selector': 'top_face_edges', 'of': 'f1'},
            'radius': 5,
          },
        ],
      });

  test('sketch_point steps are omitted from the summary (they are pure inputs)', () {
    final summary = summarizeAiPlan(lockedExamplePlan());
    expect(summary, hasLength(4)); // sketch, rectangle, extrude, fillet - not the 4 points
  });

  test('resolves a sketch_rectangle to its own literal width x height, derived from its corner points', () {
    final summary = summarizeAiPlan(lockedExamplePlan());
    expect(summary[1], 'Rectangle 60×40mm');
  });

  test('shows an extrude step\'s literal start/end distances, not just its type', () {
    final summary = summarizeAiPlan(lockedExamplePlan());
    expect(summary[2], contains('0'));
    expect(summary[2], contains('10'));
    expect(summary[2], contains('mm'));
    expect(summary[2], isNot('Extrude')); // must not degrade to a bare type name
  });

  test('the spike-1 hallucination case: a wrong end_distance is visibly different from the correct one', () {
    Map<String, dynamic> planWithEndDistance(num endDistance) => {
          'version': 1,
          'steps': [
            {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
            {
              'local_id': 'f1',
              'kind': 'extrude',
              'sketch_feature_id': 'sk1',
              'extrude_type': 'boss',
              'start_distance': 0,
              'end_distance': endDistance,
            },
          ],
        };

    final correct = summarizeAiPlan(AiGenerationPlan.fromJson(planWithEndDistance(5)))[1];
    final hallucinated = summarizeAiPlan(AiGenerationPlan.fromJson(planWithEndDistance(40)))[1];

    expect(correct, 'Extrude 0→5mm (boss)');
    expect(hallucinated, 'Extrude 0→40mm (boss)');
    expect(correct, isNot(hallucinated));
  });

  test('fillet summary shows the selector and literal radius', () {
    final summary = summarizeAiPlan(lockedExamplePlan());
    expect(summary[3], contains('top face edges'));
    expect(summary[3], contains('5mm'));
  });

  /// Real-world case: a cut extrude with an empty/missing `target_body_ids`
  /// fails backend validation (`invalid_step_payload`, "cut requires at
  /// least one target_body_ids entry") but previously read identically to a
  /// well-formed cut in the plan panel - "Extrude 0→50mm (cut)" either way.
  /// A human proofreading the plan before Generate had no way to spot the
  /// gap; this must be visible in the summary itself.
  test('a cut extrude with no target_body_ids visibly flags the missing target', () {
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
        {
          'local_id': 'f1',
          'kind': 'extrude',
          'sketch_feature_id': 'sk1',
          'extrude_type': 'cut',
          'start_distance': 0,
          'end_distance': 50,
        },
      ],
    });

    final summary = summarizeAiPlan(plan)[1];
    expect(summary, contains('no body specified'));
  });

  test('a cut extrude with target_body_ids shows which body it cuts into', () {
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
        {
          'local_id': 'f1',
          'kind': 'extrude',
          'sketch_feature_id': 'sk1',
          'extrude_type': 'cut',
          'start_distance': 0,
          'end_distance': 50,
          'target_body_ids': ['ext1'],
        },
      ],
    });

    final summary = summarizeAiPlan(plan)[1];
    expect(summary, contains('into ext1'));
  });

  test('sketch step names its fixed plane literally', () {
    final summary = summarizeAiPlan(lockedExamplePlan());
    expect(summary[0], 'New Sketch on XY');
  });

  test('falls back to a corner-count description when a rectangle\'s points cannot be resolved', () {
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
        {
          'local_id': 'r1',
          'kind': 'sketch_rectangle',
          'sketch_feature_id': 'sk1',
          'corner_point_ids': ['missing1', 'missing2', 'missing3', 'missing4'],
        },
      ],
    });
    final summary = summarizeAiPlan(plan);
    expect(summary[1], 'Rectangle (4 corners)');
  });

  test('gear_request shows its literal carried parameters', () {
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {'local_id': 'g1', 'kind': 'gear_request', 'module': 2, 'tooth_count': 20},
      ],
    });
    final summary = summarizeAiPlan(plan);
    expect(summary.single, contains('module=2'));
    expect(summary.single, contains('tooth_count=20'));
  });

  test('mate summary shows its type and the two referenced occurrence ids', () {
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {
          'local_id': 'mate1',
          'kind': 'mate',
          'type': 'coincident',
          'references': [
            {
              'occurrence_id': 'existing:occ-a',
              'subshape_ref': {'body_id': 'b1', 'shape_type': 'face', 'index': 0},
            },
            {
              'occurrence_id': 'existing:occ-b',
              'subshape_ref': {'body_id': 'b1', 'shape_type': 'face', 'index': 0},
            },
          ],
        },
      ],
    });
    final summary = summarizeAiPlan(plan);
    expect(summary.single, contains('coincident'));
    expect(summary.single, contains('existing:occ-a'));
    expect(summary.single, contains('existing:occ-b'));
  });

  test('move_component/hide_component/isolate_component summaries name their literal occurrence_id', () {
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {'local_id': 'mv1', 'kind': 'move_component', 'occurrence_id': 'existing:occ-a'},
        {'local_id': 'h1', 'kind': 'hide_component', 'occurrence_id': 'existing:occ-b'},
        {'local_id': 'i1', 'kind': 'isolate_component', 'occurrence_id': 'existing:occ-c'},
      ],
    });
    final summary = summarizeAiPlan(plan);
    expect(summary[0], contains('Move Component'));
    expect(summary[0], contains('existing:occ-a'));
    expect(summary[1], contains('Hide Component'));
    expect(summary[1], contains('existing:occ-b'));
    expect(summary[2], contains('Isolate Component'));
    expect(summary[2], contains('existing:occ-c'));
  });

  test('pattern_component summary shows its type, count, and source occurrence ids', () {
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {
          'local_id': 'p1',
          'kind': 'pattern_component',
          'source_occurrence_ids': ['existing:occ-a'],
          'pattern_type': 'linear',
          'count': 4,
        },
        {
          'local_id': 'p2',
          'kind': 'pattern_component',
          'source_occurrence_ids': ['existing:occ-b', 'existing:occ-c'],
          'pattern_type': 'circular',
          'count_angular': 6,
        },
      ],
    });
    final summary = summarizeAiPlan(plan);
    expect(summary[0], contains('Linear'));
    expect(summary[0], contains('×4'));
    expect(summary[0], contains('existing:occ-a'));
    expect(summary[1], contains('Circular'));
    expect(summary[1], contains('×6'));
    expect(summary[1], contains('existing:occ-b'));
    expect(summary[1], contains('existing:occ-c'));
  });

  test('add_component summary shows its relative_path', () {
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {'local_id': 'ac1', 'kind': 'add_component', 'relative_path': 'parts/bracket.DIDSAprt'},
      ],
    });
    final summary = summarizeAiPlan(plan);
    expect(summary.single, contains('Add Component'));
    expect(summary.single, contains('parts/bracket.DIDSAprt'));
  });

  test('origin scope O3b: the summary names the Origin axis and the origin point a step uses', () {
    final origin = {'fixed_point': 'origin'};
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {'local_id': 'rv', 'kind': 'revolve', 'sketch_feature_id': 'sk', 'axis': {'fixed_axis': 'z'}, 'angle': 360, 'mode': 'boss'},
        {'local_id': 'pt', 'kind': 'pattern', 'source_body_ids': ['f'], 'pattern_type': 'circular', 'axis': {'fixed_axis': 'z'}, 'count_angular': 6},
        {'local_id': 'mv', 'kind': 'move_body', 'body_id': 'f', 'rotation_axis': {'fixed_axis': 'x'}, 'rotation_angle_degrees': 45},
        {'local_id': 'pl', 'kind': 'create_plane', 'plane_type': 'three_points', 'point_refs': [origin, 'a', 'b']},
        {
          'local_id': 'm1',
          'kind': 'mate',
          'type': 'coincident',
          'references': [
            {'occurrence_id': 'existing:a', 'point_ref': origin},
            {'occurrence_id': '', 'axis_ref': {'fixed_axis': 'y'}},
          ],
        },
      ],
    });
    final summary = summarizeAiPlan(plan);
    expect(summary[0], 'Revolve 360° about Z axis (boss)');
    expect(summary[1], contains('about Z axis'));
    expect(summary[2], 'Move f about X axis');
    expect(summary[3], 'Create Plane (three_points, through the origin)');
    expect(summary[4], 'Mate (coincident) existing:a (origin point) ↔  (Y axis)');
  });
}
