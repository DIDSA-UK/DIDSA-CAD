/// AI Modelling workstream 2's Dart mirror of workstream 3's locked
/// structured-plan schema (`backend/app/document/ai_plan_schemas.py`, the
/// real source of truth - see `docs/ai-modelling/03-structured-plan-
/// schema.md` for the summary this file implements). Same relationship
/// `document_api_client.dart`'s DTOs already have to
/// `backend/app/document/schemas.py`: field names and `kind` discriminator
/// strings mirror the Python models exactly (snake_case on the wire,
/// camelCase in Dart), but this file only needs to *parse and display* a
/// plan (workstream 2's Review & Generate summary), not fully validate it -
/// that's workstream 5's job, already built server-side. Deliberately does
/// **not** duplicate the reference-kind-checking rules from
/// `03-structured-plan-schema.md`'s "Reference kind-checking (locked schema
/// rule)" section - those stay server-side only.
///
/// **Maintenance note** (mirrors `02-scoping-conversation.md`'s own note for
/// the system prompt): if a future session adds a field to an existing step
/// `kind` in `ai_plan_schemas.py`, this file needs a matching manual update
/// or parsing/display will silently ignore the new field.
library;

int _asInt(dynamic v) => (v as num).toInt();

double _asDouble(dynamic v) => (v as num).toDouble();

double? _asDoubleOrNull(dynamic v) => v == null ? null : (v as num).toDouble();

List<String> _asStringList(dynamic v) => v == null ? const [] : (v as List).map((e) => e as String).toList();

List<int> _asIntList(dynamic v) => v == null ? const [] : (v as List).map((e) => _asInt(e)).toList();

/// `app.sketch.models.Plane` - the three fixed reference planes, mirrored
/// exactly (`SketchStep.plane`, `MirrorPlaneStep.fixed_plane`).
enum AiFixedPlane {
  xy('XY'),
  xz('XZ'),
  yz('YZ');

  final String wireValue;
  const AiFixedPlane(this.wireValue);

  static AiFixedPlane fromWire(String value) =>
      AiFixedPlane.values.firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown Plane: $value'));
}

/// `app.document.models.ExtrudeType` - `ExtrudeStep.extrude_type`.
enum AiExtrudeType {
  boss('boss'),
  cut('cut');

  final String wireValue;
  const AiExtrudeType(this.wireValue);

  static AiExtrudeType fromWire(String value) => AiExtrudeType.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown ExtrudeType: $value'));
}

/// `app.document.models.ThicknessDirection` - a thin Extrude / Revolve / Sweep step's `thickness_direction`. On an open line `outward` is
/// Side 1 (left of the line as drawn), `inward` Side 2; `symmetric` centres the wall on the sketch line.
enum AiThicknessDirection {
  outward('outward'),
  inward('inward'),
  symmetric('symmetric');

  final String wireValue;
  const AiThicknessDirection(this.wireValue);

  static AiThicknessDirection fromWire(String value) => AiThicknessDirection.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown ThicknessDirection: $value'));
}

/// `ExtrudeStep.end_type`. A plan cannot use `up_to_face`: the face does not exist yet when it is written.
enum AiExtrudeEnd {
  distance('distance'),
  throughAll('through_all');

  final String wireValue;
  const AiExtrudeEnd(this.wireValue);

  static AiExtrudeEnd fromWire(String value) => AiExtrudeEnd.values.firstWhere((e) => e.wireValue == value,
      orElse: () => throw FormatException('A plan\'s "end_type" is "distance" or "through_all", not "$value"'));
}

/// `ExtrudeStep.end_side`: which way a `through_all` goes.
enum AiExtrudeSide {
  positive('positive'),
  negative('negative'),
  both('both');

  final String wireValue;
  const AiExtrudeSide(this.wireValue);

  static AiExtrudeSide fromWire(String value) => AiExtrudeSide.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown end_side: $value'));
}

AiThicknessDirection? _thicknessDirection(Map<String, dynamic> json) =>
    json['thickness_direction'] == null ? null : AiThicknessDirection.fromWire(json['thickness_direction'] as String);

/// `app.document.models.RevolveMode` - `RevolveStep.mode`. A separate enum
/// from [AiExtrudeType] even though the wire values are identical
/// (`"boss"`/`"cut"`), mirroring the backend's own "each Feature type owns
/// its own enum" convention (`RevolveMode`'s docstring).
enum AiRevolveMode {
  boss('boss'),
  cut('cut');

  final String wireValue;
  const AiRevolveMode(this.wireValue);

  static AiRevolveMode fromWire(String value) => AiRevolveMode.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown RevolveMode: $value'));
}

/// `app.document.models.SweepMode` - `SweepStep.mode`. Same "own enum"
/// reasoning as [AiRevolveMode].
enum AiSweepMode {
  boss('boss'),
  cut('cut');

  final String wireValue;
  const AiSweepMode(this.wireValue);

  static AiSweepMode fromWire(String value) =>
      AiSweepMode.values.firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown SweepMode: $value'));
}

/// `app.document.models.MergeMode` - `PatternStep.merge`/`MirrorStep.merge`.
enum AiMergeMode {
  keepSeparate('keep_separate'),
  fuseIntoOne('fuse_into_one');

  final String wireValue;
  const AiMergeMode(this.wireValue);

  static AiMergeMode fromWire(String value) =>
      AiMergeMode.values.firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown MergeMode: $value'));
}

/// `app.document.models.LoftMode` - `LoftStep.mode`. Same "own enum"
/// reasoning as [AiRevolveMode]/[AiSweepMode] despite identical wire values.
enum AiLoftMode {
  boss('boss'),
  cut('cut');

  final String wireValue;
  const AiLoftMode(this.wireValue);

  static AiLoftMode fromWire(String value) =>
      AiLoftMode.values.firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown LoftMode: $value'));
}

/// `app.document.models.BooleanOperation` - `BooleanStep.operation`.
enum AiBooleanOperation {
  subtract('subtract'),
  common('common');

  final String wireValue;
  const AiBooleanOperation(this.wireValue);

  static AiBooleanOperation fromWire(String value) => AiBooleanOperation.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown BooleanOperation: $value'));
}

/// `app.document.models.FixedAxis` - an Origin axis (`AxisStep.fixed_axis`, `MateAxisStep.fixed_axis`).
enum AiFixedAxis {
  x('x'),
  y('y'),
  z('z');

  final String wireValue;
  const AiFixedAxis(this.wireValue);

  static AiFixedAxis fromWire(String value) =>
      AiFixedAxis.values.firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown FixedAxis: $value'));
}

/// `app.document.models.PatternType` - `PatternStep.pattern_type`.
enum AiPatternType {
  rectangular('rectangular'),
  circular('circular');

  final String wireValue;
  const AiPatternType(this.wireValue);

  static AiPatternType fromWire(String value) => AiPatternType.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown PatternType: $value'));
}

/// `CreatePlaneStep.plane_type` - only the two `PlaneType` values the locked
/// schema allows in a plan (`Literal[PlaneType.NORMAL_TO_LINE_AT_POINT,
/// PlaneType.THREE_POINTS]`), not the full six-value backend `PlaneType`
/// enum - mirrors the *plan schema's* own restriction, not the backend
/// Feature schema's broader one.
enum AiCreatePlaneType {
  normalToLineAtPoint('normal_to_line_at_point'),
  threePoints('three_points');

  final String wireValue;
  const AiCreatePlaneType(this.wireValue);

  static AiCreatePlaneType fromWire(String value) => AiCreatePlaneType.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown CreatePlaneType: $value'));
}

/// `EdgeSelectorKind` (`ai_plan_schemas.py`) - the four deterministic
/// Fillet/Chamfer edge-selector heuristics, resolved server-side against
/// real Body topology (`app.document.ai_plan_edges`), never client-side -
/// plus two more (Workstream 12, `docs/ai-modelling/12-provenance-edge-
/// selectors.md`) resolving a specific single edge by sketch-entity
/// lineage instead of a geometric guess.
enum AiEdgeSelectorKind {
  topFaceEdges('top_face_edges'),
  bottomFaceEdges('bottom_face_edges'),
  verticalEdges('vertical_edges'),
  allEdgesOfFaceAtPosition('all_edges_of_face_at_position'),
  edgeFromSketchPoint('edge_from_sketch_point'),
  edgeFromSketchLine('edge_from_sketch_line');

  final String wireValue;
  const AiEdgeSelectorKind(this.wireValue);

  static AiEdgeSelectorKind fromWire(String value) => AiEdgeSelectorKind.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown EdgeSelectorKind: $value'));
}

/// `CardinalDirection` (`ai_plan_schemas.py`) - always a world/global axis,
/// per that enum's own v1-limitation note.
enum AiCardinalDirection {
  plusX('+x'),
  minusX('-x'),
  plusY('+y'),
  minusY('-y'),
  plusZ('+z'),
  minusZ('-z');

  final String wireValue;
  const AiCardinalDirection(this.wireValue);

  static AiCardinalDirection fromWire(String value) => AiCardinalDirection.values
      .firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown CardinalDirection: $value'));
}

/// `EdgeSelector` (`ai_plan_schemas.py`) - `FilletStep.edges`/`ChamferStep.edges`,
/// and (Phase 14, `docs/assembly-scope.md` §6 `[3]`) `MateEntityRefStep.
/// edgeSelector`.
class AiEdgeSelector {
  final AiEdgeSelectorKind selector;
  // Required for a fillet/chamfer step's own `edges` (the local_id of the
  // Body-producing step it applies to); optional and always omitted for
  // `MateEntityRefStep.edgeSelector` (that call site has no plan-local
  // Body-producing step to name - see `EdgeSelector.of`'s own doc comment
  // in `ai_plan_schemas.py`).
  final String? of;
  final AiCardinalDirection? direction;
  // Workstream 12: required iff selector == edgeFromSketchPoint.
  final String? sketchPointRef;
  // Workstream 12: required iff selector == edgeFromSketchLine.
  final String? sketchLineRef;
  // Workstream 12, edgeFromSketchLine only: false (default) selects the
  // edge as originally drawn; true selects its generated counterpart on
  // the swept-to end. Ignored otherwise.
  final bool far;

