"""`GET /document/sections`. `app.document.router` includes `sections_router`, so it has the document routes' prefix and session."""

from fastapi import APIRouter

from app.sections.catalogue import catalogue
from app.sections.schemas import SectionCatalogue

sections_router = APIRouter()


@sections_router.get("/sections", response_model=SectionCatalogue)
def get_sections() -> SectionCatalogue:
    return catalogue()
