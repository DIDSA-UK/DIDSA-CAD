"""AI Modelling workstream 5: `POST /document/parts/{part_id}/ai-plan/
validate`'s implementation - see docs/ai-modelling/05-backend-plan-
validation.md for the endpoint's own spec/rationale.

Builds a **scratch copy** of the Part's Feature list and walks the plan's
steps in order, calling the *existing* `resolve_X`/`resolve_X_from_bodies`
functions (`app.document.fillet`/`chamfer`/`shell`/`revolve`/`sweep`/`mirror`/
`pattern`/`create_plane`, plus `app.document.extrude`'s own lower-level
`resolve_feature_tool_shape` for Extrude, which has no standalone
`resolve_extrude` wrapper) against that scratch copy - the exact same
functions every real create-Feature router endpoint already validates
against, so a step that dry-run-passes here behaves identically once
workstream 4's translator executes it for real. **Never** calls
`replace_document`, `part.add_feature` on the *real* Part, or anything
else that mutates real stored state.

Each step is validated in the order given, short-circuiting on the first
structural failure a later step's own reference would need (see `_lookup`/
`_lookup_body` below) - mirrors how the real translator also stops at the
first real failure, so dry-run and real execution behave the same way
given the same plan.

Reference *kind*-checking (03's own locked schema rule, closing the gap a
throwaway spike script's validator missed - see 03's "Spike findings" and
05's own "Real finding from spike 1"): every lookup below names the exact
set of step `kind`s a given field may reference, not just "some earlier
local_id" - an `extrude.sketch_feature_id` must resolve to a `sketch` step
(never a `sketch_point`/etc.), an `extrude.profile_refs` entry must
resolve to a Line/Circle/Arc/Ellipse entity step (never a bare `sketch`
step, never a `sketch_rectangle`/`sketch_polygon`/`sketch_slot` step
directly - the real `select_profiles` only accepts an anchor entity of
that narrower set), a `fillet.edges.of`/`target_body_ids`/
`source_body_ids` entry must resolve to a Body-producing step kind (never
a `sketch`, `create_plane`, `fillet`, `chamfer`, or `shell` step) - a
`shell.body_of` entry follows the exact same rule (see `ShellStep`'s own
docstring in `ai_plan_schemas.py`).

Existing-Part editing (docs/ai-modelling/09-existing-part-editing.md): any
field above that resolves a plan-local `local_id` may *also* hold a string
of the form `existing:<real_id>`, naming a real Feature already in `part`
instead of a step earlier in this same plan - resolved by `_lookup_existing`
below rather than `self.resolved`. No schema/field-shape change anywhere -
every such field was already a plain `str`/`str | None`, so only this
module's own resolution logic changes. Scope is deliberately narrower than
a plan-local reference: only a Body-producing Feature, a Plane-producing
one, or a whole Sketch (as a `sketch_feature_id` anchor for brand-new
sketch-entity steps) may be named this way - an existing Sketch's own
individual Points/Lines/Circles/etc. are never directly referenceable (see
`_lookup_existing`'s own doc comment for the full rule). A step's own
`local_id` may never itself start with `existing:` - that prefix is
reserved (`reserved_local_id_prefix`, checked in `_run_step`).
"""

import dataclasses
import math
import uuid
from collections.abc import Callable
from dataclasses import dataclass

from fastapi import HTTPException

from app.document.ai_plan_edges import (
    resolve_edge_selector,
    resolve_face_selector,
    resolve_mate_face_selector,
    resolve_mate_face_selector_with_distance,
)
from app.document.ai_plan_sketch_3d import PlanSketchError, line_id, build as build_sketch_3d
from app.document.ai_plan_schemas import (
    AddComponentStep,
    AxisStep,
    BooleanStep,
    ChamferStep,
    CreatePlaneStep,
    DeleteBodyStep,
    EdgeSelector,
    EdgeSelectorKind,
    ExtrudeStep,
    FabricationStep,
    FilletStep,
    GearRequestStep,
    HideComponentStep,
    IsolateComponentStep,
    LoftSectionStep,
    LoftStep,
    MateEntityRefStep,
    MateFaceSelector,
    MidplaneRefStep,
    MateStep,
    MergeStep,
    MirrorPlaneStep,
    MirrorStep,
    MoveBodyStep,
    MoveComponentStep,
    OriginPointStep,
    PatternComponentStep,
    PatternStep,
    PlanStep,
    RevolveStep,
    ScaleBodyStep,
    ShellStep,
    SketchArcStep,
    SketchCircleStep,
    SketchEllipseStep,
    SketchLineStep,
    SketchPointStep,
    SketchPolygonStep,
    SketchRectangleStep,
    SketchSlotStep,
    Sketch3DStep,
    SketchStep,
    StepResult,
    SweepStep,
)
from app.document.schemas import SubShapeRefSchema
from app.document.chamfer import resolve_chamfer
from app.document.create_plane import resolve_create_plane
from app.document.extrude import EXTRUDABLE_STATUSES, compute_part_bodies, resolve_feature_tool_shape, select_profiles
from app.document.fabrication import body_id_of
from app.document.fillet import resolve_fillet
from app.document.loft import resolve_loft
from app.document.mirror import resolve_mirror
from app.document.assembly import mate_ref_tops
from app.document.models import (
    AxisRef,
    BooleanFeature,
    ChamferFeature,
    ComponentPattern,
    ComponentPatternType,
    CreatePlaneFeature,
    DeleteBodyFeature,
    Document,
    ExtrudeEnd,
    ExtrudeFeature,
    FabricationFeature,
    ExtrudeType,
    Feature,
    FilletFeature,
    FixedPoint,
    LoftFeature,
    LoftMode,
    LoftSection,
    Mate,
    MateEntityRef,
    MidplaneRef,
    MateType,
    COUPLER_TYPES,
    LIMIT_TYPES,
    MergeFeature,
    MirrorFeature,
    MoveBodyFeature,
    Occurrence,
    Part,
    PatternFeature,
    PlaneRef,
    PlaneType,
    SketchOrEdgeRef,
    PointRef,
    Produces,
    RevolveFeature,
    RevolveMode,
    RigidTransform,
    ScaleBodyFeature,
    ShellFeature,
    Sketch3DEntityRef,
    Sketch3DEntityType,
    Sketch3DFeature,
    SketchFeature,
    SubShapeType,
    SweepFeature,
    SweepMode,
)
from app.document.move_body import resolve_move_body
from app.document.native_format import sketch_from_dict, sketch_to_dict
from app.document.pattern import resolve_pattern
from app.document.revolve import resolve_revolve
from app.document.scale_body import resolve_scale_body
from app.document.shell import resolve_shell
from app.document.sweep import resolve_sweep
from app.sketch.models import SketchEntityRef, SketchEntityType
from app.sketch.profile import ProfileStatus, detect_profile, with_islands
from app.sketch.router import create_constraint as _create_sketch_constraint
from app.sketch.router import update_constraint_value as _update_sketch_constraint_value
from app.sketch.schemas import ConstraintValueUpdate, DistanceConstraintCreate
from app.sketch.store import add_sketch, create_sketch, delete_sketch, get_sketch_or_404
from OCC.Core.TopoDS import TopoDS_Shape

# Existing-Part editing (docs/ai-modelling/09-existing-part-editing.md): the
# reserved local_id prefix a plan step's own field may use *instead of* a
# plan-local id, to name a real Feature already in the Part being edited -
# see `_PlanValidator._lookup_existing` below for the full resolution rule.
_EXISTING_ID_PREFIX = "existing:"

# Every step kind whose Feature actually produces a Body - the only kinds
# a `target_body_ids`/`source_body_ids`/`edges.of`/`tool_feature_id`
# reference may resolve to. `gear_request` is included (a routed gear
# request does produce a real Body once the translator runs it for real)
# but is never itself dry-run-resolvable here - see `_lookup_body`.
# `delete_body` is deliberately excluded - `DeleteBodyFeature.produces ==
# Produces.NONE`, it removes geometry rather than contributing any.
_BODY_PRODUCING_KINDS = frozenset(
    {
        "extrude",
        "revolve",
        "sweep",
        "pattern",
        "mirror",
        "gear_request",
        "loft",
        "merge",
        "boolean",
        "scale_body",
        "move_body",
        # Many bodies, and none under its own id: a step names one as `<local_id>/<point>-<point>` (`_member_body`).
        "fabrication",
    }
)

# The entity kinds `select_profiles`/Sweep's own `path_refs` gate accept -
# mirrors `app.document.extrude.select_profiles`'s own accepted
# SketchEntityType set and `app.document.router._SWEEP_PATH_ENTITY_TYPES`
# respectively, both minus Spline/Text (out of v1 generation scope per
# 00-conventions.md).
_PROFILE_ELIGIBLE_KINDS = frozenset({"sketch_line", "sketch_circle", "sketch_arc", "sketch_ellipse"})
_PATH_ELIGIBLE_KINDS = frozenset({"sketch_line", "sketch_arc", "sketch_ellipse"})

_ENTITY_TYPE_FOR_KIND: dict[str, SketchEntityType] = {
    "sketch_line": SketchEntityType.LINE,
    "sketch_circle": SketchEntityType.CIRCLE,
    "sketch_arc": SketchEntityType.ARC,
    "sketch_ellipse": SketchEntityType.ELLIPSE,
    "sketch_polygon": SketchEntityType.POLYGON,
    "sketch_slot": SketchEntityType.SLOT,
    "sketch_rectangle": SketchEntityType.RECTANGLE,
}


# The API's machine-readable Extrude / Sweep / Revolve errors, as something the plan's author can act on (docs/extrude-scope.md).
_WALL_ADVICE = {
    "too_thick": "the wall is too thick for this shape: use a smaller thickness",
    "overlaps": "the wall would run into itself: use a smaller thickness, the other thickness_direction, or a simpler outline",
    "crosses_axis": "the wall would cross the axis: use a smaller thickness, or thickness_direction \"outward\" (away from the axis)",
    "near_axis": "the wall comes too close to the axis: move the sketch further from it or use a smaller thickness",
    "inward_collapsed": "nothing is left inside the wall: use a smaller thickness",
}


def _with_advice(detail: dict) -> dict:
    """`detail` with a `message`, for the errors that only carry a `type` and `reason` / `with`. One that has a message is unchanged."""
    if "message" in detail:
        return detail
    kind = detail.get("type")
    if kind in ("thin_extrude_failed", "thin_sweep_failed", "thin_revolve_failed"):
        message = _WALL_ADVICE.get(detail.get("reason"), "the wall could not be built: use a smaller thickness or a simpler outline")
    elif kind == "direction_in_sketch_plane":
        message = "direction lies in the sketch plane: choose one that leaves it (on XY that is z), or leave direction out"
    elif kind == "draft_not_supported":
        message = f"draft_angle cannot be combined with {detail.get('with')}: remove one of the two"
    elif kind == "draft_extrude_failed":
        message = "the sides cannot be tapered like this: use a smaller draft_angle, a shorter distance or a simpler outline"
    elif kind == "through_all_needs_cut":
        message = "through_all is only for a cut: give a boss an end_distance and leave end_type out"
    else:
        return detail
    return {**detail, "message": message}


class _StepError(Exception):
    """Raised by this module's own hand-rolled checks (unknown/wrong-kind
    local_id references, the depends-on-failed-step short-circuit,
    payload-shape checks with no real-backend equivalent to reuse) -
    caught by `_run_step` the same way a real `HTTPException` from a
    `resolve_X` call is, so both end up as one uniform `StepResult`."""

    def __init__(self, detail: dict):
        super().__init__(detail)
        self.detail = detail


@dataclass
class _Resolved:
    kind: str
    feature_id: str | None = None  # real Feature id (sketch/extrude/revolve/sweep/fillet/chamfer/pattern/mirror/create_plane)
    sketch_id: str | None = None  # real Sketch id (sketch steps only)
    point_id: str | None = None  # real Point id (sketch_point steps only)
    entity_id: str | None = None  # real entity id (other sketch-entity steps)
    owning_sketch_id: str | None = None  # the real Sketch id a point/entity belongs to
    # fillet/chamfer steps only - see `StepResult.resolved_edges`'s own doc
    # comment for why `body_id` here is a local_id, not this scratch pass's
    # own Feature id.
    resolved_edges: list[SubShapeRefSchema] | None = None
    # extrude/revolve/sweep steps only - see `StepResult.hole_count`'s own
    # doc comment.
    hole_count: int | None = None
    # mate steps only, Phase 14 (`docs/assembly-scope.md` §6 `[3]`) - see
    # `StepResult.resolved_mate_references`'s own doc comment.
    resolved_mate_references: list[SubShapeRefSchema | None] | None = None
    # shell steps only - see `StepResult.resolved_faces`'s own doc comment.
    resolved_faces: list[SubShapeRefSchema] | None = None
    # sketch_3d steps only: the ids of its lines. With `warnings`, what the dry run has to say (loose ends, points a size moved).
    line_ids: frozenset[str] = frozenset()
    warnings: list[str] | None = None
    # fabrication steps only: the body ids of each line's member by line id, the piece from the line's start first; and the report.
    member_bodies: dict[str, list[str]] | None = None
    report: list[str] | None = None