  const AiEdgeSelector({
    required this.selector,
    this.of,
    this.direction,
    this.sketchPointRef,
    this.sketchLineRef,
    this.far = false,
  });

  factory AiEdgeSelector.fromJson(Map<String, dynamic> json) => AiEdgeSelector(
        selector: AiEdgeSelectorKind.fromWire(json['selector'] as String),
        of: json['of'] as String?,
        direction: json['direction'] == null ? null : AiCardinalDirection.fromWire(json['direction'] as String),
        sketchPointRef: json['sketch_point_ref'] as String?,
        sketchLineRef: json['sketch_line_ref'] as String?,
        far: json['far'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
        'selector': selector.wireValue,
        if (of != null) 'of': of,
        if (direction != null) 'direction': direction!.wireValue,
        if (sketchPointRef != null) 'sketch_point_ref': sketchPointRef,
        if (sketchLineRef != null) 'sketch_line_ref': sketchLineRef,
        if (far) 'far': far,
      };
}

/// `AxisStep` (`ai_plan_schemas.py`, origin scope O3b) - Revolve's `axis`, Pattern's `direction_1` / `direction_2` / `axis` and
/// Move Body's `rotation_axis`. Exactly one of [fixedAxis] (an Origin axis, through (0, 0, 0)) / [sketchLineRef] (the `localId`
/// of a `sketch_line` step) should be set (a server-side rule, not enforced here - permissive parsing per this file's own doc
/// comment).
class AiAxisStep {
  final AiFixedAxis? fixedAxis;
  final String? sketchLineRef;

  const AiAxisStep({this.fixedAxis, this.sketchLineRef});

  factory AiAxisStep.fromJson(Map<String, dynamic> json) => AiAxisStep(
        fixedAxis: json['fixed_axis'] == null ? null : AiFixedAxis.fromWire(json['fixed_axis'] as String),
        sketchLineRef: json['sketch_line_ref'] as String?,
      );

  Map<String, dynamic> toJson() => {
        if (fixedAxis != null) 'fixed_axis': fixedAxis!.wireValue,
        if (sketchLineRef != null) 'sketch_line_ref': sketchLineRef,
      };
}

/// `MirrorPlaneStep` (`ai_plan_schemas.py`) - `MirrorStep.mirror_plane`.
class AiMirrorPlaneStep {
  final AiFixedPlane? fixedPlane;
  final String? planeFeatureId;

  const AiMirrorPlaneStep({this.fixedPlane, this.planeFeatureId});

  factory AiMirrorPlaneStep.fromJson(Map<String, dynamic> json) => AiMirrorPlaneStep(
        fixedPlane: json['fixed_plane'] == null ? null : AiFixedPlane.fromWire(json['fixed_plane'] as String),
        planeFeatureId: json['plane_feature_id'] as String?,
      );

  Map<String, dynamic> toJson() => {
        if (fixedPlane != null) 'fixed_plane': fixedPlane!.wireValue,
        if (planeFeatureId != null) 'plane_feature_id': planeFeatureId,
      };
}

/// `LoftSectionStep` (`ai_plan_schemas.py`) - one cross-section of an
/// [AiLoftStep]. May name a different [sketchFeatureId] per section - a
/// Loft between two independent Sketches (e.g. a square-to-round
/// transition) is exactly what this enables.
class AiLoftSectionStep {
  final String sketchFeatureId;
  final List<String> profileRefs;
  final String? referencePoint;
  final String? alignmentPoint;

  const AiLoftSectionStep({
    required this.sketchFeatureId,
    this.profileRefs = const [],
    this.referencePoint,
    this.alignmentPoint,
  });

  factory AiLoftSectionStep.fromJson(Map<String, dynamic> json) => AiLoftSectionStep(
        sketchFeatureId: json['sketch_feature_id'] as String,
        profileRefs: _asStringList(json['profile_refs']),
        referencePoint: json['reference_point'] as String?,
        alignmentPoint: json['alignment_point'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'sketch_feature_id': sketchFeatureId,
        'profile_refs': profileRefs,
        if (referencePoint != null) 'reference_point': referencePoint,
        if (alignmentPoint != null) 'alignment_point': alignmentPoint,
      };
}

/// `app.document.models.MateType` - `MateStep.type`.
enum AiMateType {
  coincident('coincident'),
  concentric('concentric'),
  parallel('parallel'),
  distance('distance'),
  angle('angle');

  final String wireValue;
  const AiMateType(this.wireValue);

  static AiMateType fromWire(String value) =>
      AiMateType.values.firstWhere((e) => e.wireValue == value, orElse: () => throw FormatException('Unknown MateType: $value'));
}

/// `SubShapeRefSchema` (`app.document.schemas`) as reused verbatim by
/// `MateEntityRefStep` - a literal, already-real reference (never a
/// plan-local id) into an Occurrence's own resolved target Part's geometry.
class AiSubShapeRef {
  final String bodyId;
  final String shapeType;
  final int index;

  const AiSubShapeRef({required this.bodyId, required this.shapeType, required this.index});

  factory AiSubShapeRef.fromJson(Map<String, dynamic> json) => AiSubShapeRef(
        bodyId: json['body_id'] as String,
        shapeType: json['shape_type'] as String,
        index: _asInt(json['index']),
      );

  Map<String, dynamic> toJson() => {'body_id': bodyId, 'shape_type': shapeType, 'index': index};
}

/// `PlaneRefSchema` (`app.document.schemas`) as reused verbatim by
/// `MateEntityRefStep`. Unlike a Feature's own `PlaneRef`, `plane_feature_id`
/// here is always a literal, already-real Feature id on the Occurrence's own
/// resolved target Part - never a plan-local id (that Part's Features aren't
/// built by this plan).
class AiPlaneRef {
  final AiSubShapeRef? faceRef;
  final AiFixedPlane? fixedPlane;
  final String? planeFeatureId;

  const AiPlaneRef({this.faceRef, this.fixedPlane, this.planeFeatureId});

  factory AiPlaneRef.fromJson(Map<String, dynamic> json) => AiPlaneRef(
        faceRef: json['face_ref'] == null ? null : AiSubShapeRef.fromJson(json['face_ref'] as Map<String, dynamic>),
        fixedPlane: json['fixed_plane'] == null ? null : AiFixedPlane.fromWire(json['fixed_plane'] as String),
        planeFeatureId: json['plane_feature_id'] as String?,
      );

  Map<String, dynamic> toJson() => {
        if (faceRef != null) 'face_ref': faceRef!.toJson(),
        if (fixedPlane != null) 'fixed_plane': fixedPlane!.wireValue,
        if (planeFeatureId != null) 'plane_feature_id': planeFeatureId,
      };
}

/// `PointRefSchema` (`app.document.schemas`) as reused verbatim by
/// `MateEntityRefStep`. `sketchPointRef` here (like `AiPlaneRef.planeFeatureId`)
/// is always a literal, already-real `SketchEntityRefSchema` on the
/// Occurrence's own resolved target Part - never a plan-local id.
class AiPointRef {
  final AiSubShapeRef? vertexRef;
  final Map<String, dynamic>? sketchPointRef;

  /// `"origin"`: the part origin of that component (origin scope O3b).
  final String? fixedPoint;

  const AiPointRef({this.vertexRef, this.sketchPointRef, this.fixedPoint});

  factory AiPointRef.fromJson(Map<String, dynamic> json) => AiPointRef(
        vertexRef: json['vertex_ref'] == null ? null : AiSubShapeRef.fromJson(json['vertex_ref'] as Map<String, dynamic>),
        sketchPointRef: json['sketch_point_ref'] as Map<String, dynamic>?,
        fixedPoint: json['fixed_point'] as String?,
      );

  Map<String, dynamic> toJson() => {
        if (vertexRef != null) 'vertex_ref': vertexRef!.toJson(),
        if (sketchPointRef != null) 'sketch_point_ref': sketchPointRef,
        if (fixedPoint != null) 'fixed_point': fixedPoint,
      };
}

/// `MateAxisStep` (`ai_plan_schemas.py`, origin scope O3b) - `MateEntityRefStep.axis_ref`: an Origin axis of that component. Only
/// `fixed_axis`: a plan has no edges or sketch lines of a placed component.
class AiMateAxisStep {
  final AiFixedAxis fixedAxis;

  const AiMateAxisStep({required this.fixedAxis});

  factory AiMateAxisStep.fromJson(Map<String, dynamic> json) =>
      AiMateAxisStep(fixedAxis: AiFixedAxis.fromWire(json['fixed_axis'] as String));

  Map<String, dynamic> toJson() => {'fixed_axis': fixedAxis.wireValue};
}

/// `AddComponentStep` (`ai_plan_schemas.py`, Phase 18 - `docs/assembly-
/// scope.md` §6 `[2]`) - the first `AiPlanStep` kind that places a
/// brand-new Occurrence rather than only ever referencing one a human
/// already placed by hand. [relativePath] is a `ProjectRoot`-relative path
/// resolved for real only at execution time (`PlanTranslator`'s own
/// `add_component` case) - never opened by the dry-run validate call. A
/// later mate/move_component/hide_component/isolate_component/
/// pattern_component step may reference [localId] directly (bare, no
/// `existing:` prefix) as its own occurrence reference.
class AiAddComponentStep extends AiPlanStep {
  final String relativePath;
  final String? nameOverride;

  const AiAddComponentStep({required super.localId, required this.relativePath, this.nameOverride})
      : super(kind: 'add_component');

