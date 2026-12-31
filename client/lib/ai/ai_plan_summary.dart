import 'dart:math';

import 'ai_plan.dart';

/// AI Modelling workstream 2's Review & Generate summary
/// (`02-scoping-conversation.md`'s "Plan-review handoff" section) - a
/// human-readable line per plan step, derived from the plan data rather
/// than raw JSON. Deliberately shows **literal step values**
/// ("Extrude 0->10mm", not just "Extrude") rather than only step *types* -
/// a hard requirement carried over from `03-structured-plan-schema.md`'s
/// "Spike findings" section: a real, reproduced LLM hallucination silently
/// changed a stated `end_distance` from 5mm to 40mm past every structural/
/// referential check workstream 5's validator runs, and a human skimming
/// real numbers next to what they just typed is the one layer that would
/// have caught it before it touched a real Part.
///
/// `sketch_point` steps are skipped in the returned list - they carry no
/// shape of their own, only inputs other steps (rectangles, lines, circles)
/// resolve back to for their own literal values below.
List<String> summarizeAiPlan(AiGenerationPlan plan) {
  return plan.steps.where((s) => s is! AiSketchPointStep).map((s) => _summarizeStep(plan, s)).toList();
}

typedef _Point = ({double x, double y});

_Point? _pointXY(AiGenerationPlan plan, String? localId) {
  if (localId == null) return null;
  final step = plan.stepById(localId);
  return step is AiSketchPointStep ? (x: step.x, y: step.y) : null;
}

double _distance(_Point a, _Point b) => sqrt(pow(b.x - a.x, 2) + pow(b.y - a.y, 2));

String _fmt(double v) {
  if (v == v.roundToDouble()) return v.toStringAsFixed(0);
  var s = v.toStringAsFixed(2);
  s = s.replaceFirst(RegExp(r'0+$'), '');
  s = s.replaceFirst(RegExp(r'\.$'), '');
  return s;
}

String _fmtPoint(_Point p) => '(${_fmt(p.x)},${_fmt(p.y)})';

