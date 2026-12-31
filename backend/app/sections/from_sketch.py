"""A section the user drew: the outline of a sketch of the part, or of the one sketch of an AI's plan (docs/fabrications-worker-briefs.md, brief
F). Nothing of the document is changed: the plan's sketch is made, read and thrown away.

The outline is in the sketch's own coordinates, `x` right and `y` up, then moved so that 0,0 is the middle of its box; `origin` says where the
sketch's own 0,0 has gone."""

from __future__ import annotations

from app.document.ai_plan import read_sketch_plan
from app.document.ai_plan_schemas import PlanStep
from app.document.extrude import wire_for_profile
from app.document.models import ResolvedPlane
from app.fabrication import section_shape
from app.fabrication.state import _REASONS
from app.sections.arcs import sides_of
from app.sections.check import section_error
from app.sketch.models import Sketch
from app.sketch.profile import Profile, ProfileStatus, detect_profile
from app.sketch.store import get_sketch_or_404

_FLAT = ResolvedPlane(origin=(0.0, 0.0, 0.0), x_axis=(1.0, 0.0, 0.0), y_axis=(0.0, 1.0, 0.0), normal=(0.0, 0.0, 1.0))

_NOT_ONE_SHAPE = "A section is one shape, with holes in it or none."
_NO_PROFILE = {
    ProfileStatus.NO_LOOP: "The sketch has no closed shape.",
    ProfileStatus.BRANCH: "The sketch has no closed shape: more than two lines meet at a point of it.",
    ProfileStatus.MULTIPLE_LOOPS: f"The sketch has several separate shapes. {_NOT_ONE_SHAPE}",
    ProfileStatus.INVALID_NESTING: "A hole of the sketch has a shape inside it. A section is one shape with holes in it.",
    ProfileStatus.OVERLAPPING_LOOPS: "Two shapes of the sketch cross or touch each other.",
}
_PLAN_KINDS = {
    "sketch_point", "sketch_line", "sketch_circle", "sketch_arc", "sketch_ellipse", "sketch_polygon", "sketch_slot", "sketch_rectangle",
}


def outline_of_sketch(sketch: Sketch) -> dict:
    """The `outline` of an `own` section (`loops`, `origin`), or 422 `invalid_section` saying why the sketch is no section."""
    found = detect_profile(sketch)
    if found.status != ProfileStatus.CLOSED_LOOP:
        raise section_error(_NO_PROFILE.get(found.status, "The sketch has no closed shape."))
    profile: Profile = found.profile
    if profile.islands:
        raise section_error(_NOT_ONE_SHAPE)
    expanded = sketch.expand_pattern_and_mirror_instances()
    try:
        loops = []
        for loop in [profile, *profile.inner_loops]:
            sides = sides_of(wire_for_profile(expanded, loop, _FLAT))
            loops.append([{"start": s.start, "end": s.end, "mid": s.mid} for s in sides])
        made = section_shape.outline("own", {}, {"loops": loops, "origin": (0.0, 0.0)})
    except section_shape.InvalidSection as error:
        raise section_error(_REASONS.get(error.reason, "No outline can be drawn for this sketch.")) from None
    except RuntimeError:  # the kernel's: sides of no length, ends that do not meet
        raise section_error("No outline can be drawn for this sketch.") from None
    return {"loops": made.as_loops(), "origin": list(made.origin)}


def outline_of_plan(steps: list[PlanStep]) -> dict:
    """The same for a plan of one 2D sketch and what is drawn in it."""
    sketches = [step for step in steps if step.kind == "sketch"]
    if len(sketches) != 1 or any(step.kind != "sketch" and step.kind not in _PLAN_KINDS for step in steps):
        raise section_error("A plan for a section holds one sketch and what is drawn in it, nothing else.")

    def read(plan, results) -> dict:
        for step, result in zip(steps, results):
            if not result.ok:
                error = result.error or {}
                said = error.get("message") or str(error.get("type", "it can not be done")).replace("_", " ")
                raise section_error(f"Step {step.local_id}: {said}")
        return outline_of_sketch(get_sketch_or_404(plan.resolved[sketches[0].local_id].sketch_id))

    return read_sketch_plan(steps, read)