  factory AiAddComponentStep.fromJson(Map<String, dynamic> json) => AiAddComponentStep(
        localId: json['local_id'] as String,
        relativePath: json['relative_path'] as String,
        nameOverride: json['name_override'] as String?,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'relative_path': relativePath,
        if (nameOverride != null) 'name_override': nameOverride,
      };
}

/// `MidplaneRefStep` (`ai_plan_schemas.py`): a Width mate's side, the mid-plane of two parallel faces ([a] on the owning reference's
/// occurrence, [b] on [bOccurrenceId] - same `""` / `existing:<id>` / local_id forms as [AiMateEntityRefStep.occurrenceId]; null = the same
/// occurrence). Never created as geometry; the mate stores only these refs.
class AiMidplaneRef {
  final AiPlaneRef a;
  final AiPlaneRef b;
  final String? bOccurrenceId;

  const AiMidplaneRef({required this.a, required this.b, this.bOccurrenceId});

  factory AiMidplaneRef.fromJson(Map<String, dynamic> json) => AiMidplaneRef(
        a: AiPlaneRef.fromJson(json['a'] as Map<String, dynamic>),
        b: AiPlaneRef.fromJson(json['b'] as Map<String, dynamic>),
        bOccurrenceId: json['b_occurrence_id'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'a': a.toJson(),
        'b': b.toJson(),
        if (bOccurrenceId != null) 'b_occurrence_id': bOccurrenceId,
      };
}

/// `MateEntityRefStep` (`ai_plan_schemas.py`) - one side of a [AiMateStep].
/// [occurrenceId] is either `""` (this Part's own root content),
/// `existing:<occurrence_id>`, or a bare plan-local `local_id` naming an
/// [AiAddComponentStep] earlier in this same plan (Phase 18) - never any
/// other step kind's `localId`. Exactly one of
/// [subshapeRef]/[planeRef]/[pointRef]/[axisRef]/[midplane] should be set (a server-side rule,
/// not enforced here per this file's own permissive-parsing doc comment).
class AiMateEntityRefStep {
  final String occurrenceId;
  final AiSubShapeRef? subshapeRef;
  final AiPlaneRef? planeRef;
  final AiPointRef? pointRef;

  /// An Origin axis of that component (origin scope O3b).
  final AiMateAxisStep? axisRef;

  /// A Width mate's side (coincident / distance / parallel mates only; see [AiMidplaneRef]).
  final AiMidplaneRef? midplane;

  /// Phase 14 (`docs/assembly-scope.md` §6 `[3]`): resolved instead of
  /// [subshapeRef]'s own `index` when set - see `MateEntityRefStep.edge_
  /// selector`'s own doc comment in `ai_plan_schemas.py` for the real scope
  /// limit (only `occurrenceId == ""`, only the four non-provenance
  /// selectors). `PlanTranslator` reads the resolved index back from
  /// `AiPlanStepResultDto.resolvedMateReferences` at real-execution time -
  /// this field only ever round-trips the LLM's own request, it is never
  /// itself resolved client-side (no OCCT topology available here).
  final AiEdgeSelector? edgeSelector;

  /// A face named by geometry on that component (`MateFaceSelector` in `ai_plan_schemas.py`: `direction` or
  /// `cylinder_radius`, optional `near` and `body_id`), set instead of [subshapeRef]. Like [edgeSelector] it is only
  /// round-tripped here; the dry run resolves it and `PlanTranslator` uses that result.
  final Map<String, dynamic>? faceSelector;

  const AiMateEntityRefStep({
    required this.occurrenceId,
    this.subshapeRef,
    this.planeRef,
    this.pointRef,
    this.axisRef,
    this.midplane,
    this.edgeSelector,
    this.faceSelector,
  });

  factory AiMateEntityRefStep.fromJson(Map<String, dynamic> json) => AiMateEntityRefStep(
        occurrenceId: json['occurrence_id'] as String,
        subshapeRef:
            json['subshape_ref'] == null ? null : AiSubShapeRef.fromJson(json['subshape_ref'] as Map<String, dynamic>),
        planeRef: json['plane_ref'] == null ? null : AiPlaneRef.fromJson(json['plane_ref'] as Map<String, dynamic>),
        pointRef: json['point_ref'] == null ? null : AiPointRef.fromJson(json['point_ref'] as Map<String, dynamic>),
        axisRef: json['axis_ref'] == null ? null : AiMateAxisStep.fromJson(json['axis_ref'] as Map<String, dynamic>),
        midplane: json['midplane'] == null ? null : AiMidplaneRef.fromJson(json['midplane'] as Map<String, dynamic>),
        edgeSelector:
            json['edge_selector'] == null ? null : AiEdgeSelector.fromJson(json['edge_selector'] as Map<String, dynamic>),
        faceSelector: json['face_selector'] == null ? null : Map<String, dynamic>.from(json['face_selector'] as Map),
      );

  Map<String, dynamic> toJson() => {
        'occurrence_id': occurrenceId,
        if (subshapeRef != null) 'subshape_ref': subshapeRef!.toJson(),
        if (planeRef != null) 'plane_ref': planeRef!.toJson(),
        if (pointRef != null) 'point_ref': pointRef!.toJson(),
        if (axisRef != null) 'axis_ref': axisRef!.toJson(),
        if (midplane != null) 'midplane': midplane!.toJson(),
        if (edgeSelector != null) 'edge_selector': edgeSelector!.toJson(),
        if (faceSelector != null) 'face_selector': faceSelector,
      };
}

/// One step of an [AiGenerationPlan] - every concrete subtype below mirrors
/// one Pydantic model in `ai_plan_schemas.py` field-for-field. [localId] is
/// plan-local only (never a real backend id - see that file's own module
/// docstring); [kind] is the discriminator string.
sealed class AiPlanStep {
  final String localId;
  final String kind;

  const AiPlanStep({required this.localId, required this.kind});

  Map<String, dynamic> toJson();

  static AiPlanStep fromJson(Map<String, dynamic> json) {
    final kind = json['kind'] as String?;
    switch (kind) {
      case 'sketch':
        return AiSketchStep.fromJson(json);
      case 'sketch_point':
        return AiSketchPointStep.fromJson(json);
      case 'sketch_line':
        return AiSketchLineStep.fromJson(json);
      case 'sketch_circle':
        return AiSketchCircleStep.fromJson(json);
      case 'sketch_arc':
        return AiSketchArcStep.fromJson(json);
      case 'sketch_ellipse':
        return AiSketchEllipseStep.fromJson(json);
      case 'sketch_polygon':
        return AiSketchPolygonStep.fromJson(json);
      case 'sketch_slot':
        return AiSketchSlotStep.fromJson(json);
      case 'sketch_rectangle':
        return AiSketchRectangleStep.fromJson(json);
      case 'extrude':
        return AiExtrudeStep.fromJson(json);
      case 'revolve':
        return AiRevolveStep.fromJson(json);
      case 'sweep':
        return AiSweepStep.fromJson(json);
      case 'sketch_3d':
        return AiSketch3DStep.fromJson(json);
      case 'fabrication':
        return AiFabricationStep.fromJson(json);
      case 'fillet':
        return AiFilletStep.fromJson(json);
      case 'chamfer':
        return AiChamferStep.fromJson(json);
      case 'shell':
        return AiShellStep.fromJson(json);
      case 'pattern':
        return AiPatternStep.fromJson(json);
      case 'mirror':
        return AiMirrorStep.fromJson(json);
      case 'create_plane':
        return AiCreatePlaneStep.fromJson(json);
      case 'gear_request':
        return AiGearRequestStep.fromJson(json);
      case 'loft':
        return AiLoftStep.fromJson(json);
      case 'merge':
        return AiMergeStep.fromJson(json);
      case 'boolean':
        return AiBooleanStep.fromJson(json);
      case 'delete_body':
        return AiDeleteBodyStep.fromJson(json);
      case 'scale_body':
        return AiScaleBodyStep.fromJson(json);
      case 'move_body':
        return AiMoveBodyStep.fromJson(json);
      case 'add_component':
        return AiAddComponentStep.fromJson(json);
      case 'mate':
        return AiMateStep.fromJson(json);
      case 'move_component':
        return AiMoveComponentStep.fromJson(json);
      case 'hide_component':
        return AiHideComponentStep.fromJson(json);
      case 'isolate_component':
        return AiIsolateComponentStep.fromJson(json);
      case 'pattern_component':
        return AiPatternComponentStep.fromJson(json);
      default:
        throw FormatException('Unknown plan step kind: $kind');
    }
  }
}

/// `SketchStep` - creates the SketchFeature + Sketch a following
/// `sketch_point`/etc. step attaches to via [AiSketchStep.localId].
class AiSketchStep extends AiPlanStep {
  final AiFixedPlane? plane;
  final String? planeFeatureId;

  const AiSketchStep({required super.localId, this.plane, this.planeFeatureId}) : super(kind: 'sketch');

  factory AiSketchStep.fromJson(Map<String, dynamic> json) => AiSketchStep(
        localId: json['local_id'] as String,
        plane: json['plane'] == null ? null : AiFixedPlane.fromWire(json['plane'] as String),
        planeFeatureId: json['plane_feature_id'] as String?,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        if (plane != null) 'plane': plane!.wireValue,
        if (planeFeatureId != null) 'plane_feature_id': planeFeatureId,
      };
}

class AiSketchPointStep extends AiPlanStep {
  final String sketchFeatureId;
  final double x;
  final double y;

  const AiSketchPointStep({required super.localId, required this.sketchFeatureId, required this.x, required this.y})
      : super(kind: 'sketch_point');

  factory AiSketchPointStep.fromJson(Map<String, dynamic> json) => AiSketchPointStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        x: _asDouble(json['x']),
        y: _asDouble(json['y']),
      );

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, 'sketch_feature_id': sketchFeatureId, 'x': x, 'y': y};
}

class AiSketchLineStep extends AiPlanStep {
  final String sketchFeatureId;
  final String startPointId;
  final String? endPointId;
  final double? length;
  final double? angle;
  final bool construction;

