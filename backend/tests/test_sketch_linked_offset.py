"""Bug report 2026-12-16, W1a: the linked offset (`docs/bug-report-2026-12-16-plan.md`, section W1).

The Offset tool's result stays tied to its source by ONE signed distance (`SketchOffsetGroup` on `Sketch.offset_groups`): the solver adds the
group's equations at solve time (`app.sketch.solver.OffsetGroupSolverForm`), the distance is one dimension (`PATCH .../offset-groups/{id}`),
and the group dissolves into plain geometry on a trim / split / extend / delete of a member or a source, on deleting its dimension, or on
the explicit Dissolve offset (`DELETE .../offset-groups/{id}`).

Four shapes, as the plan asks: a 4-line closed chain, an open L chain (free ends), a Slot (two Lines and two Arcs meeting tangentially) and
a Circle. Every sketch is built with the model, put in the store and then driven through the HTTP routes the clients use.
"""

import copy
import math
import uuid

import pytest
from fastapi.testclient import TestClient

from app.document.native_format import sketch_from_dict, sketch_to_dict
from app.main import app
from app.sketch.models import Arc, Circle, Line, Plane, Sketch, SketchOffsetGroup
from app.sketch.solver import solve_sketch
from app.sketch.store import add_sketch, delete_sketch, get_sketch_or_404
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})

TOL = 1e-6


# --- Building the four shapes -----------------------------------------------------------------------------------------------------------


def _rectangle_chain(sketch: Sketch) -> list[str]:
    """A 4-line closed chain drawn counter-clockwise, so a negative offset (to the right of each Line) is outward."""
    corners = [sketch.add_point(x, y) for x, y in [(0.0, 0.0), (40.0, 0.0), (40.0, 20.0), (0.0, 20.0)]]
    return [sketch.add_line(corners[i].id, corners[(i + 1) % 4].id).id for i in range(4)]


def _l_chain(sketch: Sketch) -> list[str]:
    """An open L: (0,0) -> (30,0) -> (30,20). Two free ends."""
    a, b, c = sketch.add_point(0.0, 0.0), sketch.add_point(30.0, 0.0), sketch.add_point(30.0, 20.0)
    return [sketch.add_line(a.id, b.id).id, sketch.add_line(b.id, c.id).id]


def _slot(sketch: Sketch) -> list[str]:
    """A Slot (centres (0,0) and (30,0), radius 5): two Lines and two Arcs, every corner tangent. The offset takes its four curves."""
    c1, c2 = sketch.add_point(0.0, 0.0), sketch.add_point(30.0, 0.0)
    slot = sketch.add_slot(c1.id, c2.id, 5.0)
    return [slot.line1_id, slot.arc1_id, slot.line2_id, slot.arc2_id]


def _circle(sketch: Sketch) -> list[str]:
    centre, rim = sketch.add_point(5.0, 5.0), sketch.add_point(13.0, 5.0)
    return [sketch.add_circle(centre.id, rim.id).id]


# name -> (builder, offset distance, the DOF of the sources alone, the DOF the linked offset adds)
SHAPES = {
    "closed_chain": (_rectangle_chain, -3.0, 8, 0),
    "open_l_chain": (_l_chain, 2.0, 6, 0),
    "slot": (_slot, -2.0, 5, 0),  # outward: the Slot's Lines run so that the right side is outside
    # A Circle's radius Point may turn about the centre (a lone Circle has 4 DOF): the offset Circle's own radius Point keeps that one.
    "circle": (_circle, 3.0, 4, 1),
}


def _new_sketch(shape: str) -> tuple[Sketch, list[str]]:
    sketch = Sketch(id=str(uuid.uuid4()), plane=Plane.XY)
    source_ids = SHAPES[shape][0](sketch)
    assert solve_sketch(sketch).converged
    add_sketch(sketch)
    return sketch, source_ids


def _offset(sketch: Sketch, source_ids: list[str], distance: float, *, linked: bool | None = True) -> dict:
    """The route the client calls for this selection: the chain route for Lines / Arcs, the Circle route for a Circle."""
    body: dict = {"distance": distance}
    if linked is not None:
        body["linked"] = linked
    if isinstance(sketch.entities[source_ids[0]], Circle):
        response = client.post(f"/sketch/sketches/{sketch.id}/circles/{source_ids[0]}/offset", json=body)
    else:
        response = client.post(f"/sketch/sketches/{sketch.id}/offset-chain", json={**body, "entity_ids": source_ids})
    assert response.status_code == 201, response.text
    return response.json()


def _solve(sketch: Sketch, **body) -> dict:
    response = client.post(f"/sketch/sketches/{sketch.id}/solve", json=body)
    assert response.status_code == 200, response.text
    return response.json()


@pytest.fixture
def linked(request):
    """(sketch, source ids, group) for the shape named by the test's parameter, offset and linked, already solved."""
    sketch, source_ids = _new_sketch(request.param)
    body = _offset(sketch, source_ids, SHAPES[request.param][1])
    group = sketch.offset_groups[body["offset_group"]["id"]]
    assert _solve(sketch)["converged"]
    yield sketch, source_ids, group
    delete_sketch(sketch.id)


ALL_SHAPES = pytest.mark.parametrize("linked", list(SHAPES), indirect=True)


# --- Checking that the offset holds ---------------------------------------------------------------------------------------------------


def _xy(sketch: Sketch, point_id: str) -> tuple[float, float]:
    point = sketch.points[point_id]
    return point.x, point.y


def _left_distance(sketch: Sketch, point_id: str, line: Line) -> float:
    """Signed distance of a Point from a Line, positive on the left of start -> end (the Offset tool's sign)."""
    (sx, sy), (ex, ey), (px, py) = _xy(sketch, line.start_point_id), _xy(sketch, line.end_point_id), _xy(sketch, point_id)
    length = math.hypot(ex - sx, ey - sy)
    return ((ex - sx) * (py - sy) - (ey - sy) * (px - sx)) / length


