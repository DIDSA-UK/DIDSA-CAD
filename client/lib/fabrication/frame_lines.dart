import 'package:vector_math/vector_math.dart' as vm;

import '../viewport3d/selection_hit_test.dart';
import '../viewport3d/sketch_geometry_3d.dart';
import 'fabrication_state.dart';

/// The lines of the sketches in view that can be members, and which of them a tap means.
class FrameLines {
  /// [sketches]: by feature. [sketchIds]: of the 2D ones, by feature. [count2]: of every pattern in a sketch, by its id.
  FrameLines({required this.sketches, required this.sketchIds, required this.count2}) {
    sketches.forEach(_read);
  }

  final Map<String, SketchGeometry3D> sketches;
  final Map<String, String> sketchIds;
  final Map<String, int> count2;

  final Map<SelectionEntityRef, FrameLine> _byEntity = {};
  final Map<String, ({FrameLine line, vm.Vector3 a, vm.Vector3 b})> _byMember = {};

  static SelectionEntityRef entityOf(String featureId, String lineId) =>
      SelectionEntityRef(kind: SelectionEntityKind.sketchLine, sketchFeatureId: featureId, sketchEntityId: lineId);

  void _read(String featureId, SketchGeometry3D geometry) {
    final drawn = <(String, vm.Vector3, vm.Vector3)>[];
    for (final (i, (a, b)) in geometry.lineSegments.indexed) {
      final id = geometry.lineIds[i];
      if (geometry.constructionIds.contains(id)) continue;
      var standsFor = id;
      // A pattern's or mirror's copy that lies on another line is no member of its own: it goes by the other.
      if (id.contains('#')) {
        for (final (other, c, d) in drawn) {
          if (_near(a, c) && _near(b, d) || _near(a, d) && _near(b, c)) {
            standsFor = other;
            break;
          }
        }
      }
      final line = FrameLine.ofSketch(
        sketchFeatureId: featureId,
        sketchId: sketchIds[featureId],
        lineId: steadyLineId(standsFor, count2),
      );
      _byEntity[entityOf(featureId, id)] = line;
      if (standsFor == id) {
        drawn.add((id, a, b));
        _byMember[line.memberId] = (line: line, a: a, b: b);
      }
    }
  }

  /// 0.01 mm, as the server has it (`meetings.NEAR`), or a copy it leaves out would seem to be a member here.
  static bool _near(vm.Vector3 a, vm.Vector3 b) => a.distanceToSquared(b) <= 1e-4;

  /// Null for what is no line of a sketch in view that can be a member: a construction line, an arc.
  FrameLine? lineOf(SelectionEntityRef entity) => _byEntity[entity];

  /// The line of a sketch in view that is, or would be, the member [id]. Null for one on an edge.
  FrameLine? lineOfMember(String id) => _byMember[id]?.line;

  /// That line from its start to its end.
  (vm.Vector3, vm.Vector3)? segmentOfMember(String id) => switch (_byMember[id]) {
        final m? => (m.a, m.b),
        null => null,
      };

  /// The sketches that have a line for a member.
  late final List<String> sketchesWithLines = {for (final e in _byEntity.keys) e.sketchFeatureId}.toList();

  /// Every line of [featureId] that can be a member.
  Set<FrameLine> linesOf(String featureId) =>
      {for (final e in _byEntity.entries) if (e.key.sketchFeatureId == featureId) e.value};

  /// What lights up for [state]: its lines in view, and the edges it stands on; with [only], those of these members alone.
  Set<SelectionEntityRef> entitiesOf(FabricationState state, {Set<String>? only}) {
    final sources = state.sources;
    final taken = LinesTaken(sources);
    return {
      for (final e in _byEntity.entries)
        if (taken.takes(e.value) && (only == null || only.contains(e.value.memberId))) e.key,
      for (final s in sources)
        if (s.line?.edgeRef case final edge? when only == null || only.contains(memberIdOf(s.id)))
          SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: edge.bodyId, id: edge.index),
    };
  }
}