  const AiSketchLineStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.startPointId,
    this.endPointId,
    this.length,
    this.angle,
    this.construction = false,
  }) : super(kind: 'sketch_line');

  factory AiSketchLineStep.fromJson(Map<String, dynamic> json) => AiSketchLineStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        startPointId: json['start_point_id'] as String,
        endPointId: json['end_point_id'] as String?,
        length: _asDoubleOrNull(json['length']),
        angle: _asDoubleOrNull(json['angle']),
        construction: json['construction'] as bool? ?? false,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'start_point_id': startPointId,
        if (endPointId != null) 'end_point_id': endPointId,
        if (length != null) 'length': length,
        if (angle != null) 'angle': angle,
        'construction': construction,
      };
}

class AiSketchCircleStep extends AiPlanStep {
  final String sketchFeatureId;
  final String centerPointId;
  final String? radiusPointId;
  final double? radius;
  final double? angle;
  final bool construction;

  const AiSketchCircleStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.centerPointId,
    this.radiusPointId,
    this.radius,
    this.angle,
    this.construction = false,
  }) : super(kind: 'sketch_circle');

  factory AiSketchCircleStep.fromJson(Map<String, dynamic> json) => AiSketchCircleStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        centerPointId: json['center_point_id'] as String,
        radiusPointId: json['radius_point_id'] as String?,
        radius: _asDoubleOrNull(json['radius']),
        angle: _asDoubleOrNull(json['angle']),
        construction: json['construction'] as bool? ?? false,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'center_point_id': centerPointId,
        if (radiusPointId != null) 'radius_point_id': radiusPointId,
        if (radius != null) 'radius': radius,
        if (angle != null) 'angle': angle,
        'construction': construction,
      };
}

class AiSketchArcStep extends AiPlanStep {
  final String sketchFeatureId;
  final String centerPointId;
  final String startPointId;
  final String? endPointId;
  final double? endAngle;
  final bool construction;

  const AiSketchArcStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.centerPointId,
    required this.startPointId,
    this.endPointId,
    this.endAngle,
    this.construction = false,
  }) : super(kind: 'sketch_arc');

  factory AiSketchArcStep.fromJson(Map<String, dynamic> json) => AiSketchArcStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        centerPointId: json['center_point_id'] as String,
        startPointId: json['start_point_id'] as String,
        endPointId: json['end_point_id'] as String?,
        endAngle: _asDoubleOrNull(json['end_angle']),
        construction: json['construction'] as bool? ?? false,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'center_point_id': centerPointId,
        'start_point_id': startPointId,
        if (endPointId != null) 'end_point_id': endPointId,
        if (endAngle != null) 'end_angle': endAngle,
        'construction': construction,
      };
}

class AiSketchEllipseStep extends AiPlanStep {
  final String sketchFeatureId;
  final String centerPointId;
  final String? majorPointId;
  final double? majorRadius;
  final double? angle;
  final double minorRadius;
  final bool construction;

  const AiSketchEllipseStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.centerPointId,
    this.majorPointId,
    this.majorRadius,
    this.angle,
    required this.minorRadius,
    this.construction = false,
  }) : super(kind: 'sketch_ellipse');

  factory AiSketchEllipseStep.fromJson(Map<String, dynamic> json) => AiSketchEllipseStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        centerPointId: json['center_point_id'] as String,
        majorPointId: json['major_point_id'] as String?,
        majorRadius: _asDoubleOrNull(json['major_radius']),
        angle: _asDoubleOrNull(json['angle']),
        minorRadius: _asDouble(json['minor_radius']),
        construction: json['construction'] as bool? ?? false,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'center_point_id': centerPointId,
        if (majorPointId != null) 'major_point_id': majorPointId,
        if (majorRadius != null) 'major_radius': majorRadius,
        if (angle != null) 'angle': angle,
        'minor_radius': minorRadius,
        'construction': construction,
      };
}

class AiSketchPolygonStep extends AiPlanStep {
  final String sketchFeatureId;
  final String centerPointId;
  final String firstVertexPointId;
  final int sides;
  final bool construction;
  final bool referenceCircles;

  const AiSketchPolygonStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.centerPointId,
    required this.firstVertexPointId,
    required this.sides,
    this.construction = false,
    this.referenceCircles = false,
  }) : super(kind: 'sketch_polygon');

  factory AiSketchPolygonStep.fromJson(Map<String, dynamic> json) => AiSketchPolygonStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        centerPointId: json['center_point_id'] as String,
        firstVertexPointId: json['first_vertex_point_id'] as String,
        sides: _asInt(json['sides']),
        construction: json['construction'] as bool? ?? false,
        referenceCircles: json['reference_circles'] as bool? ?? false,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'center_point_id': centerPointId,
        'first_vertex_point_id': firstVertexPointId,
        'sides': sides,
        'construction': construction,
        'reference_circles': referenceCircles,
      };
}

class AiSketchSlotStep extends AiPlanStep {
  final String sketchFeatureId;
  final String center1PointId;
  final String center2PointId;
  final double radius;
  final bool construction;

  const AiSketchSlotStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.center1PointId,
    required this.center2PointId,
    required this.radius,
    this.construction = false,
  }) : super(kind: 'sketch_slot');

  factory AiSketchSlotStep.fromJson(Map<String, dynamic> json) => AiSketchSlotStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        center1PointId: json['center1_point_id'] as String,
        center2PointId: json['center2_point_id'] as String,
        radius: _asDouble(json['radius']),
        construction: json['construction'] as bool? ?? false,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'center1_point_id': center1PointId,
        'center2_point_id': center2PointId,
        'radius': radius,
        'construction': construction,
      };
}

/// `SketchRectangleStep` - always 4 `sketch_point` [cornerPointIds], never a
/// `corner`/`width`/`height` shorthand (the original draft schema's mistake,
/// corrected during locking - see `ai_plan_schemas.py`'s own comment on this
/// field).
class AiSketchRectangleStep extends AiPlanStep {
  final String sketchFeatureId;
  final List<String> cornerPointIds;
  final bool axisAligned;
  final bool construction;

  /// `SketchRectangleStep.width`/`.height` (`ai_plan_schemas.py`) - purely
  /// advisory, never consumed by rectangle creation itself (the 4 corner
  /// Points already fully determine the geometry). When given, the
  /// translator turns it into a real, non-provisional `DistanceConstraint`
  /// between corner0/corner1 ([width]) and corner1/corner2 ([height]) - see
  /// `docs/ai-modelling/08-dimension-driven-sketches.md`.
  final double? width;
  final double? height;

  const AiSketchRectangleStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.cornerPointIds,
    this.axisAligned = true,
    this.construction = false,
    this.width,
    this.height,
  }) : super(kind: 'sketch_rectangle');

  factory AiSketchRectangleStep.fromJson(Map<String, dynamic> json) => AiSketchRectangleStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        cornerPointIds: _asStringList(json['corner_point_ids']),
        axisAligned: json['axis_aligned'] as bool? ?? true,
        construction: json['construction'] as bool? ?? false,
        width: _asDoubleOrNull(json['width']),
        height: _asDoubleOrNull(json['height']),
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'corner_point_ids': cornerPointIds,
        'axis_aligned': axisAligned,
        'construction': construction,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
      };
}

class AiExtrudeStep extends AiPlanStep {
  final String sketchFeatureId;
  final AiExtrudeType extrudeType;
  final double startDistance;
  final double endDistance;
  final List<String> targetBodyIds;
  final List<String> profileRefs;

  /// docs/extrude-scope.md: a wall of this thickness, a tapered side, a direction other than the sketch normal, and an end other than
  /// [endDistance]. All null is a plain Extrude.
  final double? thickness;
  final AiThicknessDirection? thicknessDirection;
  final double? draftAngle;
  final bool? draftOutward;
  final AiAxisStep? direction;
  final AiExtrudeEnd? endType;
  final AiExtrudeSide? endSide;

  const AiExtrudeStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.extrudeType,
    required this.startDistance,
    required this.endDistance,
    this.targetBodyIds = const [],
    this.profileRefs = const [],
    this.thickness,
    this.thicknessDirection,
    this.draftAngle,
    this.draftOutward,
    this.direction,
    this.endType,
    this.endSide,
  }) : super(kind: 'extrude');

  factory AiExtrudeStep.fromJson(Map<String, dynamic> json) => AiExtrudeStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        extrudeType: AiExtrudeType.fromWire(json['extrude_type'] as String),
        startDistance: _asDouble(json['start_distance']),
        endDistance: _asDouble(json['end_distance']),
        targetBodyIds: _asStringList(json['target_body_ids']),
        profileRefs: _asStringList(json['profile_refs']),
        thickness: _asDoubleOrNull(json['thickness']),
        thicknessDirection: _thicknessDirection(json),
        draftAngle: _asDoubleOrNull(json['draft_angle']),
        draftOutward: json['draft_outward'] as bool?,
        direction: json['direction'] == null ? null : AiAxisStep.fromJson(json['direction'] as Map<String, dynamic>),
        endType: json['end_type'] == null ? null : AiExtrudeEnd.fromWire(json['end_type'] as String),
        endSide: json['end_side'] == null ? null : AiExtrudeSide.fromWire(json['end_side'] as String),
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'extrude_type': extrudeType.wireValue,
        'start_distance': startDistance,
        'end_distance': endDistance,
        'target_body_ids': targetBodyIds,
        'profile_refs': profileRefs,
        if (thickness != null) 'thickness': thickness,
        if (thicknessDirection != null) 'thickness_direction': thicknessDirection!.wireValue,
        if (draftAngle != null) 'draft_angle': draftAngle,
        if (draftOutward != null) 'draft_outward': draftOutward,
        if (direction != null) 'direction': direction!.toJson(),
        if (endType != null) 'end_type': endType!.wireValue,
        if (endSide != null) 'end_side': endSide!.wireValue,
      };
}