def _assert_offset_holds(sketch: Sketch, group: SketchOffsetGroup, distance: float | None = None) -> None:
    """Every member is its source offset by `side * distance`: a Line's both ends at that distance (so parallel), a free end at the foot of the
    source end; an Arc / Circle about the source's centre at the source radius plus that amount, a free Arc end on the source end's ray."""
    distance = group.distance if distance is None else distance
    corners = sketch.offset_group_corners(group)
    for index, (source_id, offset_id) in enumerate(zip(group.source_entity_ids, group.offset_entity_ids)):
        source, offset = sketch.entities[source_id], sketch.entities[offset_id]
        signed = group.side[index] * distance
        if isinstance(offset, Line):
            for end_id, source_end_id in ((offset.start_point_id, source.start_point_id), (offset.end_point_id, source.end_point_id)):
                assert _left_distance(sketch, end_id, source) == pytest.approx(signed, abs=TOL)
                if len(corners[end_id]) == 1:  # a free end: at the foot of the source end
                    (sx, sy), (px, py) = _xy(sketch, source_end_id), _xy(sketch, end_id)
                    assert math.hypot(px - sx, py - sy) == pytest.approx(abs(signed), abs=TOL)
        else:
            assert offset.center_point_id == source.center_point_id
            assert offset.radius(sketch.points) == pytest.approx(source.radius(sketch.points) + signed, abs=TOL)
            if isinstance(offset, Arc):
                cx, cy = _xy(sketch, source.center_point_id)
                end_radius = math.hypot(*(a - b for a, b in zip(_xy(sketch, offset.end_point_id), (cx, cy))))
                assert end_radius == pytest.approx(source.radius(sketch.points) + signed, abs=TOL)
                for end_id, source_end_id in ((offset.start_point_id, source.start_point_id), (offset.end_point_id, source.end_point_id)):
                    if len(corners[end_id]) == 1 or end_id in group.tangent_point_ids:
                        (sx, sy), (px, py) = _xy(sketch, source_end_id), _xy(sketch, end_id)
                        cross = (sx - cx) * (py - cy) - (sy - cy) * (px - cx)
                        assert cross == pytest.approx(0.0, abs=1e-5), "the end sits on the ray from the centre through the source end"


def _member_point_ids(sketch: Sketch, group: SketchOffsetGroup) -> set[str]:
    ids: set[str] = set()
    for offset_id in group.offset_entity_ids:
        entity = sketch.entities[offset_id]
        if isinstance(entity, Circle):
            ids.add(entity.radius_point_id)
        else:
            ids.update((entity.start_point_id, entity.end_point_id))
    return ids


def _source_point_ids(sketch: Sketch, group: SketchOffsetGroup) -> set[str]:
    return set(sketch.offset_group_source_point_ids(group))


# --- 1. DOF before and after ----------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("shape", list(SHAPES))
def test_dof_frozen_copy_versus_linked(shape):
    """The frozen copy (`linked: false`, today's Offset) leaves every new Point free; the linked offset leaves only what its sources leave
    (plus a Circle's own radius Point turning), and the distance is one dimension: the count is exact and the solve converges at code 0."""
    _, distance, source_dof, linked_extra = SHAPES[shape]

    sketch, source_ids = _new_sketch(shape)
    assert solve_sketch(sketch).dof == source_dof
    body = _offset(sketch, source_ids, distance, linked=False)
    assert body["offset_group"] is None
    frozen = _solve(sketch)
    assert frozen["converged"] and not sketch.offset_groups
    delete_sketch(sketch.id)

    sketch, source_ids = _new_sketch(shape)
    body = _offset(sketch, source_ids, distance)  # linked is the default
    assert body["offset_group"]["distance"] == distance
    result = _solve(sketch)
    assert result["converged"] and result["result_code"] == 0
    assert result["dof_is_lower_bound"] is False
    assert result["dof"] == source_dof + linked_extra
    assert frozen["dof"] > result["dof"]
    delete_sketch(sketch.id)


@ALL_SHAPES
def test_the_group_is_one_numbered_dimension_in_the_state_response(linked):
    sketch, _, group = linked
    state = client.post(f"/sketch/sketches/{sketch.id}/solve-and-refresh").json()
    [listed] = state["offset_groups"]
    assert listed["id"] == group.id
    assert listed["number"] is not None
    assert sketch.name_of(group.id) == f"D{listed['number']}"
    assert listed["offset_entity_ids"] == group.offset_entity_ids
    assert client.get(f"/sketch/sketches/{sketch.id}/offset-groups").json() == state["offset_groups"]
    _assert_offset_holds(sketch, group)


def test_omitting_linked_links_and_a_single_line_or_arc_route_links_too():
    sketch = Sketch(id=str(uuid.uuid4()), plane=Plane.XY)
    line_id = _l_chain(sketch)[0]
    centre, start = sketch.add_point(0.0, 50.0), sketch.add_point(10.0, 50.0)
    arc = sketch.add_arc(centre.id, start.id, end_angle=math.pi / 2)
    add_sketch(sketch)
    try:
        line_body = client.post(f"/sketch/sketches/{sketch.id}/lines/{line_id}/offset", json={"distance": 4.0}).json()
        arc_body = client.post(f"/sketch/sketches/{sketch.id}/arcs/{arc.id}/offset", json={"distance": -2.0}).json()
        chain_body = client.post(f"/sketch/sketches/{sketch.id}/offset-chain", json={"entity_ids": [line_id], "distance": 1.0}).json()
        assert line_body["offset_group"]["offset_entity_ids"] == [line_body["line"]["id"]]
        assert arc_body["offset_group"]["offset_entity_ids"] == [arc_body["arc"]["id"]]
        assert chain_body["offset_group"] is not None
        assert len(sketch.offset_groups) == 3
        result = _solve(sketch)
        assert result["converged"] and result["result_code"] == 0
        for group in sketch.offset_groups.values():
            _assert_offset_holds(sketch, group)
    finally:
        delete_sketch(sketch.id)


# --- 2. Changing the distance moves every member ---------------------------------------------------------------------------------------


