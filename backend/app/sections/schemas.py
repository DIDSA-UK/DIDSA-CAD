"""The shapes of `GET /document/sections` and `POST /document/sections/outline`."""

from typing import Any

from pydantic import BaseModel, Field

from app.document.ai_plan_schemas import PlanStep


class SectionMaterial(BaseModel):
    id: str
    name: str
    density_g_cm3: float


class SectionSize(BaseModel):
    name: str
    dims: dict[str, float]
    kg_m: float
    common: bool


class SectionFamily(BaseModel):
    id: str
    name: str
    region: str
    standard: str
    source: str
    shape: str
    materials: list[str]
    sizes: list[SectionSize]


class SectionCatalogue(BaseModel):
    families: list[SectionFamily]
    materials: list[SectionMaterial]


class SectionOutlineRequest(BaseModel):
    shape: str
    dims: dict[str, Any]  # any value, so that a wrong one is refused as `invalid_section` (`check.py`)
    outline: dict[str, Any] | None = None  # `loops` and `origin`, of shape "own" only


class SectionFromSketchRequest(BaseModel):
    part_id: str
    sketch_feature_id: str


class SectionFromPlanRequest(BaseModel):
    version: int = 1
    steps: list[PlanStep] = Field(max_length=2000)


class OutlineSide(BaseModel):
    """Straight, or an arc through `mid`, which is half way along it."""

    start: tuple[float, float]
    end: tuple[float, float]
    mid: tuple[float, float] | None


class SectionOutline(BaseModel):
    loops: list[list[OutlineSide]]  # each anticlockwise, holes too; the first is the outside
    area_mm2: float
    centroid: tuple[float, float]
    kg_m_steel: float
    anchors: dict[str, tuple[float, float]]  # "1" to "9" as a phone keypad over the bounding box, and "centroid"


class OwnSectionOutline(SectionOutline):
    """Of a drawn section: `loops` moved so that 0,0 is the middle of the box, and where the sketch's own 0,0 went."""

    origin: tuple[float, float]