class _PlanValidator:
    def __init__(self, part: Part, disabled_kinds: frozenset[str] = frozenset(), document: Document | None = None):
        # Multi-part/assembly overhaul, Phase D2 (docs/ai-modelling/13-
        # multi-part-assembly-overhaul.md): the current session's own
        # Document (every Part currently loaded, keyed by id -
        # `app.document.store.get_document()`), needed so a Mate step's
        # `edge_selector` can resolve against a *placed Occurrence's* own
        # target Part, not just `self.part`'s own root content - see
        # `_resolve_occurrence_target_part` below. Optional and `None` by
        # default (every pre-Phase-D2 direct caller of this class, e.g.
        # `validate_ai_plan`'s own default, keeps working unchanged) -
        # `edge_selector` on a non-root occurrence_id simply stays
        # unresolvable without it, the same behavior this class always had.
        # Spiked directly against the actual code before writing this
        # (`docs/ai-modelling/13-multi-part-assembly-overhaul.md`'s own
        # Phase D2 write-up): no new wire payload is needed at all - once a
        # multi-file assembly graph is composed and imported
        # (`POST /document/import/native`), every Part it contains already
        # lives in this same session's `Document.parts` (`app.document.
        # store.get_document()` is a per-session singleton, not a fresh
        # per-request fetch) - `Occurrence.part_id` already resolves into
        # it directly, exactly the same session-local cross-reference
        # `native_format.py`'s own `_resolve_occurrence_part_ids` already
        # trusts elsewhere.
        self.document = document
        # Assembly support Phase 8 (`docs/assembly-scope.md` §2k): `Occurrence`
        # is a mutable dataclass, so a plain `list(part.occurrences)` would
        # only copy the *list*, leaving every element the same object the
        # real Part's own `occurrences` list holds - `_handle_move_component`/
        # `_handle_hide_component`/`_handle_isolate_component` mutate their
        # target Occurrence's own `transform`/`hidden` fields directly (the
        # same "scratch copy, never touch real state" contract this module's
        # docstring already promises for Features), which would otherwise
        # corrupt the real, live Part during a *dry-run* validate call.
        # `dataclasses.replace` gives each one a genuinely independent copy -
        # cheap, since `RigidTransform` itself is frozen/immutable.
        # Not on the scratch Part below: only what a member without a material is counted as, in a fabrication's report.
        self.default_material = part.default_material
        self.part = Part(
            id=part.id,
            name=part.name,
            features=list(part.features),
            occurrences=[dataclasses.replace(o) for o in part.occurrences],
            mates=list(part.mates),
        )
        self.resolved: dict[str, _Resolved] = {}
        self.failed: set[str] = set()
        # AI Settings -> Tools toggle enforcement: every `kind` the client
        # has currently turned off. Checked once in `_run_step`, before any
        # `_HANDLERS` dispatch - see `PlanValidateRequest.disabled_kinds`'s
        # own doc comment for why this exists (a prompt-only toggle is not
        # enforcement; this is the one place both the standalone Validate
        # call and `PlanTranslator.execute`'s own internal pre-flight
        # validate share).
        self.disabled_kinds = disabled_kinds
        self._scratch_sketch_ids: list[str] = []
        # Existing-Part editing: every real Feature already in the Part
        # being edited, by id - built once here rather than re-scanning
        # `self.part.features` on every `existing:` lookup. `part.features`
        # (not `self.part.features`) is used deliberately - same objects
        # either way (the scratch Part above is a shallow copy), but this
        # makes the intent ("the Part's real, pre-existing Features") clear
        # regardless of which list a future edit reads from.
        self._existing_by_id: dict[str, Feature] = {f.id: f for f in part.features}
        # Assembly support Phase 8 (`docs/assembly-scope.md` §2k): every real
        # Occurrence already on the Part being edited, by id - built from the
        # *scratch* copy above (not `part.occurrences`), so `_lookup_occurrence`
        # returns the same mutable-but-scratch object every `mate`/
        # `move_component`/`hide_component`/`isolate_component` step mutates,
        # letting several such steps in one plan chain against each other's
        # own effect (e.g. `move_component` then `hide_component` on the same
        # Occurrence) without ever touching the real Part.
        self._existing_occurrence_by_id: dict[str, Occurrence] = {o.id: o for o in self.part.occurrences}
        # Assembly support Phase 18 (`docs/assembly-scope.md` §6 `[2]`):
        # every scratch Occurrence a plan-local `add_component` step in
        # *this* run has already placed, by its own `local_id` - checked
        # first by `_lookup_occurrence`, before the `existing:` prefix
        # requirement, so a later `mate`/`move_component`/`hide_component`/
        # `isolate_component`/`pattern_component` step in the same plan can
        # reference it directly.
        self._local_occurrence_by_id: dict[str, Occurrence] = {}
        # A pristine snapshot of every existing SketchFeature's real Sketch,
        # captured *before* any dry-run step can touch it - restored in
        # `run`'s own `finally` below. Needed because a new sketch_point/
        # sketch_line/etc. step anchored to an existing Sketch (via
        # `existing:<sketch_feature_id>` as its own `sketch_feature_id`)
        # runs through the ordinary, unmodified `_handle_sketch_point`/etc.
        # path - which calls `get_sketch_or_404` and mutates whatever real
        # Sketch object that resolves to, for real, exactly like it would
        # for a brand-new scratch Sketch. A brand-new scratch Sketch is safe
        # to mutate freely (deleted whole at the end, `_scratch_sketch_ids`
        # above) - an *existing* Sketch is real, persisted state this
        # module's own docstring promises never to touch, so its pristine
        # content is snapshotted here and restored afterward instead, via
        # the exact same `sketch_to_dict`/`sketch_from_dict` round-trip
        # native-file save/load already uses (never a hand-rolled
        # snapshot/restore of Sketch internals to keep in sync by hand).
        self._existing_sketch_snapshots: dict[str, dict] = {
            f.sketch_id: sketch_to_dict(get_sketch_or_404(f.sketch_id))
            for f in part.features
            if isinstance(f, SketchFeature)  # not `produces`: a 3D sketch is one too, and has no Sketch
        }

    def run(self, steps: list[PlanStep], read: Callable[["_PlanValidator", list[StepResult]], object] | None = None):
        """The result of each step. `read` is called, and its answer given instead, while the sketches the plan made are still there."""
        try:
            results = [self._run_step(step) for step in steps]
            return results if read is None else read(self, results)
        finally:
            for sketch_id in self._scratch_sketch_ids:
                delete_sketch(sketch_id)
            for sketch_id, snapshot in self._existing_sketch_snapshots.items():
                add_sketch(sketch_from_dict(snapshot))

    def _run_step(self, step: PlanStep) -> StepResult:
        try:
            if step.local_id.startswith(_EXISTING_ID_PREFIX):
                # The prefix is reserved for referencing the Part's real,
                # pre-existing Features (`_lookup_existing` below) - a plan
                # step can never invent a brand-new local_id that collides
                # with it.
                raise _StepError({"type": "reserved_local_id_prefix", "local_id": step.local_id})
            if step.kind in self.disabled_kinds:
                raise _StepError({"type": "kind_disabled", "kind": step.kind})
            _HANDLERS[step.kind](self, step)
        except (HTTPException, _StepError, PlanSketchError) as exc:
            self.failed.add(step.local_id)
            detail = exc.detail
            if not isinstance(detail, dict):
                detail = {"type": "error", "message": str(detail)}
            return StepResult(local_id=step.local_id, ok=False, error=_with_advice(detail))
        resolved = self.resolved.get(step.local_id)
        resolved_edges = resolved.resolved_edges if resolved is not None else None
        hole_count = resolved.hole_count if resolved is not None else None
        resolved_mate_references = resolved.resolved_mate_references if resolved is not None else None
        resolved_faces = resolved.resolved_faces if resolved is not None else None
        return StepResult(
            local_id=step.local_id,
            ok=True,
            warnings=(resolved.warnings or []) if resolved is not None else [],
            report=(resolved.report or []) if resolved is not None else [],
            resolved_edges=resolved_edges,
            hole_count=hole_count,
            resolved_mate_references=resolved_mate_references,
            resolved_faces=resolved_faces,
        )

    def _lookup(self, local_id: str, expected_kinds: frozenset[str], field: str) -> _Resolved:
        if local_id.startswith(_EXISTING_ID_PREFIX):
            return self._lookup_existing(local_id, expected_kinds, field)
        if local_id in self.failed:
            raise _StepError({"type": "depends_on_failed_step", "field": field, "local_id": local_id})
        resolved = self.resolved.get(local_id)
        if resolved is None:
            raise _StepError({"type": "unknown_local_id", "field": field, "local_id": local_id})
        if resolved.kind not in expected_kinds:
            raise _StepError(
                {
                    "type": "wrong_kind_reference",
                    "field": field,
                    "local_id": local_id,
                    "expected_kinds": sorted(expected_kinds),
                    "actual_kind": resolved.kind,
                }
            )
        return resolved

    def _lookup_existing(self, local_id: str, expected_kinds: frozenset[str], field: str) -> _Resolved:
        """Existing-Part editing (docs/ai-modelling/09-existing-part-
        editing.md): resolves `local_id` (already confirmed to start with
        `existing:`) against `self._existing_by_id` instead of this run's
        own `self.resolved` - a real Feature the Part already had before
        this plan started, rather than something an earlier step in *this*
        plan just created.

        Deliberately narrower than a plan-local reference: only a Body-
        producing Feature (`target_body_ids`/`source_body_ids`/
        `tool_feature_id`/`edges.of` fields, i.e. `expected_kinds ==
        _BODY_PRODUCING_KINDS`), a Plane-producing one (`plane_feature_id`
        fields, `expected_kinds == {"create_plane"}`), or a whole Sketch
        (`sketch_feature_id` fields, `expected_kinds == {"sketch"}`) may be
        named this way - never an individual existing Point/Line/Circle/etc.
        (every other `expected_kinds` value used elsewhere in this module),
        matching the scope `client/lib/ai/ai_existing_part_summary.dart`'s
        own prompt-facing summary already advertises to the LLM. Uses the
        real Feature's own `.produces` (`app.document.models.Produces`,
        the same tag the client's `FeatureDto.produces` mirrors) to decide
        which of those three buckets a given existing Feature falls into,
        rather than re-deriving it from the Feature's own Python type.
        """
        feature = self._existing_by_id.get(local_id[len(_EXISTING_ID_PREFIX) :])
        if feature is None:
            raise _StepError({"type": "unknown_existing_id", "field": field, "local_id": local_id})
        if expected_kinds == frozenset({"sketch"}) and isinstance(feature, SketchFeature):
            return _Resolved(kind="sketch", feature_id=feature.id, sketch_id=feature.sketch_id)
        if expected_kinds == frozenset({"create_plane"}) and feature.produces == Produces.PLANE:
            return _Resolved(kind="create_plane", feature_id=feature.id)
        if isinstance(feature, FabricationFeature) and expected_kinds == _BODY_PRODUCING_KINDS:
            raise _StepError(
                {
                    "type": "existing_id_not_allowed_here",
                    "field": field,
                    "local_id": local_id,
                    "message": "that is a fabrication already in the Part, whose members a plan cannot name",
                }
            )
        if expected_kinds == _BODY_PRODUCING_KINDS and feature.produces == Produces.BODY:
            # Sentinel kind, not a claim this existing Feature is literally
            # an Extrude - only used so `_lookup_body`'s own `kind ==
            # "gear_request"` check (the *plan-local* "not yet resolvable"
            # case) never fires for an existing Feature, which always has
            # real, already-computed geometry regardless of its own type
            # (including an existing Fillet/Chamfer/GearFeature - each a
            # real Body once built, even though a *plan-local* fillet/
            # chamfer step is deliberately excluded from
            # `_BODY_PRODUCING_KINDS` for schema-ordering reasons that don't
            # apply here - see `03-structured-plan-schema.md`'s own
            # reference kind-checking rules).
            return _Resolved(kind="extrude", feature_id=feature.id)
        if isinstance(feature, Sketch3DFeature):
            raise _StepError(
                {
                    "type": "existing_id_not_allowed_here",
                    "field": field,
                    "local_id": local_id,
                    "message": "that is a 3D sketch already in the Part, which a plan cannot use: make the 2D sketch or the "
                    "sketch_3d the step needs",
                }
            )
        raise _StepError(
            {
                "type": "existing_id_not_allowed_here",
                "field": field,
                "local_id": local_id,
                "expected_kinds": sorted(expected_kinds),
                "actual_produces": feature.produces.value,
            }
        )

    def _member_body(self, local_id: str, field: str) -> _Resolved | None:
        """`<local_id>/<point>-<point>` of a fabrication step, `/2` for the second piece of a line that is cut in two: that member's
        body. None for anything else."""
        if local_id in self.resolved or local_id in self.failed or "/" not in local_id:
            return None
        head, _, rest = local_id.partition("/")
        if head in self.failed:
            raise _StepError({"type": "depends_on_failed_step", "field": field, "local_id": head})
        fabrication = self.resolved.get(head)
        if fabrication is None or fabrication.kind != "fabrication":
            return None
        pair, _, piece = rest.partition("/")
        names = pair.split("-")
        bodies = fabrication.member_bodies.get(line_id(*names), []) if len(names) == 2 else []
        number = int(piece) if piece.isdecimal() else 1 if not piece else 0
        if not 1 <= number <= len(bodies):
            raise _StepError(
                {
                    "type": "unknown_member",
                    "field": field,
                    "local_id": local_id,
                    "message": f"\"{head}\" has no member \"{rest}\"; {self._member_names(head, fabrication)}",
                }
            )
        return _Resolved(kind="extrude", feature_id=bodies[number - 1])  # a body like any other

    @staticmethod
    def _member_names(local_id: str, fabrication: _Resolved) -> str:
        names = sorted(f"{local_id}/{ident}" for ident in fabrication.member_bodies)
        more = ", ..." if len(names) > 12 else ""
        return f"name one member's body as {', '.join(names[:12])}{more}"

    def _lookup_body(self, local_id: str, field: str) -> _Resolved:
        if (member := self._member_body(local_id, field)) is not None:
            return member
        resolved = self._lookup(local_id, _BODY_PRODUCING_KINDS, field)
        if resolved.kind == "fabrication":
            raise _StepError(
                {
                    "type": "wrong_kind_reference",
                    "field": field,
                    "local_id": local_id,
                    "message": f"a fabrication is many bodies: {self._member_names(local_id, resolved)}",
                }
            )
        if resolved.kind == "gear_request":
            raise _StepError({"type": "gear_body_not_validatable", "field": field, "local_id": local_id})
        return resolved

    def _lookup_occurrence(self, local_id: str, field: str) -> Occurrence:
        """Assembly support Phase 8 (`docs/assembly-scope.md` §2k):
        `mate`/`move_component`/`hide_component`/`isolate_component`/
        `pattern_component`'s own occurrence-reference resolution.

        Widened by Phase 18 (`docs/assembly-scope.md` §6 `[2]`):
        `local_id` may now also name an `AddComponentStep` earlier in this
        same plan - checked first, against `self._local_occurrence_by_id`
        (this run's own plan-local registry, populated by
        `_handle_add_component`) - before falling through to the original
        rule: `local_id` must start with `_EXISTING_ID_PREFIX`, resolved
        against `self._existing_occurrence_by_id` (this run's own scratch,
        pre-existing Occurrences). A `local_id` that resolved to something
        in `self.resolved` (a Feature-producing or other non-`add_component`
        step) is a `wrong_kind_reference`, not a bare unrecognized one - a
        clearer error than blaming it on a missing `existing:` prefix.
        Anything else (including a real Occurrence's own bare id, minus its
        `existing:` prefix - a common mistake) keeps this function's
        original `occurrence_requires_existing_prefix` error, unchanged for
        backward compatibility."""
        occurrence = self._local_occurrence_by_id.get(local_id)
        if occurrence is not None:
            return occurrence
        if local_id.startswith(_EXISTING_ID_PREFIX):
            occurrence = self._existing_occurrence_by_id.get(local_id[len(_EXISTING_ID_PREFIX) :])
            if occurrence is None:
                raise _StepError({"type": "unknown_existing_id", "field": field, "local_id": local_id})
            return occurrence
        if local_id in self.failed:
            raise _StepError({"type": "depends_on_failed_step", "field": field, "local_id": local_id})
        resolved = self.resolved.get(local_id)
        if resolved is not None:
            raise _StepError(
                {
                    "type": "wrong_kind_reference",
                    "field": field,
                    "local_id": local_id,
                    "expected_kinds": ["add_component"],
                    "actual_kind": resolved.kind,
                }
            )
        raise _StepError({"type": "occurrence_requires_existing_prefix", "field": field, "local_id": local_id})

    def _lookup_mate_occurrence(self, reference: str, field: str) -> tuple[str, Occurrence]:
        """A mate reference's occurrence: what `_lookup_occurrence` accepts, or a component nested inside a placed
        sub-assembly, `existing:<top id>/<inner id>/...` - the same `/`-joined path a real Mate stores
        (`router._check_mate_occurrence_path`), with the `existing:` prefix once, on the whole path. Returns the path
        the Mate is stored with (real ids, no prefix) and the innermost Occurrence, whose target Part a face_selector
        or edge_selector resolves against. Each inner segment is looked up in the Part the previous one resolves to,
        so the session's Document must hold it; a bare plan-local id cannot start a path (its scratch Occurrence has
        no target Part yet)."""
        if "/" not in reference:
            occurrence = self._lookup_occurrence(reference, field)
            return occurrence.id, occurrence
        if not reference.startswith(_EXISTING_ID_PREFIX):
            raise _StepError(
                {
                    "type": "invalid_step_payload",
                    "message": f"{field}: a path into a sub-assembly must start with existing: ({reference})",
                }
            )
        segments = reference[len(_EXISTING_ID_PREFIX) :].split("/")
        occurrence = self._lookup_occurrence(_EXISTING_ID_PREFIX + segments[0], field)
        for segment in segments[1:]:
            parent = self.document.parts.get(occurrence.part_id) if self.document and occurrence.part_id else None
            inner = next((o for o in parent.occurrences if o.id == segment), None) if parent else None
            if inner is None:
                raise _StepError({"type": "unknown_existing_id", "field": field, "local_id": reference})
            occurrence = inner
        return "/".join(segments), occurrence

    def _resolve_occurrence_target_part(self, occurrence: Occurrence, field: str, selector: str = "edge_selector") -> Part:
        """Multi-part/assembly overhaul, Phase D2 (docs/ai-modelling/13-
        multi-part-assembly-overhaul.md): resolves a placed Occurrence's
        own target Part, for a Mate's `edge_selector` to compute real
        geometry against - real only when this validator was given the
        current session's `Document` (`self.document`, see `__init__`'s
        own doc comment). Fails closed exactly like `native_format.py`'s
        own `_resolve_occurrence_part_ids` invariant: only a
        `resolved_part_id` actually present in `self.document.parts` is
        ever trusted, never a bare stored `external_ref` path (this
        backend has no filesystem access to resolve one anyway) and never
        `None` (an unresolved Occurrence, or a plan-local `add_component`
        step's own scratch Occurrence - `_handle_add_component`'s own doc
        comment: "no real target-Part geometry is ever known to this dry
        run" - correctly stays unresolvable here too, not a new gap this
        phase introduces)."""
        if self.document is None or occurrence.part_id is None or occurrence.part_id not in self.document.parts:
            raise _StepError(
                {
                    "type": "invalid_step_payload",
                    "message": (
                        f"{field}.{selector} needs this occurrence's target Part to be resolvable in the "
                        "current session - it isn't (unresolved, or not loaded into this session's Document)"
                    ),
                }
            )
        return self.document.parts[occurrence.part_id]

    def _entity_ref(self, resolved: _Resolved, entity_type: SketchEntityType) -> SketchEntityRef:
        return SketchEntityRef(sketch_id=resolved.owning_sketch_id, entity_type=entity_type, entity_id=resolved.entity_id)

    def _resolve_body_shape(self, bodies: dict[str, TopoDS_Shape], base_id: str) -> tuple[str, TopoDS_Shape]:
        if base_id in bodies:
            return base_id, bodies[base_id]
        matches = sorted(k for k in bodies if k.startswith(f"{base_id}#"))
        if len(matches) == 1:
            return matches[0], bodies[matches[0]]
        if not matches:
            raise _StepError({"type": "missing_body", "body_id": base_id})
        raise _StepError({"type": "ambiguous_body", "body_id": base_id, "candidates": matches})


