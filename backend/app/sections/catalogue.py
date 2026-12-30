"""Reads the families in `data/`, one JSON file each (its format: data/README.md). A file that is wrong is an error, never half a family."""

import functools
import json
from pathlib import Path

from fastapi import HTTPException

from app.sections.check import check_dims
from app.sections.materials import MATERIALS
from app.sections.schemas import SectionCatalogue, SectionFamily, SectionSize

DATA_DIR = Path(__file__).parent / "data"

_FAMILY_KEYS = {"id", "name", "region", "standard", "edition", "sources", "shape", "materials", "sizes"}
_SIZE_KEYS = {"name", "dims", "kg_m", "common"}


def load_family(path: Path) -> SectionFamily:
    data = json.loads(path.read_text(encoding="utf-8"))

    def need(condition: bool, what: str) -> None:
        if not condition:
            raise ValueError(f"{path.name}: {what}")

    need(set(data) == _FAMILY_KEYS, f"a family has {', '.join(sorted(_FAMILY_KEYS))}")
    need(data["id"] == path.stem, "the id is the file's name")
    need(all(data[key] for key in _FAMILY_KEYS), "nothing is left empty")
    need(len(set(data["sources"])) >= 2, "two sources for each family")
    known = {material.id for material in MATERIALS}
    need(set(data["materials"]) <= known, "a material is not in materials.py")

    sizes, names = [], set()
    for size in data["sizes"]:
        need(set(size) == _SIZE_KEYS, f"a size has {', '.join(sorted(_SIZE_KEYS))}")
        need(size["name"] not in names, f"{size['name']} is there twice")
        need(size["kg_m"] > 0, f"{size['name']}: kg_m must be more than zero")
        names.add(size["name"])
        try:
            dims = check_dims(data["shape"], size["dims"])
        except HTTPException as error:
            need(False, f"{size['name']}: {error.detail['reason']}")
        sizes.append(SectionSize(name=size["name"], dims=dims, kg_m=size["kg_m"], common=size["common"]))

    return SectionFamily(
        id=data["id"],
        name=data["name"],
        region=data["region"],
        standard=data["standard"],
        source="; ".join(data["sources"]),
        shape=data["shape"],
        materials=data["materials"],
        sizes=sizes,
    )


def load_catalogue(data_dir: Path) -> SectionCatalogue:
    return SectionCatalogue(families=[load_family(path) for path in sorted(data_dir.glob("*.json"))], materials=MATERIALS)


@functools.cache
def catalogue() -> SectionCatalogue:
    return load_catalogue(DATA_DIR)