AiAxisStep _revolveAxis(Map<String, dynamic> json) {
  if (json.containsKey('axis_ref')) {
    throw const FormatException('A revolve step takes "axis" ({"sketch_line_ref"} or {"fixed_axis"}); "axis_ref" is no longer accepted');
  }
  final axis = json['axis'];
  if (axis is! Map<String, dynamic>) throw const FormatException('A revolve step needs "axis"');
  return AiAxisStep.fromJson(axis);
}

class AiRevolveStep extends AiPlanStep {
  final String sketchFeatureId;

  /// Origin scope O3b: an [AiAxisStep] (was the `axis_ref` string; an old plan with `axis_ref` and no `axis` does not parse, no alias).
  final AiAxisStep axis;
  final double angle;
  final AiRevolveMode mode;
  final List<String> targetBodyIds;
  final List<String> profileRefs;
  final double? thickness;
  final AiThicknessDirection? thicknessDirection;

  const AiRevolveStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.axis,
    required this.angle,
    required this.mode,
    this.targetBodyIds = const [],
    this.profileRefs = const [],
    this.thickness,
    this.thicknessDirection,
  }) : super(kind: 'revolve');

  factory AiRevolveStep.fromJson(Map<String, dynamic> json) => AiRevolveStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        axis: _revolveAxis(json),
        angle: _asDouble(json['angle']),
        mode: AiRevolveMode.fromWire(json['mode'] as String),
        targetBodyIds: _asStringList(json['target_body_ids']),
        profileRefs: _asStringList(json['profile_refs']),
        thickness: _asDoubleOrNull(json['thickness']),
        thicknessDirection: _thicknessDirection(json),
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'axis': axis.toJson(),
        'angle': angle,
        'mode': mode.wireValue,
        'target_body_ids': targetBodyIds,
        'profile_refs': profileRefs,
        if (thickness != null) 'thickness': thickness,
        if (thicknessDirection != null) 'thickness_direction': thicknessDirection!.wireValue,
      };
}

class AiSweepStep extends AiPlanStep {
  final String sketchFeatureId;
  final List<String> pathRefs;
  final AiSweepMode mode;
  final List<String> targetBodyIds;
  final List<String> profileRefs;
  final double? thickness;
  final AiThicknessDirection? thicknessDirection;

  const AiSweepStep({
    required super.localId,
    required this.sketchFeatureId,
    required this.pathRefs,
    required this.mode,
    this.targetBodyIds = const [],
    this.profileRefs = const [],
    this.thickness,
    this.thicknessDirection,
  }) : super(kind: 'sweep');

  factory AiSweepStep.fromJson(Map<String, dynamic> json) => AiSweepStep(
        localId: json['local_id'] as String,
        sketchFeatureId: json['sketch_feature_id'] as String,
        pathRefs: _asStringList(json['path_refs']),
        mode: AiSweepMode.fromWire(json['mode'] as String),
        targetBodyIds: _asStringList(json['target_body_ids']),
        profileRefs: _asStringList(json['profile_refs']),
        thickness: _asDoubleOrNull(json['thickness']),
        thicknessDirection: _thicknessDirection(json),
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch_feature_id': sketchFeatureId,
        'path_refs': pathRefs,
        'mode': mode.wireValue,
        'target_body_ids': targetBodyIds,
        'profile_refs': profileRefs,
        if (thickness != null) 'thickness': thickness,
        if (thicknessDirection != null) 'thickness_direction': thicknessDirection!.wireValue,
      };
}

/// A typed size in an [AiSketch3DStep]: `length` (of the line between the two [points]) or `along` an [axis].
class AiSketch3DSize {
  final String kind;
  final List<String> points;
  final String? axis;
  final double value;

  const AiSketch3DSize({required this.kind, required this.points, this.axis, required this.value});

  factory AiSketch3DSize.fromJson(Map<String, dynamic> json) => AiSketch3DSize(
        kind: json['kind'] as String,
        points: _asStringList(json['points']),
        axis: json['axis'] as String?,
        value: _asDouble(json['value']),
      );

  Map<String, dynamic> toJson() => {'kind': kind, 'points': points, if (axis != null) 'axis': axis, 'value': value};
}

/// [AiSketch3DStep]'s box frame shorthand: [width] along X, [height] along Y, [depth] along Z, from the origin.
class AiBoxFrame {
  final double width;
  final double depth;
  final double height;
  final bool feet;

  const AiBoxFrame({required this.width, required this.depth, required this.height, this.feet = true});

  factory AiBoxFrame.fromJson(Map<String, dynamic> json) => AiBoxFrame(
        width: _asDouble(json['width']),
        depth: _asDouble(json['depth']),
        height: _asDouble(json['height']),
        feet: json['feet'] as bool? ?? true,
      );

  Map<String, dynamic> toJson() => {'width': width, 'depth': depth, 'height': height, 'feet': feet};
}

/// `Sketch3DStep`: a 3D sketch of named points (world mm) and the lines between them. The server checks it and builds it
/// (`app/document/ai_plan_sketch_3d.py`); a Sweep's `pathRefs` names a line of it as `<localId>/<name>-<name>`.
class AiSketch3DStep extends AiPlanStep {
  final Map<String, List<double>> points;
  final List<List<String>> lines;
  final Map<String, double> bends;
  final List<AiSketch3DSize> sizes;
  final AiBoxFrame? boxFrame;

  const AiSketch3DStep({
    required super.localId,
    this.points = const {},
    this.lines = const [],
    this.bends = const {},
    this.sizes = const [],
    this.boxFrame,
  }) : super(kind: 'sketch_3d');

  factory AiSketch3DStep.fromJson(Map<String, dynamic> json) => AiSketch3DStep(
        localId: json['local_id'] as String,
        points: {
          for (final e in ((json['points'] as Map<String, dynamic>?) ?? const {}).entries)
            e.key: [for (final v in e.value as List) _asDouble(v)],
        },
        lines: [for (final line in (json['lines'] as List?) ?? const []) _asStringList(line)],
        bends: {
          for (final e in ((json['bends'] as Map<String, dynamic>?) ?? const {}).entries) e.key: _asDouble(e.value),
        },
        sizes: [for (final s in (json['sizes'] as List?) ?? const []) AiSketch3DSize.fromJson(s as Map<String, dynamic>)],
        boxFrame: json['box_frame'] == null ? null : AiBoxFrame.fromJson(json['box_frame'] as Map<String, dynamic>),
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        if (points.isNotEmpty) 'points': points,
        if (lines.isNotEmpty) 'lines': lines,
        if (bends.isNotEmpty) 'bends': bends,
        if (sizes.isNotEmpty) 'sizes': [for (final s in sizes) s.toJson()],
        if (boxFrame != null) 'box_frame': boxFrame!.toJson(),
      };
}

/// Which lines of the sketch are of one section, in an [AiFabricationStep]. [lines] null means "all"; else each is
/// `<point>-<point>`. [section] and [material] are names in the server's catalogue; [family] its id, for a size two families have.
class AiFabricationMember {
  final List<String>? lines;
  final String section;
  final String? family;
  final String? material;
  final double turn;

  const AiFabricationMember({this.lines, required this.section, this.family, this.material, this.turn = 0});

  factory AiFabricationMember.fromJson(Map<String, dynamic> json) {
    // One line may be written as it is, without the list.
    final given = json['lines'];
    final lines = given == 'all' ? null : _asStringList(given is String ? [given] : given);
    return AiFabricationMember(
      lines: lines != null && lines.length == 1 && lines.single == 'all' ? null : lines,
      section: json['section'] as String,
      family: json['family'] as String?,
      material: json['material'] as String?,
      turn: json['turn'] == null ? 0 : _asDouble(json['turn']),
    );
  }

  Map<String, dynamic> toJson() => {
        'lines': lines ?? 'all',
        'section': section,
        if (family != null) 'family': family,
        if (material != null) 'material': material,
        if (turn != 0) 'turn': turn,
      };
}

/// How the members at a point meet, in an [AiFabricationStep].
class AiFabricationJoint {
  final String at;
  final String type;
  final List<String> order;
  final double? radius;

  const AiFabricationJoint({required this.at, required this.type, this.order = const [], this.radius});

  factory AiFabricationJoint.fromJson(Map<String, dynamic> json) => AiFabricationJoint(
        at: json['at'] as String,
        type: json['type'] as String,
        order: _asStringList(json['order']),
        radius: json['radius'] == null ? null : _asDouble(json['radius']),
      );

  Map<String, dynamic> toJson() => {'at': at, 'type': type, if (order.isNotEmpty) 'order': order, if (radius != null) 'radius': radius};
}

/// `FabricationStep`: a frame of catalogue sections along the lines of the [AiSketch3DStep] that [sketch] names. The server
/// checks and builds it (`app/document/ai_plan_fabrication.py`); a later step names one member's body as
/// `<localId>/<name>-<name>`.
class AiFabricationStep extends AiPlanStep {
  final String sketch;
  final List<AiFabricationMember> members;
  final List<AiFabricationJoint> joints;
  final double gap;

  const AiFabricationStep({
    required super.localId,
    required this.sketch,
    required this.members,
    this.joints = const [],
    this.gap = 0,
  }) : super(kind: 'fabrication');

  factory AiFabricationStep.fromJson(Map<String, dynamic> json) => AiFabricationStep(
        localId: json['local_id'] as String,
        sketch: json['sketch'] as String,
        members: [for (final m in json['members'] as List) AiFabricationMember.fromJson(m as Map<String, dynamic>)],
        joints: [for (final j in (json['joints'] as List?) ?? const []) AiFabricationJoint.fromJson(j as Map<String, dynamic>)],
        gap: json['gap'] == null ? 0 : _asDouble(json['gap']),
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sketch': sketch,
        'members': [for (final m in members) m.toJson()],
        if (joints.isNotEmpty) 'joints': [for (final j in joints) j.toJson()],
        if (gap != 0) 'gap': gap,
      };
}