def read_sketch_plan(steps: list[PlanStep], read: Callable[[_PlanValidator, list[StepResult]], object]):
    """Runs a plan of sketch steps on an empty Part and gives what `read` makes of the sketches (`app.sections.from_sketch`)."""
    return _PlanValidator(Part(id="section", name="section", features=[])).run(steps, read)


def validate_ai_plan(
    part: Part, steps: list[PlanStep], disabled_kinds: frozenset[str] = frozenset(), document: Document | None = None
) -> list[StepResult]:
    return _PlanValidator(part, disabled_kinds, document).run(steps)


# --- Dimension-driven sketches (docs/ai-modelling/08-dimension-driven-
# sketches.md) --------------------------------------------------------------
#
# Every Circle/Arc/Ellipse/Polygon/Slot shape call below already auto-
# creates its own size-defining DistanceConstraint(s) *provisional*
# (`Sketch.add_circle`/`add_arc`/`add_ellipse`/`add_polygon`/`add_slot`'s own
# doc comments) - skipped entirely by the solver until a real value is
# confirmed (`DistanceConstraint.provisional`'s own doc comment), exactly
# like a human's freshly-drawn, not-yet-dimensioned shape. `_confirm_radius`
# below reuses the exact router endpoint a human's own dimension-bar PATCH
# already calls (`app.sketch.router.update_constraint_value`) to flip that
# same flag - the dry-run's own mirror of what the real client-side
# translator does via `SketchApiClient.updateConstraintValue` right after
# creating the entity. Always called with the entity's own just-computed
# radius (never a hand-derived value) so this works uniformly whether the
# plan step named an explicit numeric field (`SketchCircleStep.radius`,
# `SketchSlotStep.radius`, ...) or an explicit second Point instead (e.g.
# `radius_point_id`) - either way the plan's own literal Point coordinates
# already fully determine a real number, and confirming it turns "no real
# dimension at all" into "a real, editable one at the AI's own intended
# size", the dimension-driven-sketches workstream's whole point. Line/
# Rectangle have no such auto-created constraint at all (`_create_distance`
# below makes a brand-new, already-non-provisional one instead).
def _confirm_radius(sketch_id: str, constraint_id: str, value: float) -> None:
    _update_sketch_constraint_value(sketch_id, constraint_id, ConstraintValueUpdate(value=value))


def _create_distance(
    sketch_id: str, point_a_id: str, point_b_id: str, value: float, orientation: str = "linear"
) -> None:
    """A plan's dimension. One the sketch already implies (the route's `422 redundant_constraint`, sketch DOF plan 4a: a line drawn between
    points already held, or a rectangle side the others set) is skipped, not a failed step: the size is already what the plan asks, and a
    different size would be a conflict, which the route still creates."""
    try:
        _create_sketch_constraint(
            sketch_id,
            DistanceConstraintCreate(point_a_id=point_a_id, point_b_id=point_b_id, distance=value, orientation=orientation),
        )
    except HTTPException as exc:
        if not (exc.status_code == 422 and isinstance(exc.detail, dict) and exc.detail.get("type") == "redundant_constraint"):
            raise


# --- Sketch anchoring ------------------------------------------------------


def _handle_sketch(v: _PlanValidator, step: SketchStep) -> None:
    if (step.plane is None) == (step.plane_feature_id is None):
        raise _StepError({"type": "invalid_step_payload", "message": "exactly one of plane or plane_feature_id is required"})
    plane_feature_id = None
    if step.plane_feature_id is not None:
        plane_feature_id = v._lookup(step.plane_feature_id, frozenset({"create_plane"}), "plane_feature_id").feature_id
    sketch = create_sketch(plane=step.plane)
    v._scratch_sketch_ids.append(sketch.id)
    feature = SketchFeature(id=str(uuid.uuid4()), sketch_id=sketch.id, plane_feature_id=plane_feature_id)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="sketch", feature_id=feature.id, sketch_id=sketch.id)


# --- Sketch entities ---------------------------------------------------


