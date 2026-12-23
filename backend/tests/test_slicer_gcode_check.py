"""`app.slicer.gcode_check`: what it stops, and what it only marks as unseen."""

import pytest

from app.slicer import gcode_check
from app.slicer.profiles import start_code_is_plain
from app.slicer.words import BODY_MARK, END_MARK, MAKER_MARK, START_MARK

SQUARE = [[0, 0], [220, 0], [220, 220], [0, 220]]
MIDDLE = [[-100, -100], [100, -100], [100, 100], [-100, 100]]
START = "G28\nM140 S60\nM104 S200\nM190 S60\nM109 S200\nG90\nM83"
END = "M104 S0\nM140 S0"


# What Orca writes before the start code.
FIRST = "; HEADER\nM73 P0 R12\nM201 X500 Y500 Z100 E5000\nM203 X500 Y500 Z10 E50\nM204 P500 R500 T500"


def check(body: str, start: str = START, end: str = END, outline=SQUARE, **options):
    text = f"{FIRST}\n{START_MARK}\n{start}\n{BODY_MARK}\n{body}\n{END_MARK}\n{end}\n"
    return gcode_check.check(text.splitlines(True), outline, 250, 260, 100, **options)


GOOD = "G1 X50 Y50 Z0.2 F3000\nG1 X60 Y50 E1"


def test_a_good_file_passes():
    assert check(GOOD).verdict == "passed"


@pytest.mark.parametrize(
    "body, start, end, what",
    [
        (GOOD, START.replace("M104 S200", "M104 S400"), END, "sets the nozzle to 400 C"),
        (GOOD, START.replace("M109 S200", "M109 R400"), END, "sets the nozzle to 400 C"),
        (GOOD + "\nM104 T1 S300", START, END, "sets the nozzle to 300 C"),
        (GOOD, START.replace("M190 S60", "M190 S130"), END, "sets the bed to 130 C"),
        (GOOD, START.replace("M109 S200\n", ""), END, "prints before the nozzle and bed"),
        (GOOD, START.replace("M190 S60\n", ""), END, "prints before the nozzle and bed"),
        (GOOD, START.replace("G28\n", ""), END, "moves before homing"),
        (GOOD, START.replace("G28", "G28 X Y"), END, "moves before homing"),
        (GOOD, START.replace("M109 S200", "M109 S150\nM104 S200"), END, "prints before the nozzle and bed"),  # waited, but not for long enough
        (GOOD, "M190 S0\n" + START.replace("M190 S60\n", ""), END, "prints before the nozzle and bed"),
        ("G1 X50 Y50 Z0.2 F3000", START, END, "prints nothing"),
        (GOOD, START, "M140 S0", "ends with a heater on"),
        (GOOD, START, "M104 S0", "ends with a heater on"),
        (GOOD + "\nG1 X221", START, END, "leaves the plate"),
        (GOOD + "\nG1 Y-1", START, END, "leaves the plate"),
        (GOOD + "\nG1 Z251", START, END, "leaves the plate"),
        (GOOD + "\nG1 Z-0.5", START, END, "leaves the plate"),
        (GOOD + "\nG91\nG1 X100\nG1 X100", START, END, "leaves the plate"),
        (GOOD + "\nG92 X0", START, END, "changes where the printer thinks it is"),
        (GOOD + "\nM104 S0\nG1 X70 E1", START, END, "heater off"),
        (GOOD + "\nG18\n", START, END, "not level"),
    ],
)
def test_what_is_stopped(body, start, end, what):
    report = check(body, start, end)
    assert report.verdict == "failed"
    assert any(what in p for p in report.problems), report.problems
    assert gcode_check.explain(report.problems).endswith(".")


def test_an_arc_is_followed_all_the_way():
    # From (10, 90) to (10, 110) round (10, 100), radius 10: one way round stays on the plate at X20, the other reaches X0.
    start = "G1 X10 Y90 Z0.2 F3000\n"
    assert check(start + "G3 X10 Y110 I0 J10 E1").verdict == "passed"
    assert check(start + "G2 X10 Y110 I0 J10 E1").verdict == "passed"
    # The same with the ends at X5: round the left it bulges to X-5.
    start = "G1 X5 Y90 Z0.2 F3000\n"
    assert check(start + "G3 X5 Y110 I0 J10 E1").verdict == "passed"
    assert "leaves the plate" in check(start + "G2 X5 Y110 I0 J10 E1").problems
    assert "leaves the plate" in check(start + "G2 X5 Y110 R10 E1").problems
    assert check(start + "G3 X5 Y110 R10 E1").verdict == "passed"
    # A whole circle, and an arc that says nothing about its centre.
    assert "leaves the plate" in check(start + "G2 X5 Y90 I0 J10 E1").problems
    assert "has an arc without a centre" in check(start + "G2 X5 Y110 E1").problems