/// `LoftStep` - lofts a solid through 2+ ordered [sections], each possibly
/// anchored to a different Sketch (see [AiLoftSectionStep]'s own doc
/// comment). [targetBodyIds]/[mode] follow the identical Boss/Cut
/// convention [AiExtrudeStep]/[AiRevolveStep]/[AiSweepStep] already use.
class AiLoftStep extends AiPlanStep {
  final List<AiLoftSectionStep> sections;
  final AiLoftMode mode;
  final bool ruled;
  final List<String> targetBodyIds;
  final double? thickness;
  /// Each guide is a chain: the local_ids of earlier sketch_line/sketch_arc/sketch_ellipse steps, in order.
  final List<List<String>> guideCurves;

  const AiLoftStep({
    required super.localId,
    required this.sections,
    required this.mode,
    this.ruled = false,
    this.targetBodyIds = const [],
    this.thickness,
    this.guideCurves = const [],
  }) : super(kind: 'loft');

  factory AiLoftStep.fromJson(Map<String, dynamic> json) => AiLoftStep(
        localId: json['local_id'] as String,
        sections: (json['sections'] as List).map((s) => AiLoftSectionStep.fromJson(s as Map<String, dynamic>)).toList(),
        mode: AiLoftMode.fromWire(json['mode'] as String),
        ruled: json['ruled'] as bool? ?? false,
        targetBodyIds: _asStringList(json['target_body_ids']),
        thickness: _asDoubleOrNull(json['thickness']),
        guideCurves: [
          for (final guide in (json['guide_curves'] as List? ?? const [])) _asStringList(guide),
        ],
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'sections': sections.map((s) => s.toJson()).toList(),
        'mode': mode.wireValue,
        'ruled': ruled,
        'target_body_ids': targetBodyIds,
        if (thickness != null) 'thickness': thickness,
        'guide_curves': guideCurves,
      };
}

class AiFilletStep extends AiPlanStep {
  final AiEdgeSelector edges;
  final double radius;

  const AiFilletStep({required super.localId, required this.edges, required this.radius}) : super(kind: 'fillet');

  factory AiFilletStep.fromJson(Map<String, dynamic> json) => AiFilletStep(
        localId: json['local_id'] as String,
        edges: AiEdgeSelector.fromJson(json['edges'] as Map<String, dynamic>),
        radius: _asDouble(json['radius']),
      );

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, 'edges': edges.toJson(), 'radius': radius};
}

class AiChamferStep extends AiPlanStep {
  final AiEdgeSelector edges;
  final double distance;

  const AiChamferStep({required super.localId, required this.edges, required this.distance}) : super(kind: 'chamfer');

  factory AiChamferStep.fromJson(Map<String, dynamic> json) => AiChamferStep(
        localId: json['local_id'] as String,
        edges: AiEdgeSelector.fromJson(json['edges'] as Map<String, dynamic>),
        distance: _asDouble(json['distance']),
      );

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, 'edges': edges.toJson(), 'distance': distance};
}

/// `ShellStep` (`ai_plan_schemas.py`) - hollows the solid Body `bodyOf` into
/// a thin-walled shell. No face-selector object analogous to `AiEdgeSelector`
/// exists (see `ShellStep`'s own doc comment in `ai_plan_schemas.py`):
/// `facesToRemove` reuses `AiCardinalDirection` directly - each entry names
/// exactly one planar face of `bodyOf`'s own current shape, resolved
/// server-side. `thicknessDirection` is a plain wire string ('outward'/
/// 'inward'/'symmetric'), mirroring `DocumentApiClient.createShellFeature`'s
/// own convention rather than a dedicated enum.
class AiShellStep extends AiPlanStep {
  final String bodyOf;
  final List<AiCardinalDirection> facesToRemove;
  final double thickness;
  final String thicknessDirection;

  const AiShellStep({
    required super.localId,
    required this.bodyOf,
    required this.facesToRemove,
    required this.thickness,
    this.thicknessDirection = 'outward',
  }) : super(kind: 'shell');

  factory AiShellStep.fromJson(Map<String, dynamic> json) => AiShellStep(
        localId: json['local_id'] as String,
        bodyOf: json['body_of'] as String,
        facesToRemove: [
          for (final direction in json['faces_to_remove'] as List) AiCardinalDirection.fromWire(direction as String),
        ],
        thickness: _asDouble(json['thickness']),
        thicknessDirection: json['thickness_direction'] as String? ?? 'outward',
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'body_of': bodyOf,
        'faces_to_remove': [for (final direction in facesToRemove) direction.wireValue],
        'thickness': thickness,
        'thickness_direction': thicknessDirection,
      };
}

class AiPatternStep extends AiPlanStep {
  final List<String> sourceBodyIds;
  final AiPatternType patternType;
  final AiAxisStep? direction1;
  final int count1;
  final double spacing1;
  final bool reverse1;
  final AiAxisStep? direction2;
  final int count2;
  final double spacing2;
  final bool reverse2;
  final AiAxisStep? axis;
  final int countAngular;
  final double angleTotal;
  final bool reverseAngular;
  final List<int> skipIndices;
  final AiMergeMode merge;
  final String? toolFeatureId;

  const AiPatternStep({
    required super.localId,
    required this.sourceBodyIds,
    this.patternType = AiPatternType.rectangular,
    this.direction1,
    this.count1 = 1,
    this.spacing1 = 0.0,
    this.reverse1 = false,
    this.direction2,
    this.count2 = 1,
    this.spacing2 = 0.0,
    this.reverse2 = false,
    this.axis,
    this.countAngular = 1,
    this.angleTotal = 360.0,
    this.reverseAngular = false,
    this.skipIndices = const [],
    this.merge = AiMergeMode.keepSeparate,
    this.toolFeatureId,
  }) : super(kind: 'pattern');

  factory AiPatternStep.fromJson(Map<String, dynamic> json) => AiPatternStep(
        localId: json['local_id'] as String,
        sourceBodyIds: _asStringList(json['source_body_ids']),
        patternType: json['pattern_type'] == null ? AiPatternType.rectangular : AiPatternType.fromWire(json['pattern_type'] as String),
        direction1: json['direction_1'] == null ? null : AiAxisStep.fromJson(json['direction_1'] as Map<String, dynamic>),
        count1: json['count_1'] == null ? 1 : _asInt(json['count_1']),
        spacing1: json['spacing_1'] == null ? 0.0 : _asDouble(json['spacing_1']),
        reverse1: json['reverse_1'] as bool? ?? false,
        direction2: json['direction_2'] == null ? null : AiAxisStep.fromJson(json['direction_2'] as Map<String, dynamic>),
        count2: json['count_2'] == null ? 1 : _asInt(json['count_2']),
        spacing2: json['spacing_2'] == null ? 0.0 : _asDouble(json['spacing_2']),
        reverse2: json['reverse_2'] as bool? ?? false,
        axis: json['axis'] == null ? null : AiAxisStep.fromJson(json['axis'] as Map<String, dynamic>),
        countAngular: json['count_angular'] == null ? 1 : _asInt(json['count_angular']),
        angleTotal: json['angle_total'] == null ? 360.0 : _asDouble(json['angle_total']),
        reverseAngular: json['reverse_angular'] as bool? ?? false,
        skipIndices: _asIntList(json['skip_indices']),
        merge: json['merge'] == null ? AiMergeMode.keepSeparate : AiMergeMode.fromWire(json['merge'] as String),
        toolFeatureId: json['tool_feature_id'] as String?,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'source_body_ids': sourceBodyIds,
        'pattern_type': patternType.wireValue,
        if (direction1 != null) 'direction_1': direction1!.toJson(),
        'count_1': count1,
        'spacing_1': spacing1,
        'reverse_1': reverse1,
        if (direction2 != null) 'direction_2': direction2!.toJson(),
        'count_2': count2,
        'spacing_2': spacing2,
        'reverse_2': reverse2,
        if (axis != null) 'axis': axis!.toJson(),
        'count_angular': countAngular,
        'angle_total': angleTotal,
        'reverse_angular': reverseAngular,
        'skip_indices': skipIndices,
        'merge': merge.wireValue,
        if (toolFeatureId != null) 'tool_feature_id': toolFeatureId,
      };
}

class AiMirrorStep extends AiPlanStep {
  final List<String> sourceBodyIds;
  final AiMirrorPlaneStep mirrorPlane;
  final AiMergeMode merge;
  final String? toolFeatureId;

  const AiMirrorStep({
    required super.localId,
    required this.sourceBodyIds,
    required this.mirrorPlane,
    this.merge = AiMergeMode.keepSeparate,
    this.toolFeatureId,
  }) : super(kind: 'mirror');

  factory AiMirrorStep.fromJson(Map<String, dynamic> json) => AiMirrorStep(
        localId: json['local_id'] as String,
        sourceBodyIds: _asStringList(json['source_body_ids']),
        mirrorPlane: AiMirrorPlaneStep.fromJson(json['mirror_plane'] as Map<String, dynamic>),
        merge: json['merge'] == null ? AiMergeMode.keepSeparate : AiMergeMode.fromWire(json['merge'] as String),
        toolFeatureId: json['tool_feature_id'] as String?,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'source_body_ids': sourceBodyIds,
        'mirror_plane': mirrorPlane.toJson(),
        'merge': merge.wireValue,
        if (toolFeatureId != null) 'tool_feature_id': toolFeatureId,
      };
}

/// One `point_refs` entry of a three-points [AiCreatePlaneStep] (origin scope O3b): the `localId` of a `sketch_point` step, or
/// the part origin (`{"fixed_point": "origin"}` on the wire).
class AiCreatePlanePoint {
  final String? localId;
  final bool isOrigin;

  const AiCreatePlanePoint.sketchPoint(String this.localId) : isOrigin = false;
  const AiCreatePlanePoint.origin()
      : localId = null,
        isOrigin = true;