@ALL_SHAPES
@pytest.mark.parametrize("factor", [2.5, -1.0, 0.4])
def test_changing_the_distance_moves_every_member_and_not_the_source(linked, factor):
    """A larger distance, a sign flip (the other side of the source) and a smaller one. The sources stay where they are."""
    sketch, _, group = linked
    sources_before = {point_id: _xy(sketch, point_id) for point_id in _source_point_ids(sketch, group)}
    members_before = {point_id: _xy(sketch, point_id) for point_id in _member_point_ids(sketch, group)}
    new_distance = group.distance * factor

    response = client.patch(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}", json={"distance": new_distance})

    assert response.status_code == 200, response.text
    assert response.json()["converged"]
    assert group.distance == new_distance
    _assert_offset_holds(sketch, group, new_distance)
    for point_id, before in sources_before.items():
        assert _xy(sketch, point_id) == pytest.approx(before, abs=TOL)
    for point_id, before in members_before.items():
        assert math.hypot(*(a - b for a, b in zip(_xy(sketch, point_id), before))) > 0.1, "every member moved"


@ALL_SHAPES
def test_a_distance_of_zero_or_one_that_collapses_a_radius_is_refused(linked):
    sketch, _, group = linked
    first = group.distance
    assert client.patch(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}", json={"distance": 0.0}).status_code == 400
    curved = [i for i, entity_id in enumerate(group.source_entity_ids) if isinstance(sketch.entities[entity_id], (Arc, Circle))]
    if curved:
        index = curved[0]
        radius = sketch.entities[group.source_entity_ids[index]].radius(sketch.points)
        collapsing = -group.side[index] * (radius + 1.0)
        assert client.patch(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}", json={"distance": collapsing}).status_code == 400
    assert group.distance == first


def test_patch_and_delete_of_an_unknown_group_are_404():
    sketch, _ = _new_sketch("open_l_chain")
    try:
        assert client.patch(f"/sketch/sketches/{sketch.id}/offset-groups/nope", json={"distance": 1.0}).status_code == 404
        assert client.delete(f"/sketch/sketches/{sketch.id}/offset-groups/nope").status_code == 404
    finally:
        delete_sketch(sketch.id)


# --- 3. Moving the source: the offset follows ------------------------------------------------------------------------------------------


# shape -> how to move its source: a function of (sketch, source ids) returning the drag's point updates
def _drag_rectangle_corner(sketch, source_ids):
    corner = sketch.entities[source_ids[1]].end_point_id  # (40, 20)
    x, y = _xy(sketch, corner)
    return [{"id": corner, "x": x + 6.0, "y": y + 4.0}]


def _drag_l_end(sketch, source_ids):
    end = sketch.entities[source_ids[1]].end_point_id  # (30, 20)
    x, y = _xy(sketch, end)
    return [{"id": end, "x": x - 8.0, "y": y + 5.0}]


def _drag_slot_centre(sketch, source_ids):
    arc2 = sketch.entities[source_ids[3]]
    x, y = _xy(sketch, arc2.center_point_id)  # (30, 0)
    return [{"id": arc2.center_point_id, "x": x + 4.0, "y": y + 3.0}]


def _drag_circle_rim(sketch, source_ids):
    circle = sketch.entities[source_ids[0]]
    x, y = _xy(sketch, circle.radius_point_id)
    return [{"id": circle.radius_point_id, "x": x + 2.0, "y": y + 1.0}]


DRAGS = {"closed_chain": _drag_rectangle_corner, "open_l_chain": _drag_l_end, "slot": _drag_slot_centre, "circle": _drag_circle_rim}


@pytest.mark.parametrize("shape", list(SHAPES))
@pytest.mark.parametrize("freedom", [True, False])
def test_moving_the_source_the_offset_follows(shape, freedom):
    """A drag of a source Point (the drop: the moved Point anchored, `point_updates`; and the throttled mid-drag solve, `freedom: false`)."""
    sketch, source_ids = _new_sketch(shape)
    try:
        group_id = _offset(sketch, source_ids, SHAPES[shape][1])["offset_group"]["id"]
        group = sketch.offset_groups[group_id]
        assert _solve(sketch)["converged"]
        members_before = {point_id: _xy(sketch, point_id) for point_id in _member_point_ids(sketch, group)}
        updates = DRAGS[shape](sketch, source_ids)

        result = _solve(sketch, point_updates=updates, anchor_point_ids=[u["id"] for u in updates], freedom=freedom)

        assert result["converged"]
        for update in updates:
            assert _xy(sketch, update["id"]) == pytest.approx((update["x"], update["y"]), abs=TOL)
        _assert_offset_holds(sketch, group)
        assert any(
            math.hypot(*(a - b for a, b in zip(_xy(sketch, point_id), before))) > 0.1 for point_id, before in members_before.items()
        ), "the offset moved with its source"
    finally:
        delete_sketch(sketch.id)


def test_a_slot_source_resized_by_its_radius_dimension_carries_the_offset():
    """The Slot's own radius dimension edited: the offset Lines and Arcs keep the group's distance from the new outline."""
    sketch, source_ids = _new_sketch("slot")
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, SHAPES["slot"][1])["offset_group"]["id"]]
        slot = next(entity for entity in sketch.entities.values() if entity.type == "slot")
        response = client.patch(f"/sketch/sketches/{sketch.id}/constraints/{slot.radius_constraint_id}", json={"value": 8.0})
        assert response.status_code == 200 and response.json()["converged"], response.text
        assert sketch.entities[source_ids[1]].radius(sketch.points) == pytest.approx(8.0, abs=TOL)
        _assert_offset_holds(sketch, group)
    finally:
        delete_sketch(sketch.id)


# --- 4. Every dissolve trigger leaves the geometry where it is, with no group ----------------------------------------------------------


def _snapshot(sketch: Sketch) -> tuple[dict, set[str]]:
    return {point_id: _xy(sketch, point_id) for point_id in sketch.points}, set(sketch.constraints)