String _summarizeStep(AiGenerationPlan plan, AiPlanStep step) {
  switch (step) {
    case AiSketchStep():
      if (step.plane != null) return 'New Sketch on ${step.plane!.wireValue}';
      if (step.planeFeatureId != null) return 'New Sketch on Plane #${step.planeFeatureId}';
      return 'New Sketch';

    case AiSketchPointStep():
      return 'Point ${_fmtPoint((x: step.x, y: step.y))}';

    case AiSketchLineStep():
      final start = _pointXY(plan, step.startPointId);
      final end = _pointXY(plan, step.endPointId);
      if (start != null && end != null) return 'Line ${_fmtPoint(start)} → ${_fmtPoint(end)}';
      if (step.length != null && step.angle != null) return 'Line ${_fmt(step.length!)}mm @ ${_fmt(step.angle!)}°';
      return 'Line';

    case AiSketchCircleStep():
      final center = _pointXY(plan, step.centerPointId);
      final radiusPoint = _pointXY(plan, step.radiusPointId);
      final radius = step.radius ?? (center != null && radiusPoint != null ? _distance(center, radiusPoint) : null);
      final radiusText = radius == null ? '' : ' r=${_fmt(radius)}mm';
      return center == null ? 'Circle$radiusText' : 'Circle$radiusText at ${_fmtPoint(center)}';

    case AiSketchArcStep():
      final center = _pointXY(plan, step.centerPointId);
      final start = _pointXY(plan, step.startPointId);
      final radius = center != null && start != null ? _distance(center, start) : null;
      final radiusText = radius == null ? '' : ' r=${_fmt(radius)}mm';
      final at = center == null ? '' : ' at ${_fmtPoint(center)}';
      final endText = step.endAngle == null ? '' : ' → ${_fmt(step.endAngle!)}°';
      return 'Arc$radiusText$at$endText';

    case AiSketchEllipseStep():
      final center = _pointXY(plan, step.centerPointId);
      final majorPoint = _pointXY(plan, step.majorPointId);
      final majorRadius = step.majorRadius ?? (center != null && majorPoint != null ? _distance(center, majorPoint) : null);
      final majorText = majorRadius == null ? '?' : _fmt(majorRadius);
      return 'Ellipse major=${majorText}mm minor=${_fmt(step.minorRadius)}mm';

    case AiSketchPolygonStep():
      final center = _pointXY(plan, step.centerPointId);
      return center == null ? '${step.sides}-sided Polygon' : '${step.sides}-sided Polygon at ${_fmtPoint(center)}';

    case AiSketchSlotStep():
      final c1 = _pointXY(plan, step.center1PointId);
      final c2 = _pointXY(plan, step.center2PointId);
      if (c1 != null && c2 != null) return 'Slot r=${_fmt(step.radius)}mm between ${_fmtPoint(c1)} and ${_fmtPoint(c2)}';
      return 'Slot r=${_fmt(step.radius)}mm';

    case AiSketchRectangleStep():
      final corners = step.cornerPointIds.map((id) => _pointXY(plan, id)).whereType<_Point>().toList();
      if (corners.length == step.cornerPointIds.length && corners.isNotEmpty) {
        final xs = corners.map((p) => p.x);
        final ys = corners.map((p) => p.y);
        final width = xs.reduce(max) - xs.reduce(min);
        final height = ys.reduce(max) - ys.reduce(min);
        return 'Rectangle ${_fmt(width)}×${_fmt(height)}mm';
      }
      return 'Rectangle (${step.cornerPointIds.length} corners)';

    case AiExtrudeStep():
      final cutSuffix = step.extrudeType == AiExtrudeType.cut ? _cutTargetSuffix(step.targetBodyIds) : '';
      final wall = step.thickness == null ? '' : ', ${_wallLabel(plan, step.sketchFeatureId, step.thickness!, step.thicknessDirection)}';
      final draft = step.draftAngle == null ? '' : ', ${_fmt(step.draftAngle!)}° draft ${(step.draftOutward ?? true) ? 'outward' : 'inward'}';
      final along = _alongDirection(step.direction);
      if (step.endType == AiExtrudeEnd.throughAll) {
        final side = switch (step.endSide) {
          AiExtrudeSide.negative => ', backwards',
          AiExtrudeSide.both => ', both ways',
          _ => '',
        };
        final from = step.endSide == AiExtrudeSide.both || step.startDistance == 0 ? '' : ' from ${_fmt(step.startDistance)}mm';
        // Only a cut goes through all; anything else is refused by the check, and shown as what it asked for.
        final name = step.extrudeType == AiExtrudeType.cut ? 'Cut' : 'Extrude';
        return '$name through all$from$side$along$wall$draft$cutSuffix';
      }
      return 'Extrude ${_fmt(step.startDistance)}→${_fmt(step.endDistance)}mm$along$wall$draft (${step.extrudeType.wireValue}$cutSuffix)';

    case AiRevolveStep():
      final cutSuffix = step.mode == AiRevolveMode.cut ? _cutTargetSuffix(step.targetBodyIds) : '';
      final wall = step.thickness == null
          ? ''
          : ', ${_wallLabel(plan, step.sketchFeatureId, step.thickness!, step.thicknessDirection, revolve: true)}';
      return 'Revolve ${_fmt(step.angle)}°${_aboutAxis(step.axis)}$wall (${step.mode.wireValue}$cutSuffix)';

    case AiSketch3DStep():
      final box = step.boxFrame;
      final parts = [
        if (box != null) 'box frame ${_fmt(box.width)}×${_fmt(box.depth)}×${_fmt(box.height)}mm${box.feet ? '' : ' on feet'}',
        if (step.lines.isNotEmpty) '${step.lines.length} line(s)',
        if (step.bends.isNotEmpty) '${step.bends.length} bend(s)',
      ];
      return '3D sketch: ${parts.join(', ')}';

    case AiFabricationStep():
      final sections = {for (final m in step.members) m.material == null ? m.section : '${m.section} (${m.material})'};
      final joints = step.joints.isEmpty ? '' : ', ${step.joints.length} joint(s) chosen';
      return 'Fabrication along ${step.sketch}: ${sections.join(', ')}$joints';

    case AiSweepStep():
      final cutSuffix = step.mode == AiSweepMode.cut ? _cutTargetSuffix(step.targetBodyIds) : '';
      final wall = step.thickness == null ? '' : ', ${_wallLabel(plan, step.sketchFeatureId, step.thickness!, step.thicknessDirection)}';
      return 'Sweep along ${step.pathRefs.length} path(s)$wall (${step.mode.wireValue}$cutSuffix)';

    case AiFilletStep():
      return 'Fillet ${_selectorLabel(step.edges)} @${_fmt(step.radius)}mm';

    case AiChamferStep():
      return 'Chamfer ${_selectorLabel(step.edges)} @${_fmt(step.distance)}mm';

    case AiShellStep():
      final faces = step.facesToRemove.map((d) => d.wireValue).join(', ');
      return 'Shell $faces @${_fmt(step.thickness)}mm (${step.thicknessDirection})';

    case AiPatternStep():
      if (step.patternType == AiPatternType.circular) {
        return 'Pattern (circular) ${step.countAngular}× over ${_fmt(step.angleTotal)}°${_aboutAxis(step.axis)}';
      }
      return 'Pattern (rectangular) ${step.count1}×${step.count2}, spacing ${_fmt(step.spacing1)}/${_fmt(step.spacing2)}mm';

    case AiMirrorStep():
      return 'Mirror across ${_mirrorPlaneLabel(step.mirrorPlane)}';

    case AiCreatePlaneStep():
      final throughOrigin = step.pointRefs.any((p) => p.isOrigin) ? ', through the origin' : '';
      return 'Create Plane (${step.planeType.wireValue}$throughOrigin)';

    case AiGearRequestStep():
      if (step.parameters.isEmpty) return 'Gear request';
      final params = step.parameters.entries.map((e) => '${e.key}=${e.value}').join(', ');
      return 'Gear request: $params';

    case AiLoftStep():
      final cutSuffix = step.mode == AiLoftMode.cut ? _cutTargetSuffix(step.targetBodyIds) : '';
      return 'Loft through ${step.sections.length} sections (${step.mode.wireValue}$cutSuffix)';

    case AiMergeStep():
      return 'Merge ${step.bodyIds.join(', ')}';

    case AiBooleanStep():
      return '${step.operation == AiBooleanOperation.subtract ? 'Subtract' : 'Common'} '
          '${step.toolBodyIds.join(', ')} ${step.operation == AiBooleanOperation.subtract ? 'from' : 'with'} '
          '${step.targetBodyIds.join(', ')}';

    case AiDeleteBodyStep():
      return 'Delete Body ${step.bodyIds.join(', ')}';

    case AiScaleBodyStep():
      return 'Scale ${step.bodyId} ×${_fmt(step.factor)}';

    case AiMoveBodyStep():
      final copySuffix = step.makeCopy ? ' (copy)' : '';
      return 'Move$copySuffix ${step.bodyId}${_aboutAxis(step.rotationAxis)}';

    case AiAddComponentStep():
      return 'Add Component ${step.relativePath}';

    case AiMateStep():
      return 'Mate (${step.type.wireValue}) ${step.references.map(_mateSideLabel).join(' ↔ ')}';

    case AiMoveComponentStep():
      return 'Move Component ${step.occurrenceId}';

    case AiHideComponentStep():
      return 'Hide Component ${step.occurrenceId}';

    case AiIsolateComponentStep():
      return 'Isolate Component ${step.occurrenceId}';

    case AiPatternComponentStep():
      final label = step.patternType == 'circular' ? 'Circular' : 'Linear';
      final countText = step.patternType == 'circular' ? '×${step.countAngular}' : '×${step.count}';
      return 'Pattern Component ($label $countText) ${step.sourceOccurrenceIds.join(', ')}';
  }
}

