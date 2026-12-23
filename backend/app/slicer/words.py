"""What is shared between writing the profiles and reading the finished file: our marks, and telling a printer's stored macro from G-code."""

import re

# Comments put around the printer maker's own code, so that the file check can tell it from Orca's moves.
START_MARK, BODY_MARK, MAKER_MARK, END_MARK = ";DIDSA_START", ";DIDSA_BODY", ";DIDSA_MAKER", ";DIDSA_END"

CODE = re.compile(r"([GMTgmt])\s*(\d+)(?:\.(\d+))?(?![\d_])")
_CONDITION = re.compile(r"\{\s*(if|elsif|else|endif)\b[^{}]*\}")
_VALUE = re.compile(r"\{[^{}]*\}|\[[^\[\]]*\]")
_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]{2,}")
# G-code that runs steps of the printer's own: RepRapFirmware's way to call a macro, and Anycubic's whole start.
_RUNS_A_MACRO = ("M98", "G9111")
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
        code = f"{code[1].upper()}{int(code[2])}"
        return code if code in _RUNS_A_MACRO else None
    name = _NAME.match(line)
    return name[0] if name and not _HARMLESS.fullmatch(name[0]) else None


def lines_of(template: str) -> list[str]:
    """The lines of G-code that one of Orca's templates can give: no comments, a line for each way a condition can go, 0 for every value."""
    text = "\n".join(line.split(";", 1)[0] for line in template.splitlines())
    out, at, whole = "", 0, []  # `whole`: for each open condition, whether it chooses between lines or only between parts of one
    for found in _CONDITION.finditer(text):
        out += text[at : found.start()]
        at = found.end()
        if found[1] == "if":
            whole.append(not out.rpartition("\n")[2].strip())
        out += "\n" if not whole or whole[-1] else " "
        if found[1] == "endif" and whole:
            whole.pop()
    return _VALUE.sub("0", out + text[at:]).splitlines()
