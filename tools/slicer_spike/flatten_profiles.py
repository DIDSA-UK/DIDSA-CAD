"""Resolve OrcaSlicer's inheriting printer / process / filament profiles into three flat files its command line accepts.

    python3 flatten_profiles.py <orca>/resources/profiles Creality "Creality Ender-3 V2 Neo 0.4 nozzle" \
        "0.20mm Standard @Creality Ender3V2Neo" "Creality Generic PLA" out/

Orca's command line fails (-51) on a profile that still has `inherits`, so each one is merged with its parents, child values last.
"""

import json
import sys
from pathlib import Path


def load_index(profiles: Path, vendor: str) -> dict:
    index = {}
    for folder in (profiles / "OrcaFilamentLibrary", profiles / vendor):  # the vendor's own files win
        for path in folder.rglob("*.json"):
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
            except ValueError:
                continue
            if isinstance(data, dict) and "name" in data:
                index[(data.get("type"), data["name"])] = data
    return index


def flatten(index: dict, kind: str, name: str) -> dict:
    own = index[(kind, name)]
    out = flatten(index, kind, own["inherits"]) if own.get("inherits") else {}
    out.update({k: v for k, v in own.items() if k != "inherits"})
    return out


def main() -> None:
    profiles, vendor, machine, process, filament, out = sys.argv[1:7]
    index = load_index(Path(profiles), vendor)
    Path(out).mkdir(parents=True, exist_ok=True)
    for kind, name in (("machine", machine), ("process", process), ("filament", filament)):
        data = flatten(index, kind, name)
        data["from"] = "system"
        (Path(out) / f"{kind}.json").write_text(json.dumps(data, indent=1), encoding="utf-8")
        print(kind, name, len(data), "settings")


if __name__ == "__main__":
    main()