def test_a_plate_with_its_zero_in_the_middle_and_a_round_one():
    assert check("G1 X-90 Y-90 Z0.2\nG1 X90 E1", outline=MIDDLE).verdict == "passed"
    assert "leaves the plate" in check("G1 X-101 Y0 Z0.2\nG1 X90 E1", outline=MIDDLE).problems
    diamond = [[0, -100], [100, 0], [0, 100], [-100, 0]]
    assert check("G1 X50 Y50 Z0.2\nG1 X0 E1", outline=diamond).verdict == "passed"
    assert "leaves the plate" in check("G1 X60 Y60 Z0.2\nG1 X0 E1", outline=diamond).problems


def test_g90_sets_the_extruder_on_marlin_but_not_on_klipper():
    # M83 then G90. Marlin reads E1 then E1 as "stay at 1"; Klipper pushes 1 mm twice.
    body = "M83\nG90\nG92 E0\nG1 X50 Y50 Z0.2 E1\nM104 S0\nG1 X60 E1"
    assert not any("heater off" in p for p in check(body).problems)
    assert any("heater off" in p for p in check(body, klipper_like=True).problems)


def test_steps_kept_in_the_printer_are_partial_not_a_failure():
    report = check(GOOD, "PRINT_START BED=60 EXTRUDER=200\nM83", "PRINT_END", macros_expected=True)
    assert report.verdict == "partial" and not report.problems
    # What is in the file is still checked.
    assert any("400" in p for p in check(GOOD, "PRINT_START BED=60 EXTRUDER=400", "PRINT_END", macros_expected=True).problems)
    assert any("150" in p for p in check(GOOD, "PRINT_START BED_TEMP=150", "PRINT_END", macros_expected=True).problems)
    assert any("300" in p for p in check(GOOD, "SET_HEATER_TEMPERATURE HEATER=extruder TARGET=300", "PRINT_END", macros_expected=True).problems)
    assert "leaves the plate" in check(GOOD + "\nG1 X300", "PRINT_START", "PRINT_END", macros_expected=True).problems
    # A macro somewhere in the start does not excuse heaters left on by a plain end.
    assert "ends with a heater on" in check(GOOD, START + "\nBED_MESH", "M84").problems


def test_the_makers_own_moves_beside_the_plate_are_partial():
    assert check(GOOD, START + "\nG1 X-30 F3000").verdict == "partial"
    assert check(GOOD + "\nG1 Z249", end="G91\nG1 Z10\nG90\n" + END).verdict == "partial"


def test_other_ways_to_write_the_same():
    assert check("G1X50Y50Z.2F3000 ; X999\nG1X60E.5\n;G1 X999").verdict == "passed"
    assert check("G20\nG1 X2 Y2 Z0.01\nG1 X3 E1").verdict == "passed"  # inches
    assert "leaves the plate" in check("G20\nG1 X20 Y2 Z0.01 E1").problems
    assert check(GOOD, "G28\nG10 P0 S200\nM140 S60\nM116\nM83", "G10 P0 S0\nM140 S0").verdict == "passed"  # RepRapFirmware
    assert check(GOOD, end="TURN_OFF_HEATERS").verdict == "passed"


def test_klippers_way_to_turn_everything_off_is_off():
    off = START + "\nTURN_OFF_HEATERS"
    assert "prints with the nozzle's heater off" in check(GOOD, off).problems
    assert "prints with the nozzle's heater off" in check("TURN_OFF_HEATERS\n" + GOOD).problems
    assert check(GOOD, off + "\nM109 S200\nM190 S60").verdict == "passed"  # and on again


def test_a_macro_anywhere_is_said():
    for body in (GOOD + "\nTIMELAPSE_TAKE_FRAME", GOOD + "\n;DIDSA_MAKER\nTIMELAPSE_TAKE_FRAME\n;DIDSA_BODY"):
        report = check(body)
        assert (report.verdict, report.problems) == ("partial", {})
    # It excuses nothing: heat and homing are still the file's own to give.
    assert "ends with a heater on" in check(GOOD + "\nTIMELAPSE_TAKE_FRAME", end="M84").problems
    assert check(GOOD + "\nSET_PRESSURE_ADVANCE ADVANCE=0.02").verdict == "passed"


def test_it_can_be_stopped():
    class Stop(Exception):
        pass

    def tick():
        raise Stop

    with pytest.raises(Stop):
        gcode_check.check(["G1 X1\n"] * 30000, SQUARE, 250, 260, 100, tick=tick)


def test_what_is_waited_for():
    assert check(GOOD, START.replace("G28", "G28 X Y\nG28 Z")).verdict == "passed"
    assert check(GOOD, START.replace("M140 S60\n", "").replace("M190 S60\n", ""), "M104 S0").verdict == "passed"  # no heated bed
    assert check(GOOD + "\nM104 S230\nG1 X70 E1").verdict == "passed"  # hotter from the second layer on, as Orca does it


