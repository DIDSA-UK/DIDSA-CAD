"""docs/extrude-worker-briefs.md, Brief D: the AI plan's thin walls, draft, through all and direction."""

import pytest

from app.document.extrude import compute_part_bodies
from app.document.store import get_part_or_404
from tests.test_ai_plan_validate import _create_part, _results_by_local_id, _validate, client


def _sketch(local_id: str, points: list[tuple[float, float]], closed: bool, plane: str = "XY") -> list[dict]:
    steps = [{"local_id": local_id, "kind": "sketch", "plane": plane}]
    for i, (x, y) in enumerate(points):
        steps.append({"local_id": f"{local_id}p{i}", "kind": "sketch_point", "sketch_feature_id": local_id, "x": x, "y": y})
    count = len(points) if closed else len(points) - 1
    for i in range(count):
        steps.append(
            {
                "local_id": f"{local_id}l{i}",
                "kind": "sketch_line",
                "sketch_feature_id": local_id,
                "start_point_id": f"{local_id}p{i}",
                "end_point_id": f"{local_id}p{(i + 1) % len(points)}",
            }
        )
    return steps


def _u(local_id: str = "u") -> list[dict]:
    return _sketch(local_id, [(0, 40), (0, 0), (60, 0), (60, 40)], closed=False)


def _square(local_id: str = "sq", x: float = 0, size: float = 40) -> list[dict]:
    return _sketch(local_id, [(x, 0), (x + size, 0), (x + size, size), (x, size)], closed=True)


def _extrude(local_id: str, sketch: str, **extra) -> dict:
    return {"local_id": local_id, "kind": "extrude", "sketch_feature_id": sketch, "extrude_type": "boss", "start_distance": 0, "end_distance": 10, **extra}


def _hole(local_id: str, target: str, **extra) -> list[dict]:
    circle = [
        {"local_id": "c", "kind": "sketch", "plane": "XY"},
        {"local_id": "cp", "kind": "sketch_point", "sketch_feature_id": "c", "x": 20, "y": 20},
        {"local_id": "cc", "kind": "sketch_circle", "sketch_feature_id": "c", "center_point_id": "cp", "radius": 5},
    ]
    return circle + [_extrude(local_id, "c", extrude_type="cut", target_body_ids=[target], **{"end_distance": 1, "end_type": "through_all", **extra})]


def _run(steps: list[dict]) -> dict[str, dict]:
    part = _create_part()
    results = _results_by_local_id(_validate(part["id"], steps))
    # A dry run leaves nothing behind.
    assert compute_part_bodies(get_part_or_404(part["id"])) == {}
    return results


def _all_ok(results: dict[str, dict]) -> None:
    assert all(r["ok"] for r in results.values()), {k: r["error"] for k, r in results.items() if not r["ok"]}


def test_an_open_u_wall_a_through_all_hole_and_a_draft_validate() -> None:
    results = _run(
        _u()
        + [_extrude("wall", "u", thickness=2, thickness_direction="symmetric")]
        + _square()
        + [_extrude("plate", "sq", draft_angle=5, draft_outward=False)]
        + _hole("hole", "plate", end_distance=1)
    )
    _all_ok(results)
    assert results["wall"]["hole_count"] in (None, 0)


@pytest.mark.parametrize("side", ["outward", "inward", "symmetric"])
def test_each_side_of_an_open_wall(side: str) -> None:
    _all_ok(_run(_u() + [_extrude("wall", "u", thickness=2, thickness_direction=side)]))


def test_an_open_sketch_without_a_thickness_says_to_add_one() -> None:
    results = _run(_u() + [_extrude("wall", "u"), {"local_id": "r", "kind": "revolve", "sketch_feature_id": "u", "axis": {"fixed_axis": "x"}, "angle": 90, "mode": "boss"}])
    for local_id in ("wall", "r"):
        error = results[local_id]["error"]
        assert error["type"] == "open_sketch_needs_thickness" and "add thickness" in error["message"]


@pytest.mark.parametrize(
    "extra, type_, words",
    [
        ({"thickness": 0}, "error", "greater than 0"),
        ({"thickness": -1}, "error", "greater than 0"),
        ({"thickness": 100, "thickness_direction": "outward"}, "thin_extrude_failed", "smaller thickness"),
        ({"thickness": 2, "direction": {"fixed_axis": "x"}}, "direction_in_sketch_plane", "leaves it"),
        ({"thickness": 2, "draft_angle": 5}, "error", "mutually exclusive"),
        ({"thickness": 2, "direction": {"fixed_axis": "z"}, "draft_angle": 5}, "error", "mutually exclusive"),
    ],
)
def test_an_open_walls_refusals(extra: dict, type_: str, words: str) -> None:
    error = _run(_u() + [_extrude("wall", "u", **extra)])["wall"]["error"]
    assert error["type"] == type_ and words in error["message"], error