def _handle_sketch_point(v: _PlanValidator, step: SketchPointStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    sketch = get_sketch_or_404(sk.sketch_id)
    point = sketch.add_point(step.x, step.y)
    v.resolved[step.local_id] = _Resolved(kind="sketch_point", point_id=point.id, owning_sketch_id=sk.sketch_id)


def _handle_sketch_line(v: _PlanValidator, step: SketchLineStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    sketch = get_sketch_or_404(sk.sketch_id)
    start = v._lookup(step.start_point_id, frozenset({"sketch_point"}), "start_point_id")
    end_point_id = None
    if step.end_point_id is not None:
        end_point_id = v._lookup(step.end_point_id, frozenset({"sketch_point"}), "end_point_id").point_id
    angle_radians = None if step.angle is None else math.radians(step.angle)
    try:
        line = sketch.add_line(start.point_id, end_point_id, length=step.length, angle=angle_radians, construction=step.construction)
    except (KeyError, ValueError, TypeError) as exc:
        raise _StepError({"type": "invalid_geometry", "message": str(exc)}) from exc
    # Unlike Circle/Arc/Ellipse/Polygon/Slot, a Line has no automatic
    # size-defining constraint at all. A plan-given `length` becomes one
    # (08's own "Line length" section). A non-construction two-point line
    # without one is dimensioned at its drawn length too: models often leave
    # `length` out even though the prompt asks for it, which left
    # AI-generated sketches with no editable line dimensions. The value is
    # the line's current length, so the solver has nothing to move. Mirrored
    # in the client's PlanTranslator.
    length = step.length
    if length is None and step.end_point_id is not None and not step.construction:
        a, b = sketch.points[line.start_point_id], sketch.points[line.end_point_id]
        drawn = math.hypot(b.x - a.x, b.y - a.y)
        length = drawn if drawn > 1e-9 else None
    if length is not None:
        _create_distance(sk.sketch_id, line.start_point_id, line.end_point_id, length, orientation="linear")
    v.resolved[step.local_id] = _Resolved(
        kind="sketch_line", entity_id=line.id, owning_sketch_id=sk.sketch_id
    )


def _handle_sketch_circle(v: _PlanValidator, step: SketchCircleStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    sketch = get_sketch_or_404(sk.sketch_id)
    center = v._lookup(step.center_point_id, frozenset({"sketch_point"}), "center_point_id")
    radius_point_id = None
    if step.radius_point_id is not None:
        radius_point_id = v._lookup(step.radius_point_id, frozenset({"sketch_point"}), "radius_point_id").point_id
    angle_radians = None if step.angle is None else math.radians(step.angle)
    try:
        circle = sketch.add_circle(
            center.point_id, radius_point_id, radius=step.radius, angle=angle_radians, construction=step.construction
        )
    except (KeyError, ValueError, TypeError) as exc:
        raise _StepError({"type": "invalid_geometry", "message": str(exc)}) from exc
    _confirm_radius(sk.sketch_id, circle.radius_constraint_id, circle.radius(sketch.points))
    v.resolved[step.local_id] = _Resolved(kind="sketch_circle", entity_id=circle.id, owning_sketch_id=sk.sketch_id)


def _handle_sketch_arc(v: _PlanValidator, step: SketchArcStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    sketch = get_sketch_or_404(sk.sketch_id)
    center = v._lookup(step.center_point_id, frozenset({"sketch_point"}), "center_point_id")
    start = v._lookup(step.start_point_id, frozenset({"sketch_point"}), "start_point_id")
    end_point_id = None
    if step.end_point_id is not None:
        end_point_id = v._lookup(step.end_point_id, frozenset({"sketch_point"}), "end_point_id").point_id
    end_angle_radians = None if step.end_angle is None else math.radians(step.end_angle)
    try:
        arc = sketch.add_arc(
            center.point_id, start.point_id, end_point_id, end_angle=end_angle_radians, construction=step.construction
        )
    except (KeyError, ValueError, TypeError) as exc:
        raise _StepError({"type": "invalid_geometry", "message": str(exc)}) from exc
    _confirm_radius(sk.sketch_id, arc.radius_constraint_id, arc.radius(sketch.points))
    v.resolved[step.local_id] = _Resolved(kind="sketch_arc", entity_id=arc.id, owning_sketch_id=sk.sketch_id)


def _handle_sketch_ellipse(v: _PlanValidator, step: SketchEllipseStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    sketch = get_sketch_or_404(sk.sketch_id)
    center = v._lookup(step.center_point_id, frozenset({"sketch_point"}), "center_point_id")
    major_point_id = None
    if step.major_point_id is not None:
        major_point_id = v._lookup(step.major_point_id, frozenset({"sketch_point"}), "major_point_id").point_id
    angle_radians = None if step.angle is None else math.radians(step.angle)
    try:
        ellipse = sketch.add_ellipse(
            center.point_id,
            major_point_id,
            major_radius=step.major_radius,
            angle=angle_radians,
            minor_radius=step.minor_radius,
            construction=step.construction,
        )
    except (KeyError, ValueError, TypeError) as exc:
        raise _StepError({"type": "invalid_geometry", "message": str(exc)}) from exc
    _confirm_radius(sk.sketch_id, ellipse.major_constraint_id, ellipse.major_radius(sketch.points))
    _confirm_radius(sk.sketch_id, ellipse.minor_constraint_id, ellipse.minor_radius(sketch.points))
    v.resolved[step.local_id] = _Resolved(kind="sketch_ellipse", entity_id=ellipse.id, owning_sketch_id=sk.sketch_id)


def _handle_sketch_polygon(v: _PlanValidator, step: SketchPolygonStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    sketch = get_sketch_or_404(sk.sketch_id)
    center = v._lookup(step.center_point_id, frozenset({"sketch_point"}), "center_point_id")
    first_vertex = v._lookup(step.first_vertex_point_id, frozenset({"sketch_point"}), "first_vertex_point_id")
    try:
        polygon = sketch.add_polygon(
            center.point_id,
            first_vertex.point_id,
            step.sides,
            construction=step.construction,
            reference_circles=step.reference_circles,
        )
    except (KeyError, ValueError, TypeError) as exc:
        raise _StepError({"type": "invalid_geometry", "message": str(exc)}) from exc
    _confirm_radius(sk.sketch_id, polygon.radius_constraint_id, polygon.radius(sketch.points))
    v.resolved[step.local_id] = _Resolved(kind="sketch_polygon", entity_id=polygon.id, owning_sketch_id=sk.sketch_id)


def _handle_sketch_slot(v: _PlanValidator, step: SketchSlotStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    sketch = get_sketch_or_404(sk.sketch_id)
    center1 = v._lookup(step.center1_point_id, frozenset({"sketch_point"}), "center1_point_id")
    center2 = v._lookup(step.center2_point_id, frozenset({"sketch_point"}), "center2_point_id")
    try:
        slot = sketch.add_slot(center1.point_id, center2.point_id, step.radius, construction=step.construction)
    except (KeyError, ValueError, TypeError) as exc:
        raise _StepError({"type": "invalid_geometry", "message": str(exc)}) from exc
    _confirm_radius(sk.sketch_id, slot.radius_constraint_id, slot.radius(sketch.points))
    v.resolved[step.local_id] = _Resolved(kind="sketch_slot", entity_id=slot.id, owning_sketch_id=sk.sketch_id)


def _handle_sketch_rectangle(v: _PlanValidator, step: SketchRectangleStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    sketch = get_sketch_or_404(sk.sketch_id)
    if len(step.corner_point_ids) != 4:
        raise _StepError({"type": "invalid_step_payload", "message": "corner_point_ids must have exactly 4 entries"})
    corner_ids = [
        v._lookup(local_id, frozenset({"sketch_point"}), "corner_point_ids").point_id
        for local_id in step.corner_point_ids
    ]
    try:
        rectangle = sketch.add_rectangle(corner_ids, axis_aligned=step.axis_aligned, construction=step.construction)
    except (KeyError, ValueError, TypeError) as exc:
        raise _StepError({"type": "invalid_geometry", "message": str(exc)}) from exc
    # `width`/`height` (08's own "Rectangle width/height" section): corner0
    # -> corner1 is `width`, corner1 -> corner2 is `height` - the same two
    # edges `axis_aligned` already pins Horizontal/Vertical respectively
    # (`Sketch.add_rectangle`'s own doc comment), so a "horizontal"/
    # "vertical"-orientation DistanceConstraint here only adds a length to
    # an edge whose *direction* is already fixed - an orthogonal DOF, never
    # a redundant/conflicting constraint with those direction constraints.
    # For a non-axis-aligned (rotated) rectangle there is no global
    # horizontal/vertical to pin, so a plain "linear" distance between the
    # same two corner pairs is used instead - still exactly that edge's own
    # real length, whatever direction it happens to run in.
    orientation_width = "horizontal" if step.axis_aligned else "linear"
    orientation_height = "vertical" if step.axis_aligned else "linear"
    if step.width is not None:
        _create_distance(sk.sketch_id, corner_ids[0], corner_ids[1], step.width, orientation=orientation_width)
    if step.height is not None:
        _create_distance(sk.sketch_id, corner_ids[1], corner_ids[2], step.height, orientation=orientation_height)
    v.resolved[step.local_id] = _Resolved(kind="sketch_rectangle", entity_id=rectangle.id, owning_sketch_id=sk.sketch_id)


# --- Body-producing Features --------------------------------------------


def _profile_refs(v: _PlanValidator, sketch_id: str, local_ids: list[str], field: str) -> list[SketchEntityRef]:
    refs = []
    for local_id in local_ids:
        resolved = v._lookup(local_id, _PROFILE_ELIGIBLE_KINDS, field)
        if resolved.owning_sketch_id != sketch_id:
            raise _StepError({"type": "profile_ref_wrong_sketch", "field": field, "local_id": local_id})
        refs.append(v._entity_ref(resolved, _ENTITY_TYPE_FOR_KIND[resolved.kind]))
    return refs


def _hole_count(sketch_id: str, profile_refs: list[SketchEntityRef]) -> int:
    """`StepResult.hole_count`'s real value for an Extrude/Revolve/Sweep
    step: reuses `detect_profile`/`select_profiles` directly - the exact
    same nested-loop detection `extrude._solid_for_extrude_feature`/
    `revolve.resolve_revolve`/`sweep.resolve_sweep` already run internally
    to build the real shape - rather than reimplementing nested-loop
    detection here or client-side (real drift risk, see `02-scoping-
    conversation.md`'s own "Real end-to-end exercise" finding). Called
    only after the step's own `resolve_X` call has already succeeded, so
    `result.status` is guaranteed to be one of `EXTRUDABLE_STATUSES`."""
    sketch = get_sketch_or_404(sketch_id).expand_pattern_and_mirror_instances()
    result = detect_profile(sketch)
    if result.status not in EXTRUDABLE_STATUSES:
        return 0
    candidates = [result.profile] if result.status == ProfileStatus.CLOSED_LOOP else result.loops
    profiles = select_profiles(candidates, profile_refs)
    return sum(len(p.inner_loops) for p in with_islands(profiles))


def _require_buildable_sketch(v: _PlanValidator, sk: "_Resolved", thickness: float | None, no_profile_type: str) -> None:
    """A closed profile, or one open line for a wall (`thickness`). The two ways a Sketch can fall short are told apart, so the plan's
    author knows whether to add a thickness or to fix the outline. The open-line rule is the router's own."""
    from app.document.router import _is_open_line_sketch

    if _is_open_line_sketch(v.part.get_feature(sk.feature_id)):
        if thickness is None:
            raise _StepError(
                {
                    "type": "open_sketch_needs_thickness",
                    "message": "the sketch is an open line, not a closed shape: add thickness (mm) to make a wall of it, or close the outline",
                }
            )
    elif detect_profile(get_sketch_or_404(sk.sketch_id).expand_pattern_and_mirror_instances()).status not in EXTRUDABLE_STATUSES:
        raise _StepError({"type": no_profile_type, "sketch_feature_id": sk.feature_id})


def _handle_extrude(v: _PlanValidator, step: ExtrudeStep) -> None:
    from app.document.router import check_extrude  # function-local: the router imports this module

    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    if step.end_type == "distance" and step.end_distance <= step.start_distance:
        raise _StepError({"type": "invalid_distances", "message": "end_distance must be greater than start_distance"})
    target_body_ids = [v._lookup_body(t, "target_body_ids").feature_id for t in step.target_body_ids]
    if step.extrude_type == ExtrudeType.CUT and not target_body_ids:
        raise _StepError({"type": "invalid_step_payload", "message": "cut requires at least one target_body_ids entry"})
    profile_refs = _profile_refs(v, sk.sketch_id, step.profile_refs, "profile_refs")

    feature = ExtrudeFeature(
        id=str(uuid.uuid4()),
        sketch_feature_id=sk.feature_id,
        extrude_type=step.extrude_type,
        start_distance=step.start_distance,
        end_distance=step.end_distance,
        target_body_ids=target_body_ids,
        profile_refs=profile_refs,
        thickness=step.thickness,
        thickness_direction=step.thickness_direction,
        draft_angle=step.draft_angle,
        draft_outward=step.draft_outward,
        direction_ref=_axis_ref(v, step.direction, "direction"),
        end_type=ExtrudeEnd(step.end_type),
        end_side=step.end_side,
    )
    _require_buildable_sketch(v, sk, step.thickness, "no_extrudable_profile")
    check_extrude(v.part, feature)
    # Before add_feature: the Body set without this Feature is then just the Part as it stands, which takes the cached path
    # (a non-empty exclusion set would rebuild the whole history for every extrude in the plan).
    bodies_so_far = compute_part_bodies(v.part, frozenset())
    v.part.add_feature(feature)
    try:
        result = resolve_feature_tool_shape(v.part, bodies_so_far, feature.id, frozenset())
    except HTTPException:
        v.part.delete_feature(feature.id)
        raise
    if result is None:
        v.part.delete_feature(feature.id)
        raise _StepError({"type": "no_extrudable_profile", "sketch_feature_id": step.sketch_feature_id})
    hole_count = _hole_count(sk.sketch_id, profile_refs)
    v.resolved[step.local_id] = _Resolved(kind="extrude", feature_id=feature.id, hole_count=hole_count)


def _check_thin_wall(v: _PlanValidator, sk: "_Resolved", thickness: float | None, no_profile_type: str) -> None:
    """A Revolve's or Sweep's `thickness`, as the API checks it."""
    from app.document.router import _validate_thin_wall_thickness

    _validate_thin_wall_thickness(thickness)
    _require_buildable_sketch(v, sk, thickness, no_profile_type)


def _handle_revolve(v: _PlanValidator, step: RevolveStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    axis = _axis_ref(v, step.axis, "axis")
    target_body_ids = [v._lookup_body(t, "target_body_ids").feature_id for t in step.target_body_ids]
    if step.mode == RevolveMode.CUT and not target_body_ids:
        raise _StepError({"type": "invalid_step_payload", "message": "cut requires at least one target_body_ids entry"})
    profile_refs = _profile_refs(v, sk.sketch_id, step.profile_refs, "profile_refs")

    feature = RevolveFeature(
        id=str(uuid.uuid4()),
        sketch_feature_id=sk.feature_id,
        axis=axis,
        angle=step.angle,
        mode=step.mode,
        target_body_ids=target_body_ids,
        profile_refs=profile_refs,
        thickness=step.thickness,
        thickness_direction=step.thickness_direction,
    )
    _check_thin_wall(v, sk, step.thickness, "no_revolvable_profile")
    result = resolve_revolve(v.part, feature)
    if result is None:
        raise _StepError({"type": "no_revolvable_profile", "sketch_feature_id": step.sketch_feature_id})
    v.part.add_feature(feature)
    # A thin Revolve makes a wall of the outer outline only: holes are not kept, so none are reported.
    hole_count = _hole_count(sk.sketch_id, profile_refs) if step.thickness is None else 0
    v.resolved[step.local_id] = _Resolved(kind="revolve", feature_id=feature.id, hole_count=hole_count)


def _curve_ref(v: _PlanValidator, resolved: "_Resolved") -> SketchOrEdgeRef:
    """A Sweep `path_refs` / Loft `guide_curves` entry: those fields hold `SketchOrEdgeRef`s (a Sketch
    entity, a Body edge or a curve feature), a plan's local ids can only name the first kind."""
    return SketchOrEdgeRef(sketch_entity_ref=v._entity_ref(resolved, _ENTITY_TYPE_FOR_KIND[resolved.kind]))


def _path_ref(v: _PlanValidator, ref: str) -> SketchOrEdgeRef:
    """One `path_refs` entry: a 2D sketch entity's local id, or a 3D sketch's line as `<local_id>/<name>-<name>`."""
    if ref in v.resolved or ref in v.failed or "/" not in ref:
        if (found := v.resolved.get(ref)) is not None and found.kind == "sketch_3d":
            raise _StepError(
                {
                    "type": "wrong_kind_reference",
                    "field": "path_refs",
                    "local_id": ref,
                    "message": f"name the lines of the 3D sketch to sweep along, each as \"{ref}/<name>-<name>\"",
                }
            )
        return _curve_ref(v, v._lookup(ref, _PATH_ELIGIBLE_KINDS, "path_refs"))
    local_id, _, pair = ref.rpartition("/")
    sketch = v._lookup(local_id, frozenset({"sketch_3d"}), "path_refs")
    names = pair.split("-")
    if len(names) != 2 or line_id(*names) not in sketch.line_ids:
        lines = sorted(sketch.line_ids)
        more = ", ..." if len(lines) > 20 else ""
        raise _StepError(
            {
                "type": "unknown_3d_line",
                "field": "path_refs",
                "local_id": ref,
                "message": f"\"{local_id}\" has no line \"{pair}\"; its lines are {', '.join(lines[:20])}{more}",
            }
        )
    line = Sketch3DEntityRef(feature_id=sketch.feature_id, entity_type=Sketch3DEntityType.LINE, entity_id=line_id(*names))
    return SketchOrEdgeRef(sketch_3d_ref=line)


def _handle_sketch_3d(v: _PlanValidator, step: Sketch3DStep) -> None:
    built = build_sketch_3d(step)
    feature = Sketch3DFeature(id=str(uuid.uuid4()), state=built.state)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(
        kind="sketch_3d",
        feature_id=feature.id,
        line_ids=frozenset(line.id for line in built.state.lines),
        warnings=built.warnings,
    )


def _handle_fabrication(v: _PlanValidator, step: FabricationStep) -> None:
    from app.document.ai_plan_fabrication import build as build_fabrication

    sketch = v._lookup(step.sketch, frozenset({"sketch_3d"}), "sketch")
    bodies = compute_part_bodies(v.part, frozenset())
    built = build_fabrication(v.part, step, v.part.get_feature(sketch.feature_id), bodies, v.default_material)
    feature = FabricationFeature(id=str(uuid.uuid4()), state=built.read.with_ups(built.state))
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(
        kind="fabrication",
        feature_id=feature.id,
        member_bodies={ident: [body_id_of(feature.id, piece) for piece in pieces] for ident, pieces in built.members.items()},
        warnings=built.warnings,
        report=built.report,
    )


def _handle_sweep(v: _PlanValidator, step: SweepStep) -> None:
    sk = v._lookup(step.sketch_feature_id, frozenset({"sketch"}), "sketch_feature_id")
    if not step.path_refs:
        raise _StepError({"type": "invalid_step_payload", "message": "sweep requires at least one path_refs entry"})
    path_refs = [_path_ref(v, p) for p in step.path_refs]
    target_body_ids = [v._lookup_body(t, "target_body_ids").feature_id for t in step.target_body_ids]
    if step.mode == SweepMode.CUT and not target_body_ids:
        raise _StepError({"type": "invalid_step_payload", "message": "cut requires at least one target_body_ids entry"})
    profile_refs = _profile_refs(v, sk.sketch_id, step.profile_refs, "profile_refs")

    feature = SweepFeature(
        id=str(uuid.uuid4()),
        sketch_feature_id=sk.feature_id,
        path_refs=path_refs,
        mode=step.mode,
        target_body_ids=target_body_ids,
        profile_refs=profile_refs,
        thickness=step.thickness,
        thickness_direction=step.thickness_direction,
    )
    _check_thin_wall(v, sk, step.thickness, "no_sweepable_profile")
    try:
        result = resolve_sweep(v.part, feature)
    except HTTPException as error:
        if not any(ref.sketch_3d_ref is not None for ref in path_refs):
            raise
        raise _StepError(_path_advice(error.detail)) from None
    if result is None:
        raise _StepError({"type": "no_sweepable_profile", "sketch_feature_id": step.sketch_feature_id})
    v.part.add_feature(feature)
    # As a thin Revolve: a wall of the outer outline only, so no holes to report.
    hole_count = _hole_count(sk.sketch_id, profile_refs) if step.thickness is None else 0
    v.resolved[step.local_id] = _Resolved(kind="sweep", feature_id=feature.id, hole_count=hole_count)


def _path_advice(detail: object) -> dict:
    """A Sweep's refusal, for a path of 3D lines: the plan's author cannot see which of them is meant."""
    if not isinstance(detail, dict):
        return {"type": "error", "message": str(detail)}
    if detail.get("type") == "disconnected_path":
        return {
            "type": "disconnected_path",
            "index": detail.get("index"),
            "message": f"path_refs[{detail.get('index')}] does not meet the lines before it: list them in travel order, each starting "
            "where the last one ended",
        }
    if detail.get("type") == "sweep_failed":
        return {
            **detail,
            "message": "the profile could not be swept along these lines. A closed path that is not flat cannot be: sweep it as "
            "separate open runs. Also check the profile is small against the shortest line and the bends",
        }
    return detail


def _loft_section_point_ref(
    v: _PlanValidator, sk: _Resolved, local_id: str | None, field: str
) -> SketchEntityRef | None:
    if local_id is None:
        return None
    point = v._lookup(local_id, frozenset({"sketch_point"}), field)
    if point.owning_sketch_id != sk.sketch_id:
        raise _StepError({"type": "profile_ref_wrong_sketch", "field": field, "local_id": local_id})
    return SketchEntityRef(sketch_id=point.owning_sketch_id, entity_type=SketchEntityType.POINT, entity_id=point.point_id)


def _resolve_loft_section(v: _PlanValidator, section: LoftSectionStep, index: int) -> LoftSection:
    sk = v._lookup(section.sketch_feature_id, frozenset({"sketch"}), f"sections[{index}].sketch_feature_id")
    profile_refs = _profile_refs(v, sk.sketch_id, section.profile_refs, f"sections[{index}].profile_refs")
    reference_point = _loft_section_point_ref(v, sk, section.reference_point, f"sections[{index}].reference_point")
    alignment_point = _loft_section_point_ref(v, sk, section.alignment_point, f"sections[{index}].alignment_point")
    return LoftSection(
        sketch_feature_id=sk.feature_id,
        profile_refs=profile_refs,
        reference_point=reference_point,
        alignment_point=alignment_point,
    )


def _handle_loft(v: _PlanValidator, step: LoftStep) -> None:
    if len(step.sections) < 2:
        raise _StepError({"type": "invalid_step_payload", "message": "loft requires at least 2 sections"})
    sections = [_resolve_loft_section(v, s, i) for i, s in enumerate(step.sections)]
    target_body_ids = [v._lookup_body(t, "target_body_ids").feature_id for t in step.target_body_ids]
    if step.mode == LoftMode.CUT and not target_body_ids:
        raise _StepError({"type": "invalid_step_payload", "message": "cut requires at least one target_body_ids entry"})
    if step.thickness == 0:
        raise _StepError({"type": "invalid_step_payload", "message": "thickness must not be 0"})
    if step.guide_curves and step.ruled:
        raise _StepError({"type": "invalid_step_payload", "message": "a ruled loft cannot have guide_curves"})
    guide_curves = []
    for guide_index, chain in enumerate(step.guide_curves):
        if not chain:
            raise _StepError({"type": "invalid_step_payload", "message": f"guide_curves[{guide_index}] is empty"})
        guide_curves.append(
            [
                _curve_ref(v, v._lookup(local_id, _PATH_ELIGIBLE_KINDS, f"guide_curves[{guide_index}]"))
                for local_id in chain
            ]
        )

    feature = LoftFeature(
        id=str(uuid.uuid4()),
        sections=sections,
        mode=step.mode,
        ruled=step.ruled,
        target_body_ids=target_body_ids,
        thickness=step.thickness,
        guide_curves=guide_curves,
    )
    resolve_loft(v.part, feature)  # raises a structured HTTPException on failure; result (solid+warnings) unused here
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="loft", feature_id=feature.id)


# --- Direct Editing / Boolean ---------------------------------------------


def _handle_merge(v: _PlanValidator, step: MergeStep) -> None:
    from app.document.router import _validate_merge_body_ids

    body_ids = [v._lookup_body(b, "body_ids").feature_id for b in step.body_ids]
    _validate_merge_body_ids(v.part, body_ids)
    feature = MergeFeature(id=str(uuid.uuid4()), body_ids=body_ids)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="merge", feature_id=feature.id)


def _handle_boolean(v: _PlanValidator, step: BooleanStep) -> None:
    from app.document.router import _validate_boolean_body_ids

    target_body_ids = [v._lookup_body(t, "target_body_ids").feature_id for t in step.target_body_ids]
    tool_body_ids = [v._lookup_body(t, "tool_body_ids").feature_id for t in step.tool_body_ids]
    _validate_boolean_body_ids(v.part, target_body_ids, tool_body_ids)
    feature = BooleanFeature(
        id=str(uuid.uuid4()),
        operation=step.operation,
        target_body_ids=target_body_ids,
        tool_body_ids=tool_body_ids,
        consume_tool_bodies=step.consume_tool_bodies,
    )
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="boolean", feature_id=feature.id)


def _handle_delete_body(v: _PlanValidator, step: DeleteBodyStep) -> None:
    from app.document.router import _validate_delete_body_ids

    body_ids = [v._lookup_body(b, "body_ids").feature_id for b in step.body_ids]
    _validate_delete_body_ids(v.part, body_ids)
    feature = DeleteBodyFeature(id=str(uuid.uuid4()), body_ids=body_ids)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="delete_body", feature_id=feature.id)


def _handle_scale_body(v: _PlanValidator, step: ScaleBodyStep) -> None:
    from app.document.router import _validate_scale_body_factor

    body_id = v._lookup_body(step.body_id, "body_id").feature_id
    _validate_scale_body_factor(v.part, body_id, step.factor)
    feature = ScaleBodyFeature(id=str(uuid.uuid4()), body_id=body_id, factor=step.factor)
    resolve_scale_body(v.part, feature)  # raises on an unresolvable/degenerate scale
    v.part.add_feature(feature)
    # Scales `body_id` in place - see _handle_move_body's own comment.
    v.resolved[step.local_id] = _Resolved(kind="scale_body", feature_id=body_id)


def _handle_move_body(v: _PlanValidator, step: MoveBodyStep) -> None:
    from app.document.router import _validate_move_body_payload

    body_id = v._lookup_body(step.body_id, "body_id").feature_id
    rotation_axis = _axis_ref(v, step.rotation_axis, "rotation_axis")
    _validate_move_body_payload(v.part, body_id, rotation_axis)
    feature = MoveBodyFeature(
        id=str(uuid.uuid4()),
        body_id=body_id,
        delta=step.delta,
        rotation_axis=rotation_axis,
        rotation_angle_degrees=step.rotation_angle_degrees,
        make_copy=step.make_copy,
    )
    resolve_move_body(v.part, feature)  # raises on an unresolvable/degenerate move
    v.part.add_feature(feature)
    # make_copy=False moves `body_id` in place, so the Body keeps its id and no
    # Body exists under this Feature's own id: a later step naming this
    # local_id means the moved Body. Resolving to the Feature id passed
    # validation but made a later Merge silently skip at rebuild.
    v.resolved[step.local_id] = _Resolved(kind="move_body", feature_id=feature.id if step.make_copy else body_id)


# --- Assembly (Phase 8, docs/assembly-scope.md §2k) -----------------------


# Phase 14 (`docs/assembly-scope.md` §6 `[3]`): the two Workstream-12
# provenance selectors need a real Feature id to trace sketch-entity
# lineage from (`EdgeSelector.of`, ignored for a Mate's own edge_selector -
# see that field's own doc comment) - not resolvable here.
_MATE_EDGE_SELECTOR_UNSUPPORTED_KINDS = frozenset(
    {EdgeSelectorKind.EDGE_FROM_SKETCH_POINT, EdgeSelectorKind.EDGE_FROM_SKETCH_LINE}
)


# Two bodies' nearest faces count as tied when they are this close (relative to the size of the part): a tie names no
# single face, so the selector is refused rather than guessed.
_FACE_TIE_RELATIVE_TOLERANCE = 1e-6


def _part_size(bodies: dict) -> float:
    """The diagonal of the box around every body (0 for none)."""
    from OCC.Core.Bnd import Bnd_Box
    from OCC.Core.BRepBndLib import brepbndlib

    box = Bnd_Box()
    for shape in bodies.values():
        brepbndlib.Add(shape, box)
    if box.IsVoid():
        return 0.0
    xmin, ymin, zmin, xmax, ymax, zmax = box.Get()
    return ((xmax - xmin) ** 2 + (ymax - ymin) ** 2 + (zmax - zmin) ** 2) ** 0.5


def _resolve_mate_face_selector_across_bodies(bodies: dict, selector: MateFaceSelector, field: str) -> SubShapeRefSchema:
    """A `face_selector` with no `body_id` on a component of several Bodies: resolve it on every Body and take the single
    face nearest `near`. Exact (it picks a real face; nothing is approximated). Refused (422, listing the Bodies) when
    there is no `near` to choose by, when no Body has a matching face, or when two Bodies' faces tie within 1e-6 of the
    part's size."""
    listing = f"{len(bodies)} Bodies ({', '.join(bodies)})"
    if not selector.near:
        raise _StepError(
            {
                "type": "invalid_step_payload",
                "message": f"{field}.face_selector needs body_id or near: that component has {listing}",
            }
        )
    near = tuple(selector.near)
    found: list[tuple[float, str, SubShapeRef]] = []
    for candidate_id, shape in bodies.items():
        try:
            ref, distance = resolve_mate_face_selector_with_distance(
                shape,
                candidate_id,
                direction=selector.direction,
                cylinder_radius=selector.cylinder_radius,
                near=near,
                normal=tuple(selector.normal) if selector.normal else None,
            )
        except HTTPException:
            continue  # this Body has no such face; another may
        found.append((distance if distance is not None else 0.0, candidate_id, ref))
    if not found:
        raise _StepError(
            {
                "type": "face_selector_no_matching_face",
                "message": f"{field}.face_selector matches no face on any of {listing}",
            }
        )
    found.sort(key=lambda item: item[0])
    if len(found) > 1 and found[1][0] - found[0][0] <= _FACE_TIE_RELATIVE_TOLERANCE * max(_part_size(bodies), 1.0):
        raise _StepError(
            {
                "type": "face_selector_ambiguous",
                "message": (
                    f"{field}.face_selector is equally near faces of {found[0][1]} and {found[1][1]}; "
                    f"set body_id (the component has {listing})"
                ),
            }
        )
    _, chosen_id, chosen = found[0]
    return SubShapeRefSchema(body_id=chosen_id, shape_type=SubShapeType.FACE, index=chosen.index)


def _resolve_mate_face_selector(target_part: Part, selector: MateFaceSelector, field: str) -> SubShapeRefSchema:
    """A mate reference's `face_selector` (see `MateFaceSelector`) resolved to a real FACE ref on `target_part` - the
    same "resolve in the dry run, the translator substitutes the result" path `edge_selector` takes."""
    bodies = compute_part_bodies(target_part, frozenset())
    body_id = selector.body_id
    if body_id is None and len(bodies) != 1:
        return _resolve_mate_face_selector_across_bodies(bodies, selector, field)
    if body_id is None:
        (body_id,) = bodies
    if body_id not in bodies:
        # "Placed Components" lists every body-producing Feature, including one joined onto an earlier Body, so a
        # body_id from that list may name no separate Body: with only one Body there is no doubt which is meant.
        if len(bodies) != 1:
            raise _StepError(
                {"type": "invalid_step_payload", "message": f"{field}.face_selector.body_id not found: {body_id}"}
            )
        (body_id,) = bodies
    try:
        ref = resolve_mate_face_selector(
            bodies[body_id],
            body_id,
            direction=selector.direction,
            cylinder_radius=selector.cylinder_radius,
            near=tuple(selector.near) if selector.near else None,
            normal=tuple(selector.normal) if selector.normal else None,
        )
    except HTTPException as error:
        raise _StepError(error.detail if isinstance(error.detail, dict) else {"type": "invalid_step_payload", "message": str(error.detail)}) from None
    return SubShapeRefSchema(body_id=body_id, shape_type=SubShapeType.FACE, index=ref.index)


def _resolve_mate_edge_selector(
    target_part: Part, subshape_ref: SubShapeRefSchema, selector: EdgeSelector, field: str
) -> SubShapeRefSchema:
    """Phase 14 (`docs/assembly-scope.md` §6 `[3]`), widened by Phase D2
    (docs/ai-modelling/13-multi-part-assembly-overhaul.md) to resolve
    against *any* real Part - originally only ever `v.part` itself
    (`occurrence_id == ""`); now also a placed Occurrence's own resolved
    target Part (`_PlanValidator._resolve_occurrence_target_part`), the
    caller's job to have already resolved before calling this.
    `app.document.ai_plan_edges.resolve_edge_selector` doesn't care whether
    the Body predates this plan or which Part it belongs to (confirmed
    directly, not just assumed from its own docstring - the exact same
    call `_resolve_edges` already makes for Fillet/Chamfer), so the same
    four heuristic selectors work unchanged against either Part.
    `subshape_ref.body_id` already names which real Body to search
    (`EdgeSelector.of` has no plan-local Body-producing step to name in
    this context, so it's simply never read), the same "the ref already
    carries what identifies its own target" shape `subshape_ref` itself
    always has."""
    if subshape_ref.shape_type != SubShapeType.EDGE:
        raise _StepError(
            {
                "type": "invalid_step_payload",
                "message": f"{field}.edge_selector requires subshape_ref.shape_type == 'edge'",
            }
        )
    if selector.selector in _MATE_EDGE_SELECTOR_UNSUPPORTED_KINDS:
        raise _StepError(
            {
                "type": "invalid_step_payload",
                "message": (
                    f"{field}.edge_selector does not support {selector.selector.value} - only "
                    "top_face_edges/bottom_face_edges/vertical_edges/all_edges_of_face_at_position"
                ),
            }
        )
    bodies = compute_part_bodies(target_part, frozenset())
    if subshape_ref.body_id not in bodies:
        raise _StepError(
            {"type": "invalid_step_payload", "message": f"{field}.subshape_ref.body_id not found: {subshape_ref.body_id}"}
        )
    # `resolve_edge_selector` always returns a *list* (Fillet/Chamfer apply
    # a rounding/bevel to a whole set at once), but a Mate reference names
    # exactly one edge. `_no_matching_edges` (raised inside `resolve_edge_
    # selector` itself) already covers the zero-match case; a *multi*-match
    # is a real, honestly-documented v1 limitation, not an error this
    # function pretends away: `top_face_edges`/`bottom_face_edges`/
    # `vertical_edges` return every edge in that set for an ordinary
    # polygonal Body (a box's own 4 vertical edges, say), so this deliberately
    # takes the first result in `resolve_edge_selector`'s own stable
    # `topexp.MapShapes` order rather than rejecting outright - the same
    # trade-off `[3]`'s own scope accepts rather than solving disambiguation
    # generally (the LLM has no way to further narrow "which one" today
    # without falling back to an explicit raw index instead).
    edge_refs = resolve_edge_selector(
        bodies[subshape_ref.body_id], subshape_ref.body_id, selector.selector, selector.direction
    )
    return SubShapeRefSchema(body_id=subshape_ref.body_id, shape_type=SubShapeType.EDGE, index=edge_refs[0].index)


def _mate_entity_ref_from_step(
    v: _PlanValidator, ref: MateEntityRefStep, field: str
) -> tuple[MateEntityRef, SubShapeRefSchema | None]:
    """Returns both the structural `MateEntityRef` this dry run's own
    `create_mate`-mirroring check uses, and (Phase 14, `docs/assembly-
    scope.md` §6 `[3]`) `ref.edge_selector`'s own resolved `SubShapeRefSchema`
    when one was given - `None` otherwise, letting `_handle_mate` build
    `StepResult.resolved_mate_references` without re-deriving which
    references actually used a selector."""
    from app.document.router import _plane_ref_to_domain, _point_ref_to_domain, _subshape_ref_to_domain, _validate_point_ref

    set_count = sum(
        x is not None
        for x in (ref.subshape_ref, ref.plane_ref, ref.point_ref, ref.axis_ref, ref.midplane, ref.face_selector)
    )
    if set_count != 1:
        raise _StepError(
            {
                "type": "invalid_step_payload",
                "message": f"{field} requires exactly one of subshape_ref, plane_ref, point_ref, axis_ref, midplane or face_selector",
            }
        )
    occurrence_id = ""
    occurrence: Occurrence | None = None
    if ref.occurrence_id != "":
        occurrence_id, occurrence = v._lookup_mate_occurrence(ref.occurrence_id, f"{field}.occurrence_id")

    subshape_ref = ref.subshape_ref
    resolved_subshape_ref: SubShapeRefSchema | None = None
    if ref.edge_selector is not None:
        if subshape_ref is None:
            raise _StepError(
                {"type": "invalid_step_payload", "message": f"{field}.edge_selector requires subshape_ref"}
            )
        # Phase D2 (docs/ai-modelling/13-multi-part-assembly-overhaul.md):
        # `occurrence_id == ""` still resolves against `v.part` itself, the
        # original Phase 14 behavior; a non-root occurrence now resolves
        # against its own real target Part instead of being unconditionally
        # rejected - see `_resolve_occurrence_target_part`'s own doc
        # comment for exactly when that's possible.
        target_part = v.part if occurrence is None else v._resolve_occurrence_target_part(occurrence, field)
        subshape_ref = _resolve_mate_edge_selector(target_part, subshape_ref, ref.edge_selector, field)
        resolved_subshape_ref = subshape_ref
    if ref.face_selector is not None:
        target_part = v.part if occurrence is None else v._resolve_occurrence_target_part(occurrence, field, "face_selector")
        subshape_ref = _resolve_mate_face_selector(target_part, ref.face_selector, field)
        resolved_subshape_ref = subshape_ref

    point_ref = _point_ref_to_domain(ref.point_ref) if ref.point_ref else None
    if point_ref is not None:
        # The real create_mate route runs the same check: exactly one of vertex_ref / sketch_point_ref / fixed_point.
        try:
            _validate_point_ref(point_ref, f"{field}.point_ref")
        except HTTPException as exc:
            raise _StepError({"type": "invalid_step_payload", "message": str(exc.detail)})
    entity_ref = MateEntityRef(
        occurrence_id=occurrence_id,
        subshape_ref=_subshape_ref_to_domain(subshape_ref) if subshape_ref else None,
        plane_ref=_plane_ref_to_domain(ref.plane_ref) if ref.plane_ref else None,
        point_ref=point_ref,
        axis_ref=AxisRef(fixed_axis=ref.axis_ref.fixed_axis) if ref.axis_ref else None,
        midplane=_midplane_from_step(v, ref.midplane, f"{field}.midplane") if ref.midplane else None,
    )
    return entity_ref, resolved_subshape_ref


def _midplane_from_step(v: _PlanValidator, midplane: MidplaneRefStep, field: str) -> MidplaneRef:
    """A Width side: both faces as plane refs, the second face's occurrence resolved like any mate reference's (it only has to exist)."""
    from app.document.router import _plane_ref_to_domain

    b_occurrence_id = None
    if midplane.b_occurrence_id is not None:
        b_occurrence_id = "" if midplane.b_occurrence_id == "" else v._lookup_mate_occurrence(midplane.b_occurrence_id, f"{field}.b_occurrence_id")[0]
    return MidplaneRef(a=_plane_ref_to_domain(midplane.a), b=_plane_ref_to_domain(midplane.b), b_occurrence_id=b_occurrence_id)


_MATE_GEOMETRY = {
    MateType.COINCIDENT: "two planar faces, two axes (a cylindrical face or an edge), a planar face and a point, or two points",
    MateType.CONCENTRIC: "two axes (a cylindrical face or an edge)",
    MateType.DISTANCE: "two planar faces, two axes (a cylindrical face or an edge), a planar face and a point, or two points",
}


def _check_mate_geometry(v: _PlanValidator, mate: Mate) -> None:
    """The geometry check the real `create_mate` runs before it stores a mate (`validate_mate_geometry`): a mate type that cannot use the
    two picked kinds (a distance from a cylinder to a plane) is refused here, not halfway through the build. Skipped while a referenced
    component has no real geometry (added earlier in this same plan, or no session Document to look it up in); a raw `subshape_ref` that
    names no real face is still only found by the build, as for every other step."""
    from app.document.assembly_group import validate_mate_geometry

    if v.document is None:
        return
    tops = {top for ref in mate.references for top in mate_ref_tops(ref) if top}
    if any(o.id in tops and o.part_id not in v.document.parts for o in v.part.occurrences):
        return
    try:
        validate_mate_geometry(v.document, v.part, mate)
    except HTTPException as exc:
        detail = exc.detail if isinstance(exc.detail, dict) else {}
        if detail.get("type") == "missing_plane":
            raise _StepError({**detail, "message": "A plane_ref must name a fixed plane, a planar face or a create_plane of the component"}) from None
        if detail.get("type") != "unsupported_mate_geometry":
            return
        takes = _MATE_GEOMETRY.get(mate.type)
        message = f"A {mate.type.value} mate can't join these two references" + (f": it takes {takes}" if takes else "")
        raise _StepError({**detail, "message": message}) from None


def _handle_mate(v: _PlanValidator, step: MateStep) -> None:
    """Mirrors `app.document.router._validate_mate_create`/`create_mate`'s
    own checks: the structural ones, then the geometry one (`_check_mate_geometry`).
    Whether the mate SOLVES is not checked - this dry run genuinely behaves the same as real
    execution would, the same guarantee every other handler in this module
    already gives."""
    if len(step.references) != 2:
        raise _StepError({"type": "invalid_step_payload", "message": "A Mate must have exactly 2 references"})
    if step.type in COUPLER_TYPES or step.type in LIMIT_TYPES:
        raise _StepError({"type": "invalid_step_payload", "message": f"A {step.type.value} mate cannot be made by an AI plan"})
    resolved_pairs = [
        _mate_entity_ref_from_step(v, ref, f"references[{i}]") for i, ref in enumerate(step.references)
    ]
    references = [pair[0] for pair in resolved_pairs]
    resolved_mate_references = [pair[1] for pair in resolved_pairs]
    if set(mate_ref_tops(references[0])) & set(mate_ref_tops(references[1])):
        raise _StepError({"type": "invalid_step_payload", "message": "A Mate's two references must name different occurrences"})
    if any(r.midplane is not None for r in references) and step.type not in (MateType.COINCIDENT, MateType.DISTANCE, MateType.PARALLEL):
        raise _StepError(
            {"type": "invalid_step_payload", "message": f"A midplane (Width) reference can only be used with a coincident, distance or parallel mate, not {step.type.value}"}
        )
    if step.type in (MateType.DISTANCE, MateType.ANGLE) and step.value is None:
        raise _StepError(
            {"type": "invalid_step_payload", "message": f"A {step.type.value} Mate requires a value (mm or degrees)"}
        )
    if step.type == MateType.DISTANCE and step.value < 0:
        raise _StepError(
            {"type": "invalid_step_payload", "message": "A distance Mate's value cannot be negative: which side it is on is taken from where the parts are"}
        )
    mate = Mate(id=str(uuid.uuid4()), type=step.type, references=references, value=step.value, flipped=step.flipped)
    _check_mate_geometry(v, mate)
    v.part.mates.append(mate)
    # Phase 14 (`docs/assembly-scope.md` §6 `[3]`): `None` for both entries
    # (the overwhelmingly common case - no `edge_selector` used at all) is
    # collapsed to a bare `None` rather than `[None, None]`, mirroring
    # `resolved_edges`' own "only present when actually meaningful"
    # convention - a translator checking `is not None` doesn't need to
    # additionally check "and not all entries are None" too.
    v.resolved[step.local_id] = _Resolved(
        kind="mate",
        feature_id=mate.id,
        resolved_mate_references=resolved_mate_references if any(resolved_mate_references) else None,
    )


def _handle_add_component(v: _PlanValidator, step: AddComponentStep) -> None:
    """Assembly support Phase 18 (`docs/assembly-scope.md` §6 `[2]`): the
    first handler that places a brand-new Occurrence rather than only
    mutating an existing one. Builds a scratch stub only - `resolved_part_id`
    stays `None` (this backend never opens `relative_path`, decision #6 -
    see `AddComponentStep`'s own docstring) and no real geometry is ever
    involved, which `_mate_entity_ref_from_step` already proves is
    sufficient for a later Mate reference (that function trusts a literal
    `subshape_ref`/`plane_ref`/`point_ref` verbatim, never resolving real
    geometry against the *target* Occurrence's own Part). Mirrors
    `mergeComponentIntoDocument`'s own "the very first Occurrence a Part
    ever gets is auto-grounded" convention for `fixed`."""
    if not step.relative_path.strip():
        raise _StepError({"type": "invalid_step_payload", "message": "add_component requires a non-empty relative_path"})
    occurrence = Occurrence(
        id=str(uuid.uuid4()),
        part_id=None,
        external_ref=step.relative_path,
        name_override=step.name_override,
        fixed=len(v.part.occurrences) == 0,
    )
    v.part.occurrences.append(occurrence)
    v._local_occurrence_by_id[step.local_id] = occurrence
    v.resolved[step.local_id] = _Resolved(kind="add_component", feature_id=occurrence.id)


def _handle_move_component(v: _PlanValidator, step: MoveComponentStep) -> None:
    from app.document.router import _validate_occurrence_transform_payload

    occurrence = v._lookup_occurrence(step.occurrence_id, "occurrence_id")
    if occurrence.fixed:
        # The real `move_component` endpoint rejects a grounded occurrence the
        # same way (`_occurrence_is_fixed`) - fail here, in the dry run, rather
        # than only after earlier steps have already been built.
        raise _StepError({"type": "occurrence_is_fixed", "occurrence_id": step.occurrence_id})
    _validate_occurrence_transform_payload(step.rotation_axis, step.rotation_angle_degrees)
    occurrence.transform = RigidTransform(
        translation=step.translation,
        rotation_axis=step.rotation_axis,
        rotation_angle_degrees=step.rotation_angle_degrees,
    )
    v.resolved[step.local_id] = _Resolved(kind="move_component", feature_id=occurrence.id)


def _handle_hide_component(v: _PlanValidator, step: HideComponentStep) -> None:
    occurrence = v._lookup_occurrence(step.occurrence_id, "occurrence_id")
    occurrence.hidden = True
    v.resolved[step.local_id] = _Resolved(kind="hide_component", feature_id=occurrence.id)


def _handle_pattern_component(v: _PlanValidator, step: PatternComponentStep) -> None:
    """Phase 14 (`docs/assembly-scope.md` §6 `[1] partial`): mirrors
    `create_component_pattern`'s own structural-only validation exactly
    (like `_handle_mate`, no OCCT resolution happens here - a
    `ComponentPattern` has no geometry of its own to resolve at
    creation/dry-run time, only Occurrence references and numeric
    parameters, see `ComponentPattern`'s own "re-derive, don't cache"
    docstring - real expansion only ever happens at `GET .../assembly-mesh`
    fetch time). Reuses `_validate_component_pattern_source_occurrence_ids`/
    `_validate_component_pattern_payload`/`_component_pattern_axis_to_domain`
    directly, the same real-backend-validator-reuse convention every other
    handler in this module already follows."""
    from app.document.router import (
        _component_pattern_axis_to_domain,
        _validate_component_pattern_payload,
        _validate_component_pattern_source_occurrence_ids,
    )

    source_occurrence_ids = [
        v._lookup_occurrence(local_id, "source_occurrence_ids").id for local_id in step.source_occurrence_ids
    ]
    _validate_component_pattern_source_occurrence_ids(v.part, source_occurrence_ids)
    pattern_type = ComponentPatternType(step.pattern_type)
    axis = _component_pattern_axis_to_domain(step.axis)
    _validate_component_pattern_payload(
        pattern_type,
        step.direction,
        step.count,
        axis,
        step.count_angular,
        step.angle_total,
        step.skip_indices,
        count_2=step.count_2,
        direction_2=step.direction_2,
    )
    pattern = ComponentPattern(
        id=str(uuid.uuid4()),
        source_occurrence_ids=source_occurrence_ids,
        pattern_type=pattern_type,
        direction=step.direction,
        count=step.count,
        spacing=step.spacing,
        reverse=step.reverse,
        direction_2=step.direction_2,
        count_2=step.count_2,
        spacing_2=step.spacing_2,
        reverse_2=step.reverse_2,
        axis=axis,
        count_angular=step.count_angular,
        angle_total=step.angle_total,
        reverse_angular=step.reverse_angular,
        skip_indices=list(step.skip_indices),
        orient_with_rotation=step.orient_with_rotation,
    )
    v.part.component_patterns.append(pattern)
    v.resolved[step.local_id] = _Resolved(kind="pattern_component", feature_id=pattern.id)


def _handle_isolate_component(v: _PlanValidator, step: IsolateComponentStep) -> None:
    """Hides every *other* top-level Occurrence of the Part `step.occurrence_id`
    belongs to and un-hides that Occurrence itself - see
    `IsolateComponentStep`'s own docstring for how this differs from the
    client's session-only Isolate toggle."""
    occurrence = v._lookup_occurrence(step.occurrence_id, "occurrence_id")
    for other in v.part.occurrences:
        other.hidden = other.id != occurrence.id
    v.resolved[step.local_id] = _Resolved(kind="isolate_component", feature_id=occurrence.id)


# --- Fillet / Chamfer ----------------------------------------------------


def _resolve_edges(v: _PlanValidator, edges) -> tuple[list, list[SubShapeRefSchema]]:
    """Returns both the real `SubShapeRef`s (for this scratch pass's own
    `resolve_fillet`/`resolve_chamfer` structural check) and their
    `StepResult.resolved_edges` wire counterpart, with `body_id` rewritten
    from this pass's own scratch Feature id back to `edges.of`'s plan
    local_id (plus any `#N` multi-solid suffix `_resolve_body_shape`
    added) - see that field's own doc comment.

    Workstream 12 (docs/ai-modelling/12-provenance-edge-selectors.md):
    `EDGE_FROM_SKETCH_POINT`/`EDGE_FROM_SKETCH_LINE` additionally need
    `edges.sketch_point_ref`/`sketch_line_ref` resolved from a plan-local
    `local_id` to the real sketch entity id `app.document.extrude`'s
    provenance cache is actually keyed by - exactly the same "resolve
    local_id to real id, let the caller pass real ids onward" split every
    other field in this module already follows (see `_entity_ref`). Can
    never be `existing:<id>` (`_lookup`'s own `_lookup_existing` fallback
    has no `sketch_point`/`sketch_line` case - an existing Sketch's
    individual entities are never directly referenceable, per this
    module's own docstring)."""
    if edges.of is None:
        raise _StepError({"type": "invalid_step_payload", "message": "edges.of is required for fillet/chamfer"})
    target = v._lookup_body(edges.of, "edges.of")
    sketch_point_id = None
    sketch_line_id = None
    if edges.selector == EdgeSelectorKind.EDGE_FROM_SKETCH_POINT:
        if edges.sketch_point_ref is None:
            raise _StepError({"type": "invalid_step_payload", "message": "edge_from_sketch_point requires sketch_point_ref"})
        sketch_point_id = v._lookup(edges.sketch_point_ref, frozenset({"sketch_point"}), "edges.sketch_point_ref").point_id
    elif edges.selector == EdgeSelectorKind.EDGE_FROM_SKETCH_LINE:
        if edges.sketch_line_ref is None:
            raise _StepError({"type": "invalid_step_payload", "message": "edge_from_sketch_line requires sketch_line_ref"})
        sketch_line_id = v._lookup(edges.sketch_line_ref, frozenset({"sketch_line"}), "edges.sketch_line_ref").entity_id

    bodies = compute_part_bodies(v.part, frozenset())
    body_id, body_shape = v._resolve_body_shape(bodies, target.feature_id)
    edge_refs = resolve_edge_selector(
        body_shape,
        body_id,
        edges.selector,
        edges.direction,
        part=v.part,
        feature_id=target.feature_id,
        sketch_point_id=sketch_point_id,
        sketch_line_id=sketch_line_id,
        far=edges.far,
    )
    suffix = body_id[len(target.feature_id) :]
    resolved_edges = [
        SubShapeRefSchema(body_id=f"{edges.of}{suffix}", shape_type=ref.shape_type, index=ref.index)
        for ref in edge_refs
    ]
    return edge_refs, resolved_edges


def _handle_fillet(v: _PlanValidator, step: FilletStep) -> None:
    if step.radius <= 0:
        raise _StepError({"type": "invalid_step_payload", "message": "radius must be greater than 0"})
    edge_refs, resolved_edges = _resolve_edges(v, step.edges)
    feature = FilletFeature(id=str(uuid.uuid4()), edge_refs=edge_refs, radius=step.radius)
    resolve_fillet(v.part, feature)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="fillet", feature_id=feature.id, resolved_edges=resolved_edges)


def _handle_chamfer(v: _PlanValidator, step: ChamferStep) -> None:
    if step.distance <= 0:
        raise _StepError({"type": "invalid_step_payload", "message": "distance must be greater than 0"})
    edge_refs, resolved_edges = _resolve_edges(v, step.edges)
    feature = ChamferFeature(id=str(uuid.uuid4()), edge_refs=edge_refs, distance=step.distance)
    resolve_chamfer(v.part, feature)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="chamfer", feature_id=feature.id, resolved_edges=resolved_edges)


def _resolve_shell_faces(v: _PlanValidator, step: ShellStep) -> tuple[str, list, list[SubShapeRefSchema]]:
    """`ShellStep`'s own `_resolve_edges` counterpart: resolves `body_of` to
    a real Body (`v._lookup_body`/`v._resolve_body_shape` - the same "may be
    `#N`-suffixed for a multi-solid Extrude result" resolution Fillet/
    Chamfer's own `edges.of` already goes through), then each
    `faces_to_remove` `CardinalDirection` entry to a real FACE `SubShapeRef`
    on that Body via `app.document.ai_plan_edges.resolve_face_selector`.

    Returns three things: the resolved real body_id (must be the exact same
    `#N`-suffixed id every returned face ref itself carries, since
    `ShellFeature.body_id` and `resolve_shell_from_bodies`'s own cross-body
    check compare them directly - unlike Fillet/Chamfer, whose
    `ChamferFeature`/`FilletFeature` have no separate `body_id` field at all,
    Shell's own `faces_to_remove` needs one to name the Body being hollowed,
    distinct from the faces being opened), the real face refs (for
    `ShellFeature.faces_to_remove`), and their `StepResult.resolved_faces`
    wire counterpart with `body_id` rewritten from this pass's own scratch
    body id back to `body_of`'s plan local_id (plus any `#N` suffix) - the
    exact same rewrite `_resolve_edges` already does for
    `StepResult.resolved_edges`."""
    target = v._lookup_body(step.body_of, "body_of")
    bodies = compute_part_bodies(v.part, frozenset())
    body_id, body_shape = v._resolve_body_shape(bodies, target.feature_id)
    faces_to_remove = [resolve_face_selector(body_shape, body_id, direction) for direction in step.faces_to_remove]
    suffix = body_id[len(target.feature_id) :]
    resolved_faces = [
        SubShapeRefSchema(body_id=f"{step.body_of}{suffix}", shape_type=ref.shape_type, index=ref.index)
        for ref in faces_to_remove
    ]
    return body_id, faces_to_remove, resolved_faces


def _handle_shell(v: _PlanValidator, step: ShellStep) -> None:
    if step.thickness <= 0:
        raise _StepError({"type": "invalid_step_payload", "message": "thickness must be greater than 0"})
    if not step.faces_to_remove:
        raise _StepError({"type": "invalid_step_payload", "message": "shell requires at least one faces_to_remove entry"})
    body_id, faces_to_remove, resolved_faces = _resolve_shell_faces(v, step)
    feature = ShellFeature(
        id=str(uuid.uuid4()),
        body_id=body_id,
        faces_to_remove=faces_to_remove,
        thickness=step.thickness,
        thickness_direction=step.thickness_direction,
    )
    resolve_shell(v.part, feature)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="shell", feature_id=feature.id, resolved_faces=resolved_faces)


# --- Pattern / Mirror / Create Plane -------------------------------------


def _axis_ref(v: _PlanValidator, step: AxisStep | None, field: str) -> AxisRef | None:
    """The one translation of an `AxisStep` (Revolve's `axis`, Pattern's `direction_1` / `direction_2` / `axis`, Move Body's
    `rotation_axis`): exactly one of `fixed_axis` / `sketch_line_ref`. Whether the axis suits the step (a Revolve's must lie in the
    Sketch's plane) is the resolver's, run by each handler."""
    if step is None:
        return None
    if (step.fixed_axis is None) == (step.sketch_line_ref is None):
        raise _StepError({"type": "invalid_step_payload", "message": f"{field} requires exactly one of fixed_axis or sketch_line_ref"})
    if step.fixed_axis is not None:
        return AxisRef(fixed_axis=step.fixed_axis)
    line = v._lookup(step.sketch_line_ref, frozenset({"sketch_line"}), field)
    return AxisRef(sketch_line_ref=v._entity_ref(line, SketchEntityType.LINE))


def _handle_pattern(v: _PlanValidator, step: PatternStep) -> None:
    source_body_ids = [v._lookup_body(s, "source_body_ids").feature_id for s in step.source_body_ids]
    tool_feature_id = v._lookup_body(step.tool_feature_id, "tool_feature_id").feature_id if step.tool_feature_id else None
    feature = PatternFeature(
        id=str(uuid.uuid4()),
        source_body_ids=source_body_ids,
        pattern_type=step.pattern_type,
        direction_1=_axis_ref(v, step.direction_1, "direction_1"),
        count_1=step.count_1,
        spacing_1=step.spacing_1,
        reverse_1=step.reverse_1,
        direction_2=_axis_ref(v, step.direction_2, "direction_2"),
        count_2=step.count_2,
        spacing_2=step.spacing_2,
        reverse_2=step.reverse_2,
        axis=_axis_ref(v, step.axis, "axis"),
        count_angular=step.count_angular,
        angle_total=step.angle_total,
        reverse_angular=step.reverse_angular,
        skip_indices=list(step.skip_indices),
        merge=step.merge,
        tool_feature_id=tool_feature_id,
    )
    resolve_pattern(v.part, feature)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="pattern", feature_id=feature.id)


def _handle_mirror(v: _PlanValidator, step: MirrorStep) -> None:
    source_body_ids = [v._lookup_body(s, "source_body_ids").feature_id for s in step.source_body_ids]
    tool_feature_id = v._lookup_body(step.tool_feature_id, "tool_feature_id").feature_id if step.tool_feature_id else None
    mirror_plane = _plane_ref(v, step.mirror_plane, "mirror_plane")
    feature = MirrorFeature(
        id=str(uuid.uuid4()),
        source_body_ids=source_body_ids,
        mirror_plane=mirror_plane,
        merge=step.merge,
        tool_feature_id=tool_feature_id,
    )
    resolve_mirror(v.part, feature)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="mirror", feature_id=feature.id)


