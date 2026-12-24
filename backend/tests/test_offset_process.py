"""The 2D offset's helper process: a crash of the kernel there must not reach the server."""

from __future__ import annotations

import pytest

from app.document import offset_process
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakePolygon
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps
from OCC.Core.gp import gp_Pnt

SQUARE = [(0, 0), (10, 0), (10, 10), (0, 10), (0, 0)]


def _wire(points):
    polygon = BRepBuilderAPI_MakePolygon()
    for x, y in points:
        polygon.Add(gp_Pnt(x, y, 0))
    return polygon.Wire()


def _length(wire) -> float:
    props = GProp_GProps()
    brepgprop.LinearProperties(wire, props)
    return props.Mass()


def test_an_offset_comes_back_from_the_helper():
    (outside,) = offset_process.offset_wires(_wire(SQUARE), 1.0, False)
    assert _length(outside) in (pytest.approx(48.0, abs=1e-9), pytest.approx(32.0, abs=1e-9))


def test_a_collapsed_offset_is_no_wire():
    sizes = [len(offset_process.offset_wires(_wire(SQUARE), distance, False)) for distance in (6.0, -6.0)]
    assert sorted(sizes) == [0, 1]


def test_a_crash_of_the_kernel_is_reported_and_the_next_offset_works():
    crashing = _wire([(-5, -10), (-25, -25), (25, 10), (-25, -20), (10, 20)])
    outcomes = []
    for distance in (1.0, -1.0):
        try:
            outcomes.append(len(offset_process.offset_wires(crashing, distance, True)))
        except offset_process.OffsetCrashed:
            outcomes.append("crashed")
    assert "crashed" in outcomes  # if this fails after an OCCT update, the crash may be fixed there
    assert len(offset_process.offset_wires(_wire(SQUARE), 1.0, False)) == 1


def test_a_helper_that_was_stopped_is_started_again():
    offset_process.offset_wires(_wire(SQUARE), 1.0, False)
    process, _ = offset_process._helper
    process.kill()
    process.join()
    assert len(offset_process.offset_wires(_wire(SQUARE), 1.0, False)) == 1


def test_a_helper_that_hangs_is_given_up(monkeypatch):
    monkeypatch.setattr(offset_process, "_TIMEOUT_SECONDS", 0.0)
    with pytest.raises(offset_process.OffsetCrashed):
        offset_process.offset_wires(_wire(SQUARE), 1.0, False)
    monkeypatch.undo()
    assert len(offset_process.offset_wires(_wire(SQUARE), 1.0, False)) == 1
