"""The materials sections are sold in, as `GET /document/sections` names them. Each is one of the app's built-in materials
(`client/lib/materials/material_seed_data.dart`): same id, name and density, and the strengths stay there. A test on each side checks both lists
against `backend/tests/data/section_materials.json`."""

from app.sections.schemas import SectionMaterial


def _material(id: str, name: str, density_g_cm3: float) -> SectionMaterial:
    return SectionMaterial(id=id, name=name, density_g_cm3=density_g_cm3)


# Those a family is sold in, and no others. Where each density comes from: data/README.md.
MATERIALS: list[SectionMaterial] = [
    _material("seed-s235jr-steel", "S235JR Steel", 7.85),
    _material("seed-s275jr-steel", "S275JR Steel", 7.85),
    _material("seed-s355j2-steel", "S355J2 Steel", 7.85),
    _material("seed-s235jrh-steel", "S235JRH Steel", 7.85),
    _material("seed-s275j2h-steel", "S275J2H Steel", 7.85),
    _material("seed-s355j2h-steel", "S355J2H Steel", 7.85),
    _material("seed-stainless-steel-304", "Stainless Steel 304", 8.00),
    _material("seed-stainless-steel-316", "Stainless Steel 316", 8.00),
    _material("seed-stainless-steel-304l-1-4307", "Stainless Steel 304L / 1.4307", 7.90),
    _material("seed-stainless-steel-316l-1-4404", "Stainless Steel 316L / 1.4404", 7.96),
    _material("seed-aluminum-6063-t6", "Aluminum 6063-T6", 2.70),
    _material("seed-aluminum-6082-t6", "Aluminum 6082-T6", 2.70),
]
