"""The shapes of `GET /document/sections`."""

from pydantic import BaseModel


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