/// Real finding: `target_body_ids` is required (validation fails with
/// `invalid_step_payload`) whenever a cut-mode step's list is empty, but
/// this was previously invisible in the plan panel - a "cut" step and a
/// well-formed one read identically until Generate/preflight ran. Surfacing
/// it here, including the empty case, lets a human catch the gap by eye
/// before spending a validation round-trip on it.
String _cutTargetSuffix(List<String> targetBodyIds) {
  if (targetBodyIds.isEmpty) return ', into ⚠ no body specified';
  return ', into ${targetBodyIds.join(', ')}';
}

/// " about X axis" for an Origin axis; nothing for a sketch line (it is named by its own step) or no axis.
String _alongDirection(AiAxisStep? direction) {
  if (direction == null) return '';
  final axis = direction.fixedAxis;
  return axis == null ? ' along a sketch line' : ' along ${axis.wireValue.toUpperCase()} axis';
}

/// "2mm wall, Side 1". An open line has sides (on a Revolve, toward or away from the axis); a closed outline has in and out.
String _wallLabel(AiGenerationPlan plan, String sketchId, double thickness, AiThicknessDirection? direction, {bool revolve = false}) {
  final open = _isOpenSketch(plan, sketchId);
  // Not known (an existing sketch): say what the choice means for either kind of sketch.
  String either(String closed, String line) => switch (open) {
        true => line,
        false => closed,
        null => '$closed (open line: $line)',
      };
  final side = switch (direction ?? AiThicknessDirection.outward) {
    AiThicknessDirection.symmetric => either('centred', 'both sides'),
    AiThicknessDirection.outward => either('outward', revolve ? 'away from axis' : 'Side 1'),
    AiThicknessDirection.inward => either('inward', revolve ? 'toward axis' : 'Side 2'),
  };
  return '${_fmt(thickness)}mm wall, $side';
}