def _assert_dissolved_in_place(
    sketch: Sketch, before: tuple[dict, set[str]], *, moved_ok: set[str] = frozenset(), edit_makes_constraints: bool = False
) -> None:
    """No group left; no constraint added (but those a trim makes for the entity it makes, `edit_makes_constraints`); every Point that is still
    there (but those the edit itself moved) is exactly where it was, and stays there through a solve (nothing ties the former members)."""
    positions, constraint_ids = before
    assert sketch.offset_groups == {}
    if not edit_makes_constraints:
        assert set(sketch.constraints) <= constraint_ids
    for point_id, xy in positions.items():
        if point_id in sketch.points and point_id not in moved_ok:
            assert _xy(sketch, point_id) == xy
    assert _solve(sketch)["converged"]
    for point_id, xy in positions.items():
        if point_id in sketch.points and point_id not in moved_ok:
            assert _xy(sketch, point_id) == pytest.approx(xy, abs=TOL)


def _delete_entity(sketch: Sketch, entity_id: str) -> None:
    kind = {"line": "lines", "arc": "arcs", "circle": "circles", "slot": "slots"}[sketch.entities[entity_id].type]
    response = client.delete(f"/sketch/sketches/{sketch.id}/{kind}/{entity_id}")
    assert response.status_code in (200, 204), response.text


@ALL_SHAPES
def test_deleting_a_member_dissolves(linked):
    sketch, _, group = linked
    before = _snapshot(sketch)
    _delete_entity(sketch, group.offset_entity_ids[-1])
    _assert_dissolved_in_place(sketch, before)
    assert all(entity_id in sketch.entities for entity_id in group.offset_entity_ids[:-1])


@ALL_SHAPES
def test_deleting_a_source_dissolves(linked):
    sketch, source_ids, group = linked
    before = _snapshot(sketch)
    _delete_entity(sketch, source_ids[0])
    _assert_dissolved_in_place(sketch, before)
    assert all(entity_id in sketch.entities for entity_id in group.offset_entity_ids)


def test_deleting_the_slot_shape_that_owns_the_sources_dissolves():
    sketch, source_ids = _new_sketch("slot")
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, SHAPES["slot"][1])["offset_group"]["id"]]
        assert _solve(sketch)["converged"]
        before = _snapshot(sketch)
        slot_id = next(entity_id for entity_id, entity in sketch.entities.items() if entity.type == "slot")
        _delete_entity(sketch, slot_id)
        _assert_dissolved_in_place(sketch, before)
        assert all(entity_id in sketch.entities for entity_id in group.offset_entity_ids)
    finally:
        delete_sketch(sketch.id)


@ALL_SHAPES
def test_deleting_the_group_dimension_or_dissolve_offset_dissolves(linked):
    sketch, _, group = linked
    before = _snapshot(sketch)
    response = client.delete(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}")
    assert response.status_code == 204
    _assert_dissolved_in_place(sketch, before)
    assert all(entity_id in sketch.entities for entity_id in group.offset_entity_ids)
    assert client.get(f"/sketch/sketches/{sketch.id}/offset-groups").json() == []


def _cutter(sketch: Sketch, x1, y1, x2, y2) -> Line:
    """A plain Line to trim against; added straight to the model, not part of any group."""
    return sketch.add_line(sketch.add_point(x1, y1).id, sketch.add_point(x2, y2).id)


@pytest.fixture
def l_offset():
    """The open L (0,0)-(30,0)-(30,20) offset by +2: members y = 2 from x = 0 to 28, and x = 28 from y = 2 to 20."""
    sketch, source_ids = _new_sketch("open_l_chain")
    group = sketch.offset_groups[_offset(sketch, source_ids, 2.0)["offset_group"]["id"]]
    assert _solve(sketch)["converged"]
    yield sketch, source_ids, group
    delete_sketch(sketch.id)


def test_extending_a_member_line_dissolves(l_offset):
    sketch, _, group = l_offset
    _cutter(sketch, -5.0, -10.0, -5.0, 10.0)
    member = sketch.entities[group.offset_entity_ids[0]]
    before = _snapshot(sketch)
    response = client.post(f"/sketch/sketches/{sketch.id}/lines/{member.id}/trim", json={"moved_point_id": member.start_point_id})
    assert response.status_code == 200, response.text
    assert _xy(sketch, member.start_point_id) == pytest.approx((-5.0, 2.0))
    _assert_dissolved_in_place(sketch, before, moved_ok={member.start_point_id})


def test_trimming_a_member_line_dissolves(l_offset):
    sketch, _, group = l_offset
    _cutter(sketch, 10.0, -10.0, 10.0, 10.0)
    member = sketch.entities[group.offset_entity_ids[0]]
    before = _snapshot(sketch)
    response = client.post(f"/sketch/sketches/{sketch.id}/lines/{member.id}/trim", json={"moved_point_id": member.start_point_id})
    assert response.status_code == 200, response.text
    assert _xy(sketch, member.start_point_id) == pytest.approx((10.0, 2.0))
    _assert_dissolved_in_place(sketch, before, moved_ok={member.start_point_id})


def test_trimming_a_source_line_dissolves(l_offset):
    sketch, source_ids, _ = l_offset
    _cutter(sketch, 10.0, -10.0, 10.0, 10.0)
    source = sketch.entities[source_ids[0]]
    before = _snapshot(sketch)
    response = client.post(f"/sketch/sketches/{sketch.id}/lines/{source.id}/trim", json={"moved_point_id": source.start_point_id})
    assert response.status_code == 200, response.text
    _assert_dissolved_in_place(sketch, before, moved_ok={source.start_point_id})


def test_splitting_a_member_line_dissolves(l_offset):
    sketch, _, group = l_offset
    _cutter(sketch, 8.0, -10.0, 8.0, 10.0)
    _cutter(sketch, 16.0, -10.0, 16.0, 10.0)
    member_id = group.offset_entity_ids[0]
    before = _snapshot(sketch)
    response = client.post(f"/sketch/sketches/{sketch.id}/lines/{member_id}/split-trim", json={"click_x": 12.0, "click_y": 2.0})
    assert response.status_code == 200, response.text
    _assert_dissolved_in_place(sketch, before)


