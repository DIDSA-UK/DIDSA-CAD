"""`GET /document/sections` and `POST /document/sections/outline`. `app.document.router` includes `sections_router`, so they have the document
routes' prefix and session. Neither reads or changes the document (the POST is in `session_hooks._NON_MUTATING`)."""

from fastapi import APIRouter

from app.fabrication import section_shape
from app.sections.catalogue import catalogue
from app.sections.check import check_dims, section_error
from app.sections.schemas import SectionCatalogue, SectionOutline, SectionOutlineRequest

sections_router = APIRouter()

# `check.py` refuses what it can say something about. These are the outline code's own reasons, for a size at the very edge of what fits.
_REASONS = {"wall_too_thick": "The wall is too thick for this size.", "radius_too_large": "A radius does not fit this size."}


@sections_router.get("/sections", response_model=SectionCatalogue)
def get_sections() -> SectionCatalogue:
    return catalogue()


@sections_router.post("/sections/outline", response_model=SectionOutline)
def post_section_outline(request: SectionOutlineRequest) -> dict:
    """The outline of a typed size, or of a catalogue one. A section the user drew ("own") has no sizes to type, so it is refused here."""
    dims = check_dims(request.shape, request.dims)
    try:
        return section_shape.describe(request.shape, dims)
    except section_shape.InvalidSection as error:
        raise section_error(_REASONS.get(error.reason, "No outline can be drawn for these sizes.")) from None