def test_a_macro_in_the_start_is_partial_even_beside_plain_code():
    assert check(GOOD, START + "\nSTART_PRINT").verdict == "partial"
    assert check(GOOD, end=END + "\nEND_PRINT").verdict == "partial"
    # Turned off, then left to the macro (Creality's Ender-3 V3, and Troodon on RepRapFirmware).
    for macro in ("START_PRINT EXTRUDER_TEMP=220 BED_TEMP=55", 'M98 P"start_print.g" A55 C220'):
        assert check(GOOD, f"M140 S0\nM104 S0\n{macro}\nM83", macros_expected=True).verdict == "partial"
    assert check(GOOD, START + "\nSET_VELOCITY_LIMIT ACCEL=500\nset_pressure_advance ADVANCE=0.02").verdict == "passed"


def test_areas_kept_clear():
    corner = [[0, 0], [18, 0], [18, 28], [0, 28]]
    ring = [[0, 0], [220, 0], [220, 220], [0, 220], [0, 0], [2, 2], [2, 218], [218, 218], [218, 2], [2, 2]]

    def body(*points):
        x, y = points[0]
        return "\n".join([f"G1 X{x} Y{y} Z0.2", *(f"G1 X{x} Y{y} E1" for x, y in points[1:])])

    what = "prints on an area kept clear"
    assert check(body((30, 10), (30, 40), (18, 40), (18, 5)), excluded=[corner]).verdict == "passed"  # along its edge
    assert what in check(body((30, 10), (10, 10)), excluded=[corner]).problems
    report = check(body((30, 5), (5, 30)), excluded=[corner])  # only cuts across: neither end is inside
    assert what in report.problems and "keeps clear" in gcode_check.explain(report.problems)
    assert check("G1 X30 Y10 Z0.2\nG1 X10 Y10\nG1 X10 Y40\nG1 X20 Y40 E1", excluded=[corner]).verdict == "passed"  # crossing without printing
    assert check(f"{MAKER_MARK}\nG1 X30 Y10 Z0.2\nG1 X10 Y10 E1\n{BODY_MARK}\n{GOOD}", excluded=[corner]).verdict == "passed"
    assert what in check("G1 X25 Y5 Z0.2\nG2 X25 Y25 I0 J10 E1", excluded=[corner]).problems  # an arc that bulges into it
    assert check(body((3, 3), (217, 3), (217, 217), (3, 217)), excluded=[ring]).verdict == "passed"
    assert what in check(body((3, 3), (217, 3), (219, 217)), excluded=[ring]).problems


def test_klippers_own_heater_command_is_followed():
    off = "SET_HEATER_TEMPERATURE HEATER=extruder TARGET=0"
    assert "prints with the nozzle's heater off" in check(GOOD, f"{START}\n{off}").problems
    assert "ends with a heater on" in check(GOOD, end=END + "\nSET_HEATER_TEMPERATURE HEATER=heater_bed TARGET=60").problems
    assert check(GOOD, end=f"{off}\nSET_HEATER_TEMPERATURE HEATER=heater_bed").verdict == "passed"


def test_a_file_that_never_heats_is_refused_unless_a_macro_may():
    what, start = "prints before the nozzle and bed were waited for", "G28\nG90\nM83"
    assert what in check(GOOD, start, macros_expected=True).problems
    assert check(GOOD, f"{start}\nM104 S200", macros_expected=True).verdict == "partial"
    assert check(GOOD, f"G9111 bedTemp=60 extruderTemp=200\n{start}", macros_expected=True).verdict == "partial"
    assert any("400" in p for p in check(GOOD, f"G9111 bedTemp=60 extruderTemp=400\n{start}", macros_expected=True).problems)


@pytest.mark.parametrize(
    ("more", "plain"),
    [
        (";{if x}START_PRINT{endif}\n; {if bed} Heat the bed", True),
        ("G0 E{if ramming[1]}10{else}30{endif} X140 Z0.2", True),
        ('M117 {if type[0] == "PLA"}Heating{endif}', True),
        ("{if x}G29{else}\nG92 E0{endif}", True),
        ("{if x}G29{else}START_PRINT{endif}", False),
        ("{if x}{if y}START_PRINT{endif}{endif}", False),
        ("PRINT_START BED=[bed]", False),
        ('M98 P"start.g"', False),
    ],
)
def test_which_start_code_is_plain(more, plain):
    assert start_code_is_plain(f"G28\nM109 S[nozzle]\n{more}") is plain
    assert not start_code_is_plain(f"G28\n;M109 S[nozzle]\n{more}")
