"""What we allow a printer to do, whatever its profile says, and our own changes to Orca's profiles.

Orca's printer profiles state no maximum temperature, and offer the stock Ender-3 V2 Neo a 290 C filament. So the limits are ours.
"""

import math
from dataclasses import dataclass


@dataclass(frozen=True)
class Limits:
    """What one printer may be heated to. There is none above `HARDEST`: making one is an error, wherever the numbers came from."""

    max_nozzle_c: float
    max_bed_c: float
    confirmed: bool

    def __post_init__(self):
        for value, most in ((self.max_nozzle_c, HARDEST_NOZZLE_C), (self.max_bed_c, HARDEST_BED_C)):
            if not (math.isfinite(value) and 0 <= value <= most):
                raise ValueError(f"a limit of {value} C is above our own ceiling of {most} C")


# Our own ceiling, for every printer and above all for those a user describes: no request, setting, file or saved print gets past it.
# 300 C is about as far as the usual thermistor of an all-metal hot end can still be trusted to measure; 120 C is a hot bed for ABS.
# The app has its own copy, to say so while typing (`client/lib/slicer/my_profiles.dart`), but this one decides.
HARDEST_NOZZLE_C = 300
HARDEST_BED_C = 120
# For the heated chamber some printers have. The hottest in Orca's own profiles is 75 C.
HARDEST_CHAMBER_C = 80


# Printers whose limits we have looked up. Key: Orca's `printer_model` (every nozzle size of it).
CONFIRMED = {
    # "Nozzle Temperature up to 260 C, Heat Bed Temperature up to 100 C": the specification sheet for the Ender 3 V2 Neo (seller WOL 3D,
    # manufacturer Creality), https://www.farnell.com/datasheets/3990939.pdf, sent by the owner on 23 Dec 2026. Creality's own page was not seen.
    "Creality Ender-3 V2 Neo": Limits(260, 100, True),
}
# Every other printer: what a hot end with a PTFE lining survives, and a common bed.
DEFAULT = Limits(260, 110, False)


def limits_for(printer_model: str) -> Limits:
    return CONFIRMED.get(printer_model, DEFAULT)


# Our own changes to a profile, applied after flattening: {(kind, Orca's exact name): {Orca's setting: value}}.
# Kinds: "machine", "process", "filament". Values are written as in Orca's files: text, or a list of text for a filament setting.
# Example: ("process", "0.20mm Standard @Creality Ender3V2Neo"): {"support_speed": "50"}
PROFILE_CHANGES: dict[tuple[str, str], dict] = {}