def _plane_ref(v: _PlanValidator, step: MirrorPlaneStep, field: str) -> PlaneRef:
    if (step.fixed_plane is None) == (step.plane_feature_id is None):
        raise _StepError({"type": "invalid_step_payload", "message": f"{field} requires exactly one of fixed_plane or plane_feature_id"})
    if step.fixed_plane is not None:
        return PlaneRef(fixed_plane=step.fixed_plane)
    plane_feature = v._lookup(step.plane_feature_id, frozenset({"create_plane"}), field)
    return PlaneRef(plane_feature_id=plane_feature.feature_id)


def _handle_create_plane(v: _PlanValidator, step: CreatePlaneStep) -> None:
    line_ref = None
    point_ref = None
    point_refs: list[PointRef] = []
    if step.plane_type == PlaneType.NORMAL_TO_LINE_AT_POINT:
        if step.line_ref is None or step.point_ref is None:
            raise _StepError({"type": "invalid_step_payload", "message": "normal_to_line_at_point requires line_ref and point_ref"})
        line = v._lookup(step.line_ref, frozenset({"sketch_line"}), "line_ref")
        point = v._lookup(step.point_ref, frozenset({"sketch_point"}), "point_ref")
        line_ref = v._entity_ref(line, SketchEntityType.LINE)
        point_ref = SketchEntityRef(sketch_id=point.owning_sketch_id, entity_type=SketchEntityType.POINT, entity_id=point.point_id)
    else:
        if len(step.point_refs) != 3:
            raise _StepError({"type": "invalid_step_payload", "message": "three_points requires exactly 3 point_refs"})
        for entry in step.point_refs:
            if isinstance(entry, OriginPointStep):
                point_refs.append(PointRef(fixed_point=FixedPoint.ORIGIN))
                continue
            point = v._lookup(entry, frozenset({"sketch_point"}), "point_refs")
            point_refs.append(
                PointRef(sketch_point_ref=SketchEntityRef(sketch_id=point.owning_sketch_id, entity_type=SketchEntityType.POINT, entity_id=point.point_id))
            )

    feature = CreatePlaneFeature(
        id=str(uuid.uuid4()),
        plane_type=step.plane_type,
        line_ref=line_ref,
        point_ref=point_ref,
        point_refs=point_refs,
    )
    resolve_create_plane(v.part, feature)
    v.part.add_feature(feature)
    v.resolved[step.local_id] = _Resolved(kind="create_plane", feature_id=feature.id)