def test_a_refused_trim_changes_nothing_and_keeps_the_link(l_offset):
    """Nothing to extend to (422): the edit did not happen, so the group is still there."""
    sketch, _, group = l_offset
    member = sketch.entities[group.offset_entity_ids[0]]
    response = client.post(f"/sketch/sketches/{sketch.id}/lines/{member.id}/trim", json={"moved_point_id": member.start_point_id})
    assert response.status_code == 422
    assert group.id in sketch.offset_groups


def test_trimming_a_member_circle_dissolves():
    sketch, source_ids = _new_sketch("circle")
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, 3.0)["offset_group"]["id"]]
        assert _solve(sketch)["converged"]
        _cutter(sketch, -20.0, 5.0, 30.0, 5.0)  # through the centre: crosses the offset Circle (radius 11) twice
        before = _snapshot(sketch)
        response = client.post(
            f"/sketch/sketches/{sketch.id}/circles/{group.offset_entity_ids[0]}/trim", json={"click_x": 5.0, "click_y": 16.0}
        )
        assert response.status_code == 200, response.text
        _assert_dissolved_in_place(sketch, before, edit_makes_constraints=True)  # the Circle became an Arc with its own radius ties
    finally:
        delete_sketch(sketch.id)


def test_trimming_a_member_arc_dissolves():
    """The Slot's offset: one offset Arc's end trimmed back to a Line that crosses it."""
    sketch, source_ids = _new_sketch("slot")
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, SHAPES["slot"][1])["offset_group"]["id"]]
        assert _solve(sketch)["converged"]
        arc = next(sketch.entities[i] for i in group.offset_entity_ids if isinstance(sketch.entities[i], Arc))
        cx, cy = _xy(sketch, arc.center_point_id)
        _cutter(sketch, cx - 20.0, cy + 2.0, cx + 20.0, cy + 2.0)
        before = _snapshot(sketch)
        end_id = max((arc.start_point_id, arc.end_point_id), key=lambda point_id: _xy(sketch, point_id)[1])  # the end above the cutter
        response = client.post(f"/sketch/sketches/{sketch.id}/arcs/{arc.id}/trim", json={"moved_point_id": end_id})
        assert response.status_code == 200, response.text
        moved = {end_id, response.json()["moved_point"]["id"]}
        _assert_dissolved_in_place(sketch, before, moved_ok=moved)
    finally:
        delete_sketch(sketch.id)


# --- 5. The native format and undo ----------------------------------------------------------------------------------------------------


@ALL_SHAPES
def test_native_round_trip_keeps_the_group(linked):
    sketch, _, group = linked
    data = sketch_to_dict(sketch)
    assert [g["id"] for g in data["offset_groups"]] == [group.id]

    restored = sketch_from_dict(copy.deepcopy(data))

    assert restored.offset_groups == sketch.offset_groups
    assert restored.number_of(group.id) == sketch.number_of(group.id)
    restored_group = restored.offset_groups[group.id]
    restored.set_offset_group_distance(group.id, group.distance * 2)
    result = solve_sketch(restored, anchor_point_ids=restored.offset_group_source_point_ids(restored_group))
    assert result.converged
    _assert_offset_holds(restored, restored_group)


@ALL_SHAPES
def test_undo_of_a_dissolve_puts_the_link_back(linked):
    """The clients' undo is a snapshot (`GET .../export` before, `PUT .../state` to undo); the snapshot carries the group."""
    sketch, _, group = linked
    snapshot = client.get(f"/sketch/sketches/{sketch.id}/export").json()
    assert client.delete(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}").status_code == 204
    assert sketch.offset_groups == {}

    assert client.put(f"/sketch/sketches/{sketch.id}/state", json=snapshot).status_code == 200

    assert list(sketch.offset_groups) == [group.id]
    response = client.patch(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}", json={"distance": group.distance * 1.5})
    assert response.json()["converged"]
    _assert_offset_holds(sketch, sketch.offset_groups[group.id])


def test_a_file_without_offset_groups_loads_with_none():
    """A file from before W1: no `offset_groups` key. And a sketch with no groups writes no key."""
    sketch, source_ids = _new_sketch("closed_chain")
    try:
        _offset(sketch, source_ids, -3.0, linked=False)
        data = sketch_to_dict(sketch)
        assert "offset_groups" not in data
        loaded = sketch_from_dict(data)
        assert loaded.offset_groups == {}
        assert solve_sketch(loaded).converged
    finally:
        delete_sketch(sketch.id)


def test_a_group_whose_entities_are_missing_from_the_file_is_dropped_on_load():
    sketch, source_ids = _new_sketch("open_l_chain")
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, SHAPES["open_l_chain"][1])["offset_group"]["id"]]
        data = sketch_to_dict(sketch)
        data["entities"] = [e for e in data["entities"] if e["id"] != group.offset_entity_ids[0]]
        assert sketch_from_dict(data).offset_groups == {}
    finally:
        delete_sketch(sketch.id)


# --- 6. More corners: the rules for where two members meet ----------------------------------------------------------------------------


def _rounded_rectangle(sketch: Sketch) -> list[str]:
    """40 x 20, corner radius 4, counter-clockwise: four Lines and four Arcs, every corner tangent."""
    w, h, r = 40.0, 20.0, 4.0
    p = [sketch.add_point(x, y) for x, y in [(r, 0), (w - r, 0), (w, r), (w, h - r), (w - r, h), (r, h), (0, h - r), (0, r)]]
    c = [sketch.add_point(x, y) for x, y in [(w - r, r), (w - r, h - r), (r, h - r), (r, r)]]
    ids = []
    for i in range(4):
        ids.append(sketch.add_line(p[2 * i].id, p[2 * i + 1].id).id)
        ids.append(sketch.add_arc(c[i].id, p[2 * i + 1].id, p[(2 * i + 2) % 8].id).id)
    return ids