  factory AiCreatePlanePoint.fromJson(Object? json) {
    if (json is String) return AiCreatePlanePoint.sketchPoint(json);
    if (json is Map && json['fixed_point'] == 'origin') return const AiCreatePlanePoint.origin();
    throw FormatException('A create_plane point is a sketch_point local_id or {"fixed_point": "origin"}: $json');
  }

  Object toJson() => isOrigin ? {'fixed_point': 'origin'} : localId!;
}

class AiCreatePlaneStep extends AiPlanStep {
  final AiCreatePlaneType planeType;
  final String? lineRef;
  final String? pointRef;
  final List<AiCreatePlanePoint> pointRefs;

  const AiCreatePlaneStep({
    required super.localId,
    required this.planeType,
    this.lineRef,
    this.pointRef,
    this.pointRefs = const [],
  }) : super(kind: 'create_plane');

  factory AiCreatePlaneStep.fromJson(Map<String, dynamic> json) => AiCreatePlaneStep(
        localId: json['local_id'] as String,
        planeType: AiCreatePlaneType.fromWire(json['plane_type'] as String),
        lineRef: json['line_ref'] as String?,
        pointRef: json['point_ref'] as String?,
        pointRefs: [for (final p in (json['point_refs'] as List? ?? const [])) AiCreatePlanePoint.fromJson(p)],
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'plane_type': planeType.wireValue,
        if (lineRef != null) 'line_ref': lineRef,
        if (pointRef != null) 'point_ref': pointRef,
        'point_refs': [for (final p in pointRefs) p.toJson()],
      };
}

/// `MergeStep` - fuses every Body named in [bodyIds] (2+ required) into one.
class AiMergeStep extends AiPlanStep {
  final List<String> bodyIds;

  const AiMergeStep({required super.localId, required this.bodyIds}) : super(kind: 'merge');

  factory AiMergeStep.fromJson(Map<String, dynamic> json) => AiMergeStep(
        localId: json['local_id'] as String,
        bodyIds: _asStringList(json['body_ids']),
      );

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, 'body_ids': bodyIds};
}

/// `BooleanStep` - Subtract/Common between [targetBodyIds] and [toolBodyIds]
/// (both already-built, independent Bodies - unlike a Cut-mode Extrude/
/// Revolve/Sweep/Loft, which cuts using a profile being built right now).
class AiBooleanStep extends AiPlanStep {
  final AiBooleanOperation operation;
  final List<String> targetBodyIds;
  final List<String> toolBodyIds;
  final bool consumeToolBodies;

  const AiBooleanStep({
    required super.localId,
    required this.operation,
    required this.targetBodyIds,
    required this.toolBodyIds,
    this.consumeToolBodies = true,
  }) : super(kind: 'boolean');

  factory AiBooleanStep.fromJson(Map<String, dynamic> json) => AiBooleanStep(
        localId: json['local_id'] as String,
        operation: AiBooleanOperation.fromWire(json['operation'] as String),
        targetBodyIds: _asStringList(json['target_body_ids']),
        toolBodyIds: _asStringList(json['tool_body_ids']),
        consumeToolBodies: json['consume_tool_bodies'] as bool? ?? true,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'operation': operation.wireValue,
        'target_body_ids': targetBodyIds,
        'tool_body_ids': toolBodyIds,
        'consume_tool_bodies': consumeToolBodies,
      };
}

/// `DeleteBodyStep` - removes every Body named in [bodyIds] (1+ required)
/// entirely. Produces no Body of its own - never a valid `target_body_ids`/
/// `source_body_ids`/`edges.of` reference for a later step.
class AiDeleteBodyStep extends AiPlanStep {
  final List<String> bodyIds;

  const AiDeleteBodyStep({required super.localId, required this.bodyIds}) : super(kind: 'delete_body');

  factory AiDeleteBodyStep.fromJson(Map<String, dynamic> json) => AiDeleteBodyStep(
        localId: json['local_id'] as String,
        bodyIds: _asStringList(json['body_ids']),
      );

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, 'body_ids': bodyIds};
}

/// `ScaleBodyStep` - uniformly scales [bodyId] by [factor] (> 0) about its
/// own bounding-box centre.
class AiScaleBodyStep extends AiPlanStep {
  final String bodyId;
  final double factor;

  const AiScaleBodyStep({required super.localId, required this.bodyId, this.factor = 1.0}) : super(kind: 'scale_body');

  factory AiScaleBodyStep.fromJson(Map<String, dynamic> json) => AiScaleBodyStep(
        localId: json['local_id'] as String,
        bodyId: json['body_id'] as String,
        factor: json['factor'] == null ? 1.0 : _asDouble(json['factor']),
      );

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, 'body_id': bodyId, 'factor': factor};
}

/// `MoveBodyStep` ("Move/Copy Body") - translates [bodyId] by [delta] and/or
/// rotates it [rotationAngleDegrees] around [rotationAxis]. [makeCopy]
/// (default false) modifies [bodyId] in place; true mints a new Body instead.
class AiMoveBodyStep extends AiPlanStep {
  final String bodyId;
  final List<double> delta;
  final AiAxisStep? rotationAxis;
  final double rotationAngleDegrees;
  final bool makeCopy;

  const AiMoveBodyStep({
    required super.localId,
    required this.bodyId,
    this.delta = const [0.0, 0.0, 0.0],
    this.rotationAxis,
    this.rotationAngleDegrees = 0.0,
    this.makeCopy = false,
  }) : super(kind: 'move_body');

  factory AiMoveBodyStep.fromJson(Map<String, dynamic> json) => AiMoveBodyStep(
        localId: json['local_id'] as String,
        bodyId: json['body_id'] as String,
        delta: json['delta'] == null
            ? const [0.0, 0.0, 0.0]
            : (json['delta'] as List).map((e) => (e as num).toDouble()).toList(),
        rotationAxis: json['rotation_axis'] == null
            ? null
            : AiAxisStep.fromJson(json['rotation_axis'] as Map<String, dynamic>),
        rotationAngleDegrees: json['rotation_angle_degrees'] == null ? 0.0 : _asDouble(json['rotation_angle_degrees']),
        makeCopy: json['make_copy'] as bool? ?? false,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'body_id': bodyId,
        'delta': delta,
        if (rotationAxis != null) 'rotation_axis': rotationAxis!.toJson(),
        'rotation_angle_degrees': rotationAngleDegrees,
        'make_copy': makeCopy,
      };
}

/// `MateStep` (`ai_plan_schemas.py`, `docs/assembly-scope.md` §2k) - creates
/// a Mate between two already-placed Occurrences on the Part being edited.
/// See [AiMateEntityRefStep]'s own doc comment for why every reference is
/// scoped to an *existing* Occurrence only.
class AiMateStep extends AiPlanStep {
  final AiMateType type;
  final List<AiMateEntityRefStep> references;
  final double? value;
  final bool flipped;

  const AiMateStep({
    required super.localId,
    required this.type,
    required this.references,
    this.value,
    this.flipped = false,
  }) : super(kind: 'mate');

  factory AiMateStep.fromJson(Map<String, dynamic> json) => AiMateStep(
        localId: json['local_id'] as String,
        type: AiMateType.fromWire(json['type'] as String),
        references: (json['references'] as List)
            .map((r) => AiMateEntityRefStep.fromJson(r as Map<String, dynamic>))
            .toList(),
        value: _asDoubleOrNull(json['value']),
        flipped: json['flipped'] as bool? ?? false,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'type': type.wireValue,
        'references': references.map((r) => r.toJson()).toList(),
        if (value != null) 'value': value,
        'flipped': flipped,
      };
}

/// `MoveComponentStep` (`ai_plan_schemas.py`, `docs/assembly-scope.md` §2k) -
/// follows [AiMoveBodyStep]'s template one level up (components instead of
/// bodies), but its own placement shape mirrors `RigidTransform` directly - a
/// free world-space rotation axis, never a sketch-line-derived one - and a
/// whole-value replace, never a delta (see the Python class's own docstring).
/// [occurrenceId] is `existing:<occurrence_id>` or a bare [AiAddComponentStep]
/// `localId` from earlier in this same plan (Phase 18).
class AiMoveComponentStep extends AiPlanStep {
  final String occurrenceId;
  final List<double> translation;
  final List<double> rotationAxis;
  final double rotationAngleDegrees;

  const AiMoveComponentStep({
    required super.localId,
    required this.occurrenceId,
    this.translation = const [0.0, 0.0, 0.0],
    this.rotationAxis = const [0.0, 0.0, 1.0],
    this.rotationAngleDegrees = 0.0,
  }) : super(kind: 'move_component');

  factory AiMoveComponentStep.fromJson(Map<String, dynamic> json) => AiMoveComponentStep(
        localId: json['local_id'] as String,
        occurrenceId: json['occurrence_id'] as String,
        translation: json['translation'] == null
            ? const [0.0, 0.0, 0.0]
            : (json['translation'] as List).map((e) => (e as num).toDouble()).toList(),
        rotationAxis: json['rotation_axis'] == null
            ? const [0.0, 0.0, 1.0]
            : (json['rotation_axis'] as List).map((e) => (e as num).toDouble()).toList(),
        rotationAngleDegrees: json['rotation_angle_degrees'] == null ? 0.0 : _asDouble(json['rotation_angle_degrees']),
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'occurrence_id': occurrenceId,
        'translation': translation,
        'rotation_axis': rotationAxis,
        'rotation_angle_degrees': rotationAngleDegrees,
      };
}

/// `HideComponentStep` (`ai_plan_schemas.py`, `docs/assembly-scope.md` §2k) -
/// hides [occurrenceId] (`existing:<occurrence_id>` or a bare
/// [AiAddComponentStep] `localId` from earlier in this same plan, Phase 18)
/// for real, via the widened `OccurrenceTransformUpdate` PATCH.
class AiHideComponentStep extends AiPlanStep {
  final String occurrenceId;