@pytest.mark.parametrize(
    "extra, type_, words",
    [
        ({"end_type": "through_all"}, "through_all_needs_cut", "only for a cut"),
        ({"draft_angle": 5, "direction": {"fixed_axis": "z"}}, "draft_not_supported", "direction"),
        ({"draft_angle": 90}, "error", "between 0 and 90"),
        ({"direction": {"fixed_axis": "y"}}, "direction_in_sketch_plane", "leaves it"),
        ({"direction": {"fixed_axis": "z", "sketch_line_ref": "sql0"}}, "invalid_step_payload", "exactly one"),
    ],
)
def test_a_closed_extrudes_refusals(extra: dict, type_: str, words: str) -> None:
    error = _run(_square() + [_extrude("e", "sq", **extra)])["e"]["error"]
    assert error["type"] == type_ and words in error["message"], error


def test_draft_with_through_all_is_refused() -> None:
    error = _run(_square() + [_extrude("plate", "sq")] + _hole("hole", "plate", draft_angle=5))["hole"]["error"]
    assert error["type"] == "draft_not_supported" and "through_all" in error["message"]


@pytest.mark.parametrize("side", ["positive", "negative", "both"])
def test_through_all_takes_its_side(side: str) -> None:
    # The plate is above the sketch for positive and both, below it for negative.
    plate = _extrude("plate", "sq", start_distance=-10, end_distance=0) if side == "negative" else _extrude("plate", "sq")
    _all_ok(_run(_square() + [plate] + _hole("hole", "plate", end_side=side)))


def test_up_to_face_is_not_offered_to_a_plan() -> None:
    part = _create_part()
    response = client.post(f"/document/parts/{part['id']}/ai-plan/validate", json={"version": 1, "steps": _square() + [_extrude("e", "sq", end_type="up_to_face")]})
    assert response.status_code == 422 and "through_all" in response.text


def test_a_direction_from_a_sketch_line() -> None:
    # A line in the XZ sketch leaves the XY plane, so it can lead an Extrude of an XY sketch.
    lines = _sketch("d", [(0, 0), (5, 10)], closed=False, plane="XZ")
    _all_ok(_run(lines + _square() + [_extrude("e", "sq", direction={"sketch_line_ref": "dl0"})]))


def test_a_thin_revolve_and_sweep_of_an_open_line() -> None:
    profile = _sketch("pr", [(10, 0), (10, 20)], closed=False)
    path = _sketch("pa", [(10, 0), (10, 30)], closed=False, plane="XZ")
    results = _run(
        profile
        + path
        + [
            {"local_id": "r", "kind": "revolve", "sketch_feature_id": "pr", "axis": {"fixed_axis": "y"}, "angle": 180, "mode": "boss", "thickness": 2},
            {"local_id": "s", "kind": "sweep", "sketch_feature_id": "pr", "path_refs": ["pal0"], "mode": "boss", "thickness": 2, "thickness_direction": "symmetric"},
        ]
    )
    _all_ok(results)
    assert results["r"]["hole_count"] in (None, 0) and results["s"]["hole_count"] in (None, 0)


@pytest.mark.parametrize("kind, extra", [("revolve", {"axis": {"fixed_axis": "x"}, "angle": 90}), ("sweep", {"path_refs": ["sql0"]})])
def test_a_thin_revolve_or_sweep_refuses_a_thickness_of_zero(kind: str, extra: dict) -> None:
    step = {"local_id": "x", "kind": kind, "sketch_feature_id": "sq", "mode": "boss", "thickness": 0, **extra}
    error = _run(_square() + [step])["x"]["error"]
    assert "greater than 0" in error["message"], error


def test_health_lists_what_a_plan_may_use() -> None:
    assert {"ai_plan.thin_wall", "ai_plan.draft", "ai_plan.through_all", "ai_plan.direction"} <= set(client.get("/health").json()["api_features"])


def test_a_thin_sweep_reports_no_holes() -> None:
    rings = [
        {"local_id": "pr", "kind": "sketch", "plane": "XY"},
        {"local_id": "o", "kind": "sketch_point", "sketch_feature_id": "pr", "x": 0, "y": 0},
        {"local_id": "big", "kind": "sketch_circle", "sketch_feature_id": "pr", "center_point_id": "o", "radius": 8},
        {"local_id": "small", "kind": "sketch_circle", "sketch_feature_id": "pr", "center_point_id": "o", "radius": 4},
    ]
    path = _sketch("pa", [(0, 0), (0, 30)], closed=False, plane="XZ")
    sweep = {"local_id": "s", "kind": "sweep", "sketch_feature_id": "pr", "path_refs": ["pal0"], "mode": "boss", "thickness": 1}
    results = _run(rings + path + [sweep])
    _all_ok(results)
    assert results["s"]["hole_count"] in (None, 0)


def test_a_draft_that_cannot_be_built_says_what_to_change() -> None:
    error = _run(_square() + [_extrude("e", "sq", end_distance=200, draft_angle=80, draft_outward=False)])["e"]["error"]
    assert error["type"] == "draft_extrude_failed" and "smaller draft_angle" in error["message"], error