def _line_into_arc_at_an_angle(sketch: Sketch) -> list[str]:
    """A Line that meets an Arc's end at 45 degrees: an ordinary (crossing) corner between a Line and an Arc."""
    centre, start = sketch.add_point(0.0, 0.0), sketch.add_point(10.0, 0.0)
    arc = sketch.add_arc(centre.id, start.id, end_angle=math.pi / 2)
    far = sketch.add_point(-10.0, -20.0)
    return [sketch.add_line(far.id, start.id).id, arc.id]


def _smooth_arcs(sketch: Sketch) -> list[str]:
    """Three Arcs, each tangent inside the one before (radii 10, 6, 4): smooth corners between two Arcs."""
    ca, cb, cc = sketch.add_point(0.0, 0.0), sketch.add_point(4.0, 0.0), sketch.add_point(4.0, 2.0)
    p0, m, p2, p3 = sketch.add_point(0.0, -10.0), sketch.add_point(10.0, 0.0), sketch.add_point(4.0, 6.0), sketch.add_point(0.0, 2.0)
    return [sketch.add_arc(ca.id, p0.id, m.id).id, sketch.add_arc(cb.id, m.id, p2.id).id, sketch.add_arc(cc.id, p2.id, p3.id).id]


def _four_centre_oval(sketch: Sketch) -> list[str]:
    """A closed loop of four Arcs only, every corner smooth: end Arcs radius 5 about (+-6, 0), side Arcs radius 15 about (0, -+8)."""
    cr, ct, cl, cb = (sketch.add_point(x, y) for x, y in [(6.0, 0.0), (0.0, -8.0), (-6.0, 0.0), (0.0, 8.0)])
    q1, q2, q3, q4 = (sketch.add_point(x, y) for x, y in [(9.0, -4.0), (9.0, 4.0), (-9.0, 4.0), (-9.0, -4.0)])
    return [sketch.add_arc(c.id, a.id, b.id).id for c, a, b in [(cr, q1, q2), (ct, q2, q3), (cl, q3, q4), (cb, q4, q1)]]


def _u_in_mixed_directions(sketch: Sketch) -> list[str]:
    """Bug report 2026-12-29: three connected Lines, the first drawn so that its left is inside and the other two so that it is outside."""
    br, tr, bl, tl = (sketch.add_point(x, y) for x, y in [(65.0, 0.0), (65.0, 70.0), (-65.0, 0.0), (-65.0, 70.0)])
    return [sketch.add_line(a.id, b.id).id for a, b in [(br, tr), (br, bl), (bl, tl)]]


def _tangent_through_a_coincident_constraint(sketch: Sketch) -> list[str]:
    """A Line into a tangent Arc whose ends are two Points held together by a Coincident constraint; the Line is drawn away from the corner."""
    centre, t1 = sketch.add_point(17.0, 7.0), sketch.add_point(20.0, 7.0)
    arc = sketch.add_arc(centre.id, t1.id, end_angle=math.pi / 2)
    line = sketch.add_line(sketch.add_point(20.0, 7.0).id, sketch.add_point(20.0, 0.0).id)
    sketch.add_coincident_constraint(t1.id, line.start_point_id)
    return [line.id, arc.id]


@pytest.mark.parametrize(
    "builder, distance, smooth_corners",
    [
        (_u_in_mixed_directions, 20.0, 0),
        (_u_in_mixed_directions, -20.0, 0),
        (_tangent_through_a_coincident_constraint, 1.0, 1),
        (_tangent_through_a_coincident_constraint, -1.0, 1),
        (_rounded_rectangle, 2.0, 8),
        (_rounded_rectangle, -2.0, 8),
        (_line_into_arc_at_an_angle, 1.5, 0),
        (_smooth_arcs, 1.0, 2),
        # Every Arc gives its radius up at one corner, so one states it again where the loop closes (an early version: result 5).
        (_four_centre_oval, 1.0, 4),
        (_four_centre_oval, -1.0, 4),
    ],
)
def test_corner_rules_solve_exactly_and_follow_the_distance(builder, distance, smooth_corners):
    """Smooth corners (a Line into a tangent Arc, two Arcs tangent inside each other) and a crossing corner (a Line into an Arc at an angle):
    every one solves at code 0 with the offset adding no freedom, and a distance edit keeps every member at the new distance."""
    sketch = Sketch(id=str(uuid.uuid4()), plane=Plane.XY)
    source_ids = builder(sketch)
    source_dof = solve_sketch(sketch).dof
    add_sketch(sketch)
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, distance)["offset_group"]["id"]]
        assert len(group.tangent_point_ids) == smooth_corners
        result = _solve(sketch)
        assert result["converged"] and result["result_code"] == 0 and result["dof"] == source_dof
        _assert_offset_holds(sketch, group)
        response = client.patch(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}", json={"distance": distance * 1.5})
        assert response.json()["converged"] and response.json()["result_code"] == 0
        _assert_offset_holds(sketch, group)
    finally:
        delete_sketch(sketch.id)


def test_two_arcs_touching_at_an_s_bend_are_an_ordinary_corner():
    """Tangent sources, but each Arc offset outward from its own centre moves the corner apart: the offsets cross there, so the corner is not
    smooth, and each Arc keeps its own radius (an early version made the second Arc follow the first and put it on the wrong side)."""
    sketch = Sketch(id=str(uuid.uuid4()), plane=Plane.XY)
    ca, cb = sketch.add_point(0.0, 0.0), sketch.add_point(20.0, 0.0)
    a0, m, b1 = sketch.add_point(-10.0, 0.0), sketch.add_point(10.0, 0.0), sketch.add_point(30.0, 0.0)
    source_ids = [sketch.add_arc(ca.id, m.id, a0.id).id, sketch.add_arc(cb.id, b1.id, m.id).id]
    add_sketch(sketch)
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, 2.0)["offset_group"]["id"]]
        assert group.tangent_point_ids == []
        assert _solve(sketch)["converged"]
        _assert_offset_holds(sketch, group)
    finally:
        delete_sketch(sketch.id)


