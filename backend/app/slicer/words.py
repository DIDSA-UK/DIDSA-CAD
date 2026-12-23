"""What is shared between writing the profiles and reading the finished file: our marks, and telling a printer's stored macro from G-code."""

import re

# Comments put around the printer maker's own code, so that the file check can tell it from Orca's moves.
START_MARK, BODY_MARK, MAKER_MARK, END_MARK = ";DIDSA_START", ";DIDSA_BODY", ";DIDSA_MAKER", ";DIDSA_END"

CODE = re.compile(r"([GMTgmt])\s*(\d+)(?:\.(\d+))?(?![\d_])")
_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]{2,}")
# Klipper's own commands that change nothing we check, that level the bed as G29 does, or whose temperatures are in the line.
_HARMLESS = re.compile(
    r"SET_VELOCITY_LIMIT|SET_PRESSURE_ADVANCE|SET_PRINT_STATS_INFO|SET_FAN_SPEED|SET_LED|SET_PIN|SET_RETRACTION|SET_INPUT_SHAPER|SET_DISPLAY_TEXT|"
    r"SET_HEATER_TEMPERATURE|TURN_OFF_HEATERS|EXCLUDE_OBJECT\w*|SAVE_GCODE_STATE|CLEAR_PAUSE|RESPOND|SET_IDLE_TIMEOUT|SAVE_VARIABLE|SET_GCODE_VARIABLE|BED_MESH_\w+|Z_TILT_ADJUST|QUAD_GANTRY_LEVEL",
    re.I,
)


def macro_in(line: str) -> str | None:
    """The macro a line of G-code calls, whose steps are in the printer and not in the file. The line has no comment."""
    line = line.strip()
    code = CODE.match(line)
    if code:
        return "M98" if code[1] in "Mm" and int(code[2]) == 98 else None  # RepRapFirmware's way to run one
    name = _NAME.match(line)
    return name[0] if name and not _HARMLESS.fullmatch(name[0]) else None
