"""`GET /document/sections`, `POST /document/sections/outline`, and `/from-sketch` and `/from-plan` for a section the user or an AI drew.
`app.document.router` includes `sections_router`, so they have the document routes' prefix and session. None changes the document (the POSTs
are in `session_hooks._NON_MUTATING`)."""

from fastapi import APIRouter, HTTPException

from app.document.models import SketchFeature
from app.document.store import get_part_or_404
from app.fabrication import section_shape
from app.fabrication.state import _REASONS as _OWN_REASONS
from app.sections.catalogue import catalogue
from app.sections.check import check_dims, section_error
from app.sections.from_sketch import outline_of_plan, outline_of_sketch
from app.sections.schemas import (
    OwnSectionOutline,
    SectionCatalogue,
    SectionFromPlanRequest,
    SectionFromSketchRequest,
    SectionOutline,
    SectionOutlineRequest,
)
from app.sketch.store import get_sketch_or_404

sections_router = APIRouter()

# `check.py` refuses what it can say something about. These are the outline code's own reasons, for a size at the very edge of what fits.
_REASONS = {"wall_too_thick": "The wall is too thick for this size.", "radius_too_large": "A radius does not fit this size."}


@sections_router.get("/sections", response_model=SectionCatalogue)
def get_sections() -> SectionCatalogue:
    return catalogue()


@sections_router.post("/sections/outline", response_model=SectionOutline)
def post_section_outline(request: SectionOutlineRequest) -> dict:
    """The outline of a typed size, of a catalogue one, or of a section the user drew (shape "own", with its `outline`)."""
    if request.shape == "own":
        if request.outline is None or request.dims:
            raise section_error("A section that was drawn is given by its outline, and has no sizes.")
        return _described(request.outline)
    dims = check_dims(request.shape, request.dims)
    try:
        return section_shape.describe(request.shape, dims)
    except section_shape.InvalidSection as error:
        raise section_error(_REASONS.get(error.reason, "No outline can be drawn for these sizes.")) from None


@sections_router.post("/sections/from-sketch", response_model=OwnSectionOutline)
def post_from_sketch(request: SectionFromSketchRequest) -> dict:
    """A closed sketch of the part as a section: what to keep (`loops`, `origin`) and what it comes to."""
    feature = get_part_or_404(request.part_id).get_feature(request.sketch_feature_id)
    if not isinstance(feature, SketchFeature):
        raise HTTPException(status_code=404, detail="Sketch not found")
    return _own_answer(outline_of_sketch(get_sketch_or_404(feature.sketch_id)))


@sections_router.post("/sections/from-plan", response_model=OwnSectionOutline)
def post_from_plan(request: SectionFromPlanRequest) -> dict:
    """The same for the one sketch of an AI's plan. The part is neither read nor changed."""
    return _own_answer(outline_of_plan(request.steps))


def _described(outline: dict) -> dict:
    try:
        return section_shape.describe("own", {}, outline)
    except section_shape.InvalidSection as error:
        raise section_error(_OWN_REASONS.get(error.reason, "No outline can be drawn for this section.")) from None


def _own_answer(outline: dict) -> dict:
    return {**_described(outline), "origin": outline["origin"]}