@pytest.mark.parametrize("distance, radius, side_y", [(2.0, 3.0, 3.0), (-2.0, 7.0, 7.0)])
def test_offset_chain_keeps_a_slot_one_shape(distance, radius, side_y):
    """`offset_chain` on a Slot (its Lines run so that the left is inside): +2 is the Slot shrunk by 2 all round, -2 grown by 2, with the
    four corners joined. Before W1a an Arc whose Line neighbour met it tangentially could take the other side, because the wrong side's Arc
    still crossed the Line and counted as a join: +2 came out with the Lines inside and the Arcs outside, joined where they crossed."""
    sketch = Sketch(id="s", plane=Plane.XY)
    source_ids = _slot(sketch)
    results = sketch.offset_chain(source_ids, distance)
    assert len({point_id for entity in results for point_id in (entity.start_point_id, entity.end_point_id)}) == 4
    for entity in results:
        if isinstance(entity, Arc):
            assert entity.radius(sketch.points) == pytest.approx(radius)
        else:
            for point_id in (entity.start_point_id, entity.end_point_id):
                assert abs(sketch.points[point_id].y) == pytest.approx(side_y)


# --- 7. /code-review high findings on PR #476 -------------------------------------------------------------------------------------------


def test_a_chance_smooth_corner_pulled_apart_is_measured_again():
    """Two Lines in line, with no Collinear between them: the shared offset corner is smooth when the group is made. Pull the middle Point
    up: the corner is an ordinary crossing now, and both members must be at the distance from their own sources (an early version kept the
    first member's foot there and left the second member off its distance)."""
    sketch = Sketch(id=str(uuid.uuid4()), plane=Plane.XY)
    a, b, c = sketch.add_point(0.0, 0.0), sketch.add_point(20.0, 0.0), sketch.add_point(40.0, 0.0)
    source_ids = [sketch.add_line(a.id, b.id).id, sketch.add_line(b.id, c.id).id]
    add_sketch(sketch)
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, 2.0)["offset_group"]["id"]]
        assert len(group.tangent_point_ids) == 1
        result = _solve(sketch, point_updates=[{"id": b.id, "x": 20.0, "y": 5.0}], anchor_point_ids=[a.id, b.id, c.id])
        assert result["converged"]
        group = sketch.offset_groups[group.id]  # re-measured: a copy with the new corners
        assert group.tangent_point_ids == []
        _assert_offset_holds(sketch, group)
    finally:
        delete_sketch(sketch.id)


def test_an_ordinary_corner_made_smooth_later_is_measured_again():
    """The reverse: an L offset with an ordinary corner, then its two sources made collinear (the end dragged into line). The two offset Lines
    now touch at the corner instead of crossing; the group records the corner as smooth and the sketch still solves."""
    sketch, source_ids = _new_sketch("open_l_chain")
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, 2.0)["offset_group"]["id"]]
        assert group.tangent_point_ids == []
        end = sketch.entities[source_ids[1]].end_point_id
        corner = sketch.entities[source_ids[1]].start_point_id
        start = sketch.entities[source_ids[0]].start_point_id
        result = _solve(sketch, point_updates=[{"id": end, "x": 50.0, "y": 0.0}], anchor_point_ids=[start, corner, end])
        assert result["converged"], result
        group = sketch.offset_groups[group.id]
        assert len(group.tangent_point_ids) == 1
        _assert_offset_holds(sketch, group)
    finally:
        delete_sketch(sketch.id)


def test_the_first_real_dimension_does_not_rescale_a_sketch_with_a_linked_offset():
    """The group's distance is a typed size: a sketch that has one is not freehand any more, so its first real dimension moves only its own
    Point (an early version scaled the whole sketch, offset included, but left the group's distance as it was)."""
    sketch, source_ids = _new_sketch("closed_chain")
    try:
        group = sketch.offset_groups[_offset(sketch, source_ids, -3.0)["offset_group"]["id"]]
        line = sketch.entities[source_ids[0]]  # (0,0) -> (40,0)
        bystander = _cutter(sketch, 100.0, 100.0, 110.0, 100.0)  # unconnected: a whole-sketch rescale would move it
        response = client.post(
            f"/sketch/sketches/{sketch.id}/constraints",
            json={"type": "distance", "point_a_id": line.start_point_id, "point_b_id": line.end_point_id, "distance": 400.0},
        )
        assert response.status_code == 201, response.text
        assert _solve(sketch)["converged"]
        assert _xy(sketch, bystander.start_point_id) == pytest.approx((100.0, 100.0), abs=TOL)
        assert _xy(sketch, bystander.end_point_id) == pytest.approx((110.0, 100.0), abs=TOL)
        assert math.dist(_xy(sketch, line.start_point_id), _xy(sketch, line.end_point_id)) == pytest.approx(400.0, abs=TOL)
        _assert_offset_holds(sketch, group, -3.0)
    finally:
        delete_sketch(sketch.id)


@pytest.mark.parametrize("route", ["line", "chain", "arc"])
def test_a_linked_offset_never_takes_over_a_point_it_did_not_make(route):
    """Offset the same Line (or Arc) twice by the same distance: the second result lands on the first one's Points. Each linked offset gets
    its own Points (an early version reused them, so two groups stated the same equations and the sketch stopped converging)."""
    sketch = Sketch(id=str(uuid.uuid4()), plane=Plane.XY)
    if route == "arc":
        centre, start = sketch.add_point(0.0, 0.0), sketch.add_point(10.0, 0.0)
        source_id = sketch.add_arc(centre.id, start.id, end_angle=math.pi / 2).id
    else:
        source_id = _l_chain(sketch)[0]
    add_sketch(sketch)
    try:
        bodies = []
        for _ in range(2):
            if route == "chain":
                response = client.post(f"/sketch/sketches/{sketch.id}/offset-chain", json={"entity_ids": [source_id], "distance": 2.0})
            else:
                response = client.post(f"/sketch/sketches/{sketch.id}/{route}s/{source_id}/offset", json={"distance": 2.0})
            assert response.status_code == 201, response.text
            bodies.append(response.json())
        first, second = (sketch.offset_groups[body["offset_group"]["id"]] for body in bodies)
        assert not (_member_point_ids(sketch, first) & _member_point_ids(sketch, second))
        result = _solve(sketch)
        assert result["converged"] and result["result_code"] == 0
    finally:
        delete_sketch(sketch.id)