/// Whether the plan's own `sketch` step draws an open line: lines and arcs with a loose end and no closed shape. Null when the plan did
/// not draw the whole sketch (an existing one, even when it adds to it).
bool? _isOpenSketch(AiGenerationPlan plan, String sketchId) {
  if (sketchId.startsWith('existing:')) return null;
  // Union-find over the drawn ends: joining two that are already joined closes a loop.
  final parent = <String, String>{};
  String root(String id) {
    final up = parent[id];
    return up == null ? id : parent[id] = root(up);
  }

  var drawn = false;
  for (final step in plan.steps) {
    final (String? start, String? end) = switch (step) {
      AiSketchLineStep() when step.sketchFeatureId == sketchId && !step.construction => (step.startPointId, step.endPointId ?? step.localId),
      AiSketchArcStep() when step.sketchFeatureId == sketchId && !step.construction => (step.startPointId, step.endPointId ?? step.localId),
      AiSketchRectangleStep() when step.sketchFeatureId == sketchId && !step.construction => ('', ''),
      AiSketchCircleStep() when step.sketchFeatureId == sketchId && !step.construction => ('', ''),
      AiSketchEllipseStep() when step.sketchFeatureId == sketchId && !step.construction => ('', ''),
      AiSketchPolygonStep() when step.sketchFeatureId == sketchId && !step.construction => ('', ''),
      AiSketchSlotStep() when step.sketchFeatureId == sketchId && !step.construction => ('', ''),
      _ => (null, null),
    };
    if (start == null || end == null) continue;
    // A closed shape wins over any open line beside it, as it does in the backend.
    if (start.isEmpty) return false;
    final a = root(start);
    final b = root(end);
    if (a == b) return false;
    parent[a] = b;
    drawn = true;
  }
  return drawn ? true : null;
}

String _aboutAxis(AiAxisStep? axis) => axis?.fixedAxis == null ? '' : ' about ${axis!.fixedAxis!.wireValue.toUpperCase()} axis';

/// A mate side: its occurrence, and the Origin item of it when the side is one ("origin point", "Z axis").
String _mateSideLabel(AiMateEntityRefStep ref) {
  final item = ref.pointRef?.fixedPoint != null
      ? 'origin point'
      : ref.axisRef != null
          ? '${ref.axisRef!.fixedAxis.wireValue.toUpperCase()} axis'
          : null;
  return item == null ? ref.occurrenceId : '${ref.occurrenceId} ($item)';
}

String _selectorLabel(AiEdgeSelector edges) {
  final base = edges.selector.wireValue.replaceAll('_', ' ');
  return edges.direction == null ? base : '$base (${edges.direction!.wireValue})';
}

String _mirrorPlaneLabel(AiMirrorPlaneStep plane) {
  if (plane.fixedPlane != null) return plane.fixedPlane!.wireValue;
  if (plane.planeFeatureId != null) return 'Plane #${plane.planeFeatureId}';
  return 'plane';
}