  const AiHideComponentStep({required super.localId, required this.occurrenceId}) : super(kind: 'hide_component');

  factory AiHideComponentStep.fromJson(Map<String, dynamic> json) => AiHideComponentStep(
        localId: json['local_id'] as String,
        occurrenceId: json['occurrence_id'] as String,
      );

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, 'occurrence_id': occurrenceId};
}

/// `IsolateComponentStep` (`ai_plan_schemas.py`, `docs/assembly-scope.md`
/// §2k) - hides every *other* top-level Occurrence of [occurrenceId]'s own
/// Part and un-hides [occurrenceId] itself, for real - see that Python
/// class's own docstring for how this differs from the client's session-only
/// Isolate toggle. [occurrenceId] is `existing:<occurrence_id>` or a bare
/// [AiAddComponentStep] `localId` from earlier in this same plan (Phase 18).
class AiIsolateComponentStep extends AiPlanStep {
  final String occurrenceId;

  const AiIsolateComponentStep({required super.localId, required this.occurrenceId})
      : super(kind: 'isolate_component');

  factory AiIsolateComponentStep.fromJson(Map<String, dynamic> json) => AiIsolateComponentStep(
        localId: json['local_id'] as String,
        occurrenceId: json['occurrence_id'] as String,
      );

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, 'occurrence_id': occurrenceId};
}

/// `ComponentPatternAxisSchema` (`app.document.schemas`) - [AiPatternComponentStep.axis].
/// A free world-space origin + direction (unlike [AiAxisStep], never
/// resolved from Sketch geometry) - mirrored standalone here rather than
/// imported from `document_api_client.dart`'s identically-shaped
/// `ComponentPatternAxisDto`, matching this file's own "no dependency on
/// any other file, mirror everything needed directly" convention (this
/// file's own module docstring).
class AiComponentPatternAxisStep {
  final List<double> origin;
  final List<double> direction;

  const AiComponentPatternAxisStep({
    this.origin = const [0.0, 0.0, 0.0],
    this.direction = const [0.0, 0.0, 1.0],
  });

  factory AiComponentPatternAxisStep.fromJson(Map<String, dynamic> json) => AiComponentPatternAxisStep(
        origin: json['origin'] == null
            ? const [0.0, 0.0, 0.0]
            : (json['origin'] as List).map((e) => (e as num).toDouble()).toList(),
        direction: json['direction'] == null
            ? const [0.0, 0.0, 1.0]
            : (json['direction'] as List).map((e) => (e as num).toDouble()).toList(),
      );

  Map<String, dynamic> toJson() => {'origin': origin, 'direction': direction};
}

/// `PatternComponentStep` (`ai_plan_schemas.py`, Phase 14 - `docs/assembly-
/// scope.md` §6 `[1] partial`) - mirrors `ComponentPatternCreate`
/// (`app.document.schemas`) directly, creating a `ComponentPattern`
/// repeating one or more already-placed Occurrences. [sourceOccurrenceIds]
/// entries are `existing:<occurrence_id>` only *by this client's own
/// vocabulary convention* - the backend's `_PlanValidator._lookup_occurrence`
/// already resolves a bare [AiAddComponentStep] `localId` here too (Phase 18
/// landed it for free), but this client deliberately doesn't advertise or
/// exercise that combination yet; Phase 19 is the dedicated phase for
/// relaxing this and testing it end to end (`[1]`'s remaining half).
class AiPatternComponentStep extends AiPlanStep {
  final List<String> sourceOccurrenceIds;
  final String patternType;
  final List<double> direction;
  final int count;
  final double spacing;
  final bool reverse;
  final AiComponentPatternAxisStep? axis;
  final int countAngular;
  final double angleTotal;
  final bool reverseAngular;
  final List<int> skipIndices;
  final bool orientWithRotation;

  const AiPatternComponentStep({
    required super.localId,
    required this.sourceOccurrenceIds,
    this.patternType = 'linear',
    this.direction = const [1.0, 0.0, 0.0],
    this.count = 1,
    this.spacing = 0.0,
    this.reverse = false,
    this.axis,
    this.countAngular = 1,
    this.angleTotal = 360.0,
    this.reverseAngular = false,
    this.skipIndices = const [],
    this.orientWithRotation = true,
  }) : super(kind: 'pattern_component');

  factory AiPatternComponentStep.fromJson(Map<String, dynamic> json) => AiPatternComponentStep(
        localId: json['local_id'] as String,
        sourceOccurrenceIds: _asStringList(json['source_occurrence_ids']),
        patternType: json['pattern_type'] as String? ?? 'linear',
        direction: json['direction'] == null
            ? const [1.0, 0.0, 0.0]
            : (json['direction'] as List).map((e) => (e as num).toDouble()).toList(),
        count: json['count'] == null ? 1 : _asInt(json['count']),
        spacing: json['spacing'] == null ? 0.0 : _asDouble(json['spacing']),
        reverse: json['reverse'] as bool? ?? false,
        axis: json['axis'] == null ? null : AiComponentPatternAxisStep.fromJson(json['axis'] as Map<String, dynamic>),
        countAngular: json['count_angular'] == null ? 1 : _asInt(json['count_angular']),
        angleTotal: json['angle_total'] == null ? 360.0 : _asDouble(json['angle_total']),
        reverseAngular: json['reverse_angular'] as bool? ?? false,
        skipIndices: _asIntList(json['skip_indices']),
        orientWithRotation: json['orient_with_rotation'] as bool? ?? true,
      );

  @override
  Map<String, dynamic> toJson() => {
        'local_id': localId,
        'kind': kind,
        'source_occurrence_ids': sourceOccurrenceIds,
        'pattern_type': patternType,
        'direction': direction,
        'count': count,
        'spacing': spacing,
        'reverse': reverse,
        if (axis != null) 'axis': axis!.toJson(),
        'count_angular': countAngular,
        'angle_total': angleTotal,
        'reverse_angular': reverseAngular,
        'skip_indices': skipIndices,
        'orient_with_rotation': orientWithRotation,
      };
}

/// `GearRequestStep` - routing only (`00-conventions.md`'s "Gear-request
/// routing"). Carries gear parameters opaquely (module, tooth count, etc.)
/// since neither this file nor workstream 5's validator ever inspects them
/// - `ConfigDict(extra="allow")` on the Python side becomes [parameters]
/// here, holding every JSON key except `local_id`/`kind`.
class AiGearRequestStep extends AiPlanStep {
  final Map<String, dynamic> parameters;

  const AiGearRequestStep({required super.localId, this.parameters = const {}}) : super(kind: 'gear_request');

  factory AiGearRequestStep.fromJson(Map<String, dynamic> json) {
    final parameters = Map<String, dynamic>.from(json)
      ..remove('local_id')
      ..remove('kind');
    return AiGearRequestStep(localId: json['local_id'] as String, parameters: parameters);
  }

  @override
  Map<String, dynamic> toJson() => {'local_id': localId, 'kind': kind, ...parameters};
}

/// `PlanValidateRequest`/the wire shape's top-level `{"version": 1, "steps":
/// [...]}` object (`ai_plan_schemas.py`) - the finished structured plan
/// `AiTurnResult.plan` holds once the scoping conversation is complete.
/// One entry of a plan's optional top-level `intended_motion`: a component that is meant to move (a wheel on its
/// axle, a swivel), so the completeness check (`ai_assembly_report.dart`) does not push the model to lock it.
/// [component] is an `add_component` `local_id`, `existing:<id>`, or the component's name; [motion] is free text. For
/// the report and the model only, never the solver: it is not sent to the backend.
class AiIntendedMotion {
  final String component;
  final String motion;

  const AiIntendedMotion({required this.component, required this.motion});

  Map<String, dynamic> toJson() => {'component': component, 'motion': motion};
}

class AiGenerationPlan {
  final int version;
  final List<AiPlanStep> steps;

  /// Optional top-level `intended_motion` (see [AiIntendedMotion]); empty when the plan has none.
  final List<AiIntendedMotion> intendedMotion;

  const AiGenerationPlan({this.version = 1, required this.steps, this.intendedMotion = const []});

  /// Unknown top-level fields are ignored, as before; `intended_motion` is read when it is a list of
  /// `{component, motion}` objects (malformed entries are skipped, not an error: it is advice, not a step). A plan
  /// may have no steps only when it declares an intended motion (a follow-up mates turn that adds nothing).
  factory AiGenerationPlan.fromJson(Map<String, dynamic> json) {
    final intended = <AiIntendedMotion>[
      for (final entry in (json['intended_motion'] is List ? json['intended_motion'] as List : const []))
        if (entry is Map && entry['component'] is String && entry['motion'] is String)
          AiIntendedMotion(component: entry['component'] as String, motion: entry['motion'] as String),
    ];
    final rawSteps = json['steps'];
    if (rawSteps is! List || (rawSteps.isEmpty && intended.isEmpty)) {
      throw const FormatException('Plan has no steps');
    }
    return AiGenerationPlan(
      version: json['version'] == null ? 1 : _asInt(json['version']),
      steps: rawSteps.map((s) => AiPlanStep.fromJson(s as Map<String, dynamic>)).toList(),
      intendedMotion: intended,
    );
  }

  /// The wire shape sent to the backend's validate/execute path. `intended_motion` is left out unless
  /// [includeIntendedMotion] (the backend ignores unknown top-level fields, `test_validate_ignores_an_unknown_top_level_field`,
  /// but it is not for the solver, so it does not travel).
  Map<String, dynamic> toJson({bool includeIntendedMotion = false}) => {
        'version': version,
        'steps': steps.map((s) => s.toJson()).toList(),
        if (includeIntendedMotion && intendedMotion.isNotEmpty)
          'intended_motion': intendedMotion.map((m) => m.toJson()).toList(),
      };

  AiPlanStep? stepById(String localId) {
    for (final step in steps) {
      if (step.localId == localId) return step;
    }
    return null;
  }
}