def test_a_linked_offset_does_not_take_over_other_geometry_at_the_same_place():
    """An inner Line offset exactly onto an existing outer Line: the offset gets new Points, so a distance edit moves only the offset."""
    sketch = Sketch(id=str(uuid.uuid4()), plane=Plane.XY)
    inner = _l_chain(sketch)[0]  # (0,0) -> (30,0)
    outer = sketch.add_line(sketch.add_point(0.0, 2.0).id, sketch.add_point(30.0, 2.0).id)
    add_sketch(sketch)
    try:
        group = sketch.offset_groups[client.post(f"/sketch/sketches/{sketch.id}/lines/{inner}/offset", json={"distance": 2.0}).json()["offset_group"]["id"]]
        assert client.patch(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}", json={"distance": 5.0}).json()["converged"]
        assert _xy(sketch, outer.start_point_id) == pytest.approx((0.0, 2.0))
        assert _xy(sketch, outer.end_point_id) == pytest.approx((30.0, 2.0))
        _assert_offset_holds(sketch, group, 5.0)
    finally:
        delete_sketch(sketch.id)


def test_a_distance_edit_on_an_offset_that_cannot_move_is_refused():
    """Every Point of the group held (the source by Fixes, the offset's ends by Fixes): the new distance could never show, so the PATCH is a
    400 and the group keeps its distance (an early version answered converged and kept the new value the geometry did not have)."""
    sketch, source_ids = _new_sketch("open_l_chain")
    try:
        body = client.post(f"/sketch/sketches/{sketch.id}/lines/{source_ids[0]}/offset", json={"distance": 2.0}).json()
        group = sketch.offset_groups[body["offset_group"]["id"]]
        line = sketch.entities[source_ids[0]]
        member = sketch.entities[group.offset_entity_ids[0]]
        for point_id in (line.start_point_id, line.end_point_id, member.start_point_id, member.end_point_id):
            sketch.add_fixed_constraint(point_id)
        assert _solve(sketch)["converged"]
        response = client.patch(f"/sketch/sketches/{sketch.id}/offset-groups/{group.id}", json={"distance": 8.0})
        assert response.status_code == 400
        assert group.distance == 2.0
    finally:
        delete_sketch(sketch.id)


def test_a_held_offset_whose_distance_does_not_hold_is_not_converged():
    """The same group held in place, with its stored distance not what the geometry shows (an old file, an edit made elsewhere): the solve
    says so instead of skipping the group."""
    sketch, source_ids = _new_sketch("open_l_chain")
    try:
        body = client.post(f"/sketch/sketches/{sketch.id}/lines/{source_ids[0]}/offset", json={"distance": 2.0}).json()
        group = sketch.offset_groups[body["offset_group"]["id"]]
        line = sketch.entities[source_ids[0]]
        member = sketch.entities[group.offset_entity_ids[0]]
        for point_id in (line.start_point_id, line.end_point_id, member.start_point_id, member.end_point_id):
            sketch.add_fixed_constraint(point_id)
        group.distance = 8.0
        result = _solve(sketch)
        assert not result["converged"]
        assert group.id in result["solver_reported_failed_constraint_ids"]
    finally:
        delete_sketch(sketch.id)


def test_a_reference_helper_that_is_a_linked_offset_source_is_kept():
    """A converted Body edge (a reference helper, `reference_ids`) offset linked: it is in use while the group is, so the pruning that runs
    after a delete keeps it (an early version removed it and the group dissolved with no edit to it)."""
    sketch, source_ids = _new_sketch("open_l_chain")
    try:
        helper = sketch.entities[source_ids[0]]
        sketch.reference_ids |= {helper.id, helper.start_point_id}
        sketch.delete_line(source_ids[1])  # leaves the helper sharing no Point with any other entity
        group = sketch.offset_groups[client.post(f"/sketch/sketches/{sketch.id}/lines/{helper.id}/offset", json={"distance": 2.0}).json()["offset_group"]["id"]]
        unrelated = _cutter(sketch, 100.0, 100.0, 110.0, 100.0)
        _delete_entity(sketch, unrelated.id)  # runs the pruning
        assert helper.id in sketch.entities
        assert group.id in sketch.offset_groups
    finally:
        delete_sketch(sketch.id)


def test_a_recorded_smooth_corner_is_not_dropped_on_solver_noise():
    """`/code-review medium` on the fixes: a corner recorded smooth stays smooth while its sources are off line by less than `_SMOOTH_KEEP`
    (a held Tangent / Collinear, to the solver's own convergence), and a new corner needs the strict `_SMOOTH_SINE`."""
    sketch = Sketch(id=str(uuid.uuid4()), plane=Plane.XY)
    a, b, c = sketch.add_point(0.0, 0.0), sketch.add_point(20.0, 0.0), sketch.add_point(40.0, 0.0)
    source_ids = [sketch.add_line(a.id, b.id).id, sketch.add_line(b.id, c.id).id]
    add_sketch(sketch)
    try:
        group_id = _offset(sketch, source_ids, 2.0)["offset_group"]["id"]
        assert len(sketch.offset_groups[group_id].tangent_point_ids) == 1
        c.y = 20.0 * 1e-5  # about 1e-5 rad off line: past _SMOOTH_SINE, inside _SMOOTH_KEEP
        assert not sketch.remeasure_offset_corners()
        sketch.offset_groups[group_id].tangent_point_ids = []
        assert not sketch.remeasure_offset_corners()  # not recorded: the strict test, and this is not smooth by it
        assert sketch.offset_groups[group_id].tangent_point_ids == []
    finally:
        delete_sketch(sketch.id)