def _handle_gear_request(v: _PlanValidator, step: GearRequestStep) -> None:
    v.resolved[step.local_id] = _Resolved(kind="gear_request", feature_id=step.local_id)


_HANDLERS = {
    "sketch": _handle_sketch,
    "sketch_point": _handle_sketch_point,
    "sketch_line": _handle_sketch_line,
    "sketch_circle": _handle_sketch_circle,
    "sketch_arc": _handle_sketch_arc,
    "sketch_ellipse": _handle_sketch_ellipse,
    "sketch_polygon": _handle_sketch_polygon,
    "sketch_slot": _handle_sketch_slot,
    "sketch_rectangle": _handle_sketch_rectangle,
    "sketch_3d": _handle_sketch_3d,
    "fabrication": _handle_fabrication,
    "extrude": _handle_extrude,
    "revolve": _handle_revolve,
    "sweep": _handle_sweep,
    "fillet": _handle_fillet,
    "chamfer": _handle_chamfer,
    "shell": _handle_shell,
    "pattern": _handle_pattern,
    "mirror": _handle_mirror,
    "create_plane": _handle_create_plane,
    "gear_request": _handle_gear_request,
    "loft": _handle_loft,
    "merge": _handle_merge,
    "boolean": _handle_boolean,
    "delete_body": _handle_delete_body,
    "scale_body": _handle_scale_body,
    "move_body": _handle_move_body,
    "add_component": _handle_add_component,
    "mate": _handle_mate,
    "move_component": _handle_move_component,
    "hide_component": _handle_hide_component,
    "isolate_component": _handle_isolate_component,
    "pattern_component": _handle_pattern_component,
}
