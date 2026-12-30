"""The materials sections are sold in, as `GET /document/sections` names them. Each is one of the app's built-in materials
(`client/lib/materials/material_seed_data.dart`): same id, name and density, and the strengths stay there. A test on each side checks both lists
against `backend/tests/data/section_materials.json`."""

from app.sections.schemas import SectionMaterial


def _material(id: str, name: str, density_g_cm3: float) -> SectionMaterial:
    return SectionMaterial(id=id, name=name, density_g_cm3=density_g_cm3)


# The four the app already had. The grades in the investigation's section 6 wait for their datasheets.
MATERIALS: list[SectionMaterial] = [
    _material("seed-astm-a36-steel", "ASTM A36 Steel", 7.85),
    _material("seed-stainless-steel-304", "Stainless Steel 304", 8.00),
    _material("seed-stainless-steel-316", "Stainless Steel 316", 8.00),
    _material("seed-aluminum-6061-t6", "Aluminum 6061-T6", 2.70),
]
