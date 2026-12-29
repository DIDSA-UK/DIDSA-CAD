"""An AI plan's `sketch_3d` step (docs/3d-sketch-worker-briefs.md, brief F) turned into a 3D sketch.

The dry run (`ai_plan.py`) and the call that makes the feature for real (`sketch_3d_routes.py`) both come here, so what was checked is
what is built. Everything goes through `app.sketch3d.steps.edit`, as a sketch drawn by hand does, and the box frame is its `box` step.

Ids: a point's is its name; a line's is its two names, in order, with a `-` between (`line_id`), so a path can name it without being
told. Names have no `-`, so the ids of relations and sizes (two of them) cannot meet either."""

from __future__ import annotations

import dataclasses
import re
from dataclasses import dataclass

from app.document.ai_plan_schemas import Sketch3DStep
from app.sketch3d import steps as sketch_steps
from app.sketch3d.models import AXES, MAX_LINES, ORIGIN, SAME_PLACE, Sketch3D, Sketch3DError, Vec, norm, sub
from app.sketch3d.validate import check_state

_NAME = re.compile(r"[A-Za-z0-9_]{1,31}\Z")

# Where each corner of a box frame is, as (at the far x, at the top, at the far z). Front is the far z: the Front view looks along -Z.
BOX_CORNERS: dict[tuple[int, int, int], str] = {
    (0, 0, 0): "bottom_back_left",
    (1, 0, 0): "bottom_back_right",
    (0, 0, 1): "bottom_front_left",
    (1, 0, 1): "bottom_front_right",
    (0, 1, 0): "top_back_left",
    (1, 1, 0): "top_back_right",
    (0, 1, 1): "top_front_left",
    (1, 1, 1): "top_front_right",
}

# How far a size may be from what the sketch already fixes and still say the same thing. Not SAME_PLACE: a diagonal written to two
# places, or one, puts a few hundredths on the side worked out from it.
_AGREES_MM = 0.05
_MOVED_MM = 1e-3  # how far a point may move before it is told
_LISTED = 12  # names in one message

_REASONS = {
    "line_over_line": "it runs along part of another line: end both at shared points instead of overlapping them",
    "bend_corner": "a bend needs exactly two lines meeting at that point, at an angle",
    "bend_too_short": "the radius is too large for the lines at this corner: use a smaller one or longer lines",
    "use_relation": "a size cannot be 0: give the two points the same coordinate instead",
    "out_of_range": "out of range: nothing may be over 10,000,000 mm, and sizes and radii must be more than 0",
    "not_a_number": "that is not a number",
}


class PlanSketchError(Exception):
    """`detail` is the step's error, as every other in the dry run: a `type` and a `message` the plan's author can act on."""

    def __init__(self, type_: str, message: str, **more: object):
        super().__init__(message)
        self.detail: dict[str, object] = {"type": type_, "message": message, **more}


@dataclass
class PlanSketch:
    state: Sketch3D
    warnings: list[str]


def line_id(a: str, b: str) -> str:
    return "-".join(sorted((a, b)))


def _names(names: list[str]) -> str:
    more = f" and {len(names) - _LISTED} more" if len(names) > _LISTED else ""
    return ", ".join(names[:_LISTED]) + more


def _mm(at: Vec) -> str:
    return "(" + ", ".join(f"{round(v, 3):g}" for v in at) + ")"


def build(step: Sketch3DStep) -> PlanSketch:
    """Raises `PlanSketchError`.

    Three edits: the points and lines, then the sizes, then the bends and the sizes of sloping lines. In the last two the lines'
    own relations are held as firmly as a user's: in one edit a size would push out an `inferred` relation that says the same,
    and a rectangle sized on both of two opposite sides would be left free to skew. Sloping lines come last so that where one
    size only says what the others give, it is the rounded diagonal that is left out and not a side."""
    places = _places(step)
    _check_names(step, places)
    sketch = _box(step) if step.box_frame is not None else Sketch3D()
    shape, straight, last = _steps(step, places, sketch)
    sketch = _edit(sketch, shape)
    inferred = {r.id for r in sketch.relations if r.inferred}
    state = _held(sketch, inferred, False)
    if straight:
        state = _edit(state, straight)
    if last:
        state = _last(state, last)
    state = _held(state, inferred, True)
    try:
        check_state(state)
    except Sketch3DError as error:
        raise _refused(error, []) from None
    return PlanSketch(state, _warnings(places, state))


def _held(sketch: Sketch3D, relation_ids: set[str], inferred: bool) -> Sketch3D:
    relations = [dataclasses.replace(r, inferred=inferred) if r.id in relation_ids else r for r in sketch.relations]
    return dataclasses.replace(sketch, relations=relations)


def _places(step: Sketch3DStep) -> dict[str, Vec]:
    """Where every name of the step is: its own points, the box's corners, and `origin`."""
    if len(step.lines) > MAX_LINES or len(step.points) > 2 * MAX_LINES:
        raise PlanSketchError("sketch_too_large", f"a 3D sketch can have {MAX_LINES} lines at most")
    places: dict[str, Vec] = {ORIGIN: (0.0, 0.0, 0.0)}
    if step.box_frame is not None:
        box = step.box_frame
        reach = (box.width, box.height, box.depth)
        if not all(SAME_PLACE < r <= 1e7 for r in reach):
            raise PlanSketchError("sketch_3d_value", "box_frame: width, depth and height must each be more than 0 (mm)")
        for where, name in BOX_CORNERS.items():
            places[name] = tuple(float(w * r) for w, r in zip(where, reach))
    for name, at in step.points.items():
        if name == ORIGIN:
            if norm(at) > SAME_PLACE:
                raise PlanSketchError("bad_point_name", "\"origin\" is the point at 0, 0, 0: give this point another name", name=name)
            continue
        if not _NAME.match(name):
            raise PlanSketchError(
                "bad_point_name", f"point name \"{name}\": use 1 to 31 letters, digits and _ only (no - or /)", name=name
            )
        if name in places:
            raise PlanSketchError("bad_point_name", f"\"{name}\" is a corner of the box_frame already: give yours another name", name=name)
        places[name] = at
    return places


def _check_names(step: Sketch3DStep, places: dict[str, Vec]) -> None:
    def known(name: str, field: str) -> None:
        if name not in places:
            names = [n for n in places if n != ORIGIN]
            raise PlanSketchError(
                "unknown_point_name", f"{field}: there is no point \"{name}\"; the points are {_names(names)}", field=field, name=name
            )

    if not step.lines and step.box_frame is None:
        raise PlanSketchError("sketch_3d_empty", "a sketch_3d step needs lines or a box_frame")
    listed: set[str] = set()
    used: set[str] = set()
    for index, (a, b) in enumerate(step.lines):
        field = f"lines[{index}]"
        known(a, field)
        known(b, field)
        if a == b:
            raise PlanSketchError("sketch_3d_line", f"{field}: a line needs two different points, not \"{a}\" twice", field=field)
        if line_id(a, b) in listed:
            raise PlanSketchError("sketch_3d_line", f"{field}: the line {a}-{b} is listed twice", field=field)
        listed.add(line_id(a, b))
        used |= {a, b}
    for name in step.bends:
        known(name, f"bends[\"{name}\"]")
    lines = listed | _box_lines(step)
    for index, size in enumerate(step.sizes):
        field = f"sizes[{index}]"
        if len(size.points) != 2 or size.points[0] == size.points[1]:
            raise PlanSketchError("sketch_3d_size", f"{field}: \"points\" must be two different point names", field=field)
        for name in size.points:
            known(name, field)
        used |= set(size.points)
        if size.kind == "along" and size.axis is None:
            raise PlanSketchError("sketch_3d_size", f"{field}: an \"along\" size needs an \"axis\": \"x\", \"y\" or \"z\"", field=field)
        if size.kind == "length":
            if size.axis is not None:
                raise PlanSketchError("sketch_3d_size", f"{field}: a \"length\" size has no axis; use \"along\" for that", field=field)
            if line_id(*size.points) not in lines:
                a, b = size.points
                raise PlanSketchError("sketch_3d_size", f"{field}: there is no line between \"{a}\" and \"{b}\" to size", field=field)
    if step.box_frame is not None:
        used |= set(BOX_CORNERS.values())
    # Two names at one place look like one corner and are not.
    ordered = sorted((n for n in places if n != ORIGIN or ORIGIN in used), key=lambda n: places[n])
    for index, name in enumerate(ordered):
        for other in ordered[index + 1 :]:
            if places[other][0] - places[name][0] > SAME_PLACE:
                break
            if norm(sub(places[other], places[name])) <= SAME_PLACE:
                raise PlanSketchError(
                    "sketch_3d_same_place",
                    f"\"{name}\" and \"{other}\" are both at {_mm(places[name])}: use one name for one corner",
                    name=other,
                )


def _box_lines(step: Sketch3DStep) -> set[str]:
    if step.box_frame is None:
        return set()
    lines = set()
    for where, name in BOX_CORNERS.items():
        for axis in range(3):
            if not where[axis] and (step.box_frame.feet or where[1] == 1 or axis == 1):
                other = tuple(1 if k == axis else w for k, w in enumerate(where))
                lines.add(line_id(name, BOX_CORNERS[other]))
    return lines


def _box(step: Sketch3DStep) -> Sketch3D:
    """The `box` step's frame with its corners, lines, relations and sizes under this module's ids."""
    box = step.box_frame
    first = BOX_CORNERS[(0, 0, 0)]
    made = sketch_steps.edit(
        Sketch3D(),
        [
            {"op": "add_point", "id": first, "x": 0.0, "y": 0.0, "z": 0.0},
            {"op": "box", "at": first, "width": box.width, "depth": box.depth, "height": box.height, "feet": box.feet},
        ],
    ).state
    reach = (box.width, box.height, box.depth)
    name_of = {p.id: BOX_CORNERS[tuple(int(v > r / 2) for v, r in zip(p.at, reach))] for p in made.points}
    id_of = {line.id: line_id(name_of[line.a], name_of[line.b]) for line in made.lines}
    return Sketch3D(
        points=[dataclasses.replace(p, id=name_of[p.id]) for p in made.points],
        lines=[dataclasses.replace(line, id=id_of[line.id], a=name_of[line.a], b=name_of[line.b]) for line in made.lines],
        relations=[
            dataclasses.replace(r, id=f"box--rel--{n}", points=[name_of[p] for p in r.points], lines=[id_of[i] for i in r.lines])
            for n, r in enumerate(made.relations)
        ],
        sizes=[
            dataclasses.replace(s, id=f"box--size--{n}", points=[name_of[p] for p in s.points], lines=[id_of[i] for i in s.lines])
            for n, s in enumerate(made.sizes)
        ],
    )


# An edit's steps, each with the words that say which part of the plan it is.
_Work = list[tuple[str, dict]]


def _steps(step: Sketch3DStep, places: dict[str, Vec], box: Sketch3D) -> tuple[_Work, _Work, _Work]:
    """The edit steps for the plan's own points and lines, for its sizes, and for its bends and sloping lines' sizes."""
    shape: _Work = []
    for name in step.points:
        if name != ORIGIN:
            x, y, z = places[name]
            shape.append((f"point {name}", {"op": "add_point", "id": name, "x": x, "y": y, "z": z}))
    there = {line.id for line in box.lines}
    for a, b in step.lines:
        ident = line_id(a, b)
        if ident in there:
            continue  # a line of the box
        shape.append((f"line {a}-{b}", {"op": "add_line", "id": ident, "a": a, "b": b}))
        # A line along an axis is kept that way; nothing else is inferred. `inferred`: a closed frame says some of these twice.
        level = "".join(axis for k, axis in enumerate(AXES) if abs(places[a][k] - places[b][k]) <= SAME_PLACE)
        if len(level) == 2:
            relation = {"op": "add_relation", "id": f"rel--{len(shape)}", "kind": "same", "points": [a, b], "axes": level}
            shape.append((f"line {a}-{b}", {**relation, "inferred": True}))
    straight: _Work = []
    last: _Work = []
    bends: _Work = [(f"bend at {name}", {"op": "set_bend", "point_id": name, "radius": r}) for name, r in step.bends.items()]
    for index, size in enumerate(step.sizes):
        a, b = size.points
        sloping = size.kind == "length" and sum(abs(places[a][k] - places[b][k]) > SAME_PLACE for k in range(3)) > 1
        more = {"lines": [line_id(a, b)]} if size.kind == "length" else {"points": [a, b], "axis": size.axis}
        add = {"op": "add_size", "id": f"size--{index}", "kind": size.kind, "value": size.value, **more}
        (last if sloping else straight).append((f"sizes[{index}] ({size.kind} {a}-{b})", add))
    return shape, straight, last + bends


def _edit(sketch: Sketch3D, work: _Work) -> Sketch3D:
    """`steps.edit`, but a size that only says what is already so is left out rather than refused: a model dimensions every side of
    a rectangle. Raises `PlanSketchError`."""
    work = list(work)
    while True:
        try:
            return sketch_steps.edit(sketch, [one for _, one in work]).state
        except Sketch3DError as error:
            index, measured = error.detail.get("index"), error.detail.get("measured")
            said_already = (
                error.type == "already_implied"
                and measured is not None
                and work[index][1]["op"] == "add_size"
                and abs(work[index][1]["value"] - measured) <= _AGREES_MM
            )
            if not said_already:
                raise _refused(error, work) from None
            # All that say nothing new go at once: one solve for each made a large frame with every member sized take a minute.
            gone = {work[index][1]["id"], *error.implied_sizes}
            work = [one for one in work if one[1].get("id") not in gone]


def _last(sketch: Sketch3D, work: _Work) -> Sketch3D:
    """`_edit`, and if that refuses, again with one step at a time: two rounded diagonals in one solve do not fit together, and
    neither is then found to say only what is already so. A rounded diagonal between points that other sizes hold is said not to
    fit rather than to be there already, so that too is left out if the line is that long now."""
    try:
        return _edit(sketch, work)
    except PlanSketchError:
        for one in work:
            try:
                sketch = _edit(sketch, [one])
            except PlanSketchError as error:
                if not (error.detail["type"] == "sketch_3d_cannot_solve" and _as_long(sketch, one[1])):
                    raise
        return sketch


def _as_long(sketch: Sketch3D, step: dict) -> bool:
    """Whether a sloping line is already as long as this step would size it."""
    if step["op"] != "add_size":
        return False
    a, b = step["lines"][0].split("-")
    at = {p.id: p.at for p in sketch.points}
    return abs(norm(sub(at[a], at[b])) - step["value"]) <= _AGREES_MM


def _refused(error: Sketch3DError, work: _Work) -> PlanSketchError:
    detail = error.detail
    index = detail.get("index")
    where, asked = work[index] if isinstance(index, int) else (None, {})
    if point := detail.get("point_id"):
        where = f"bend at {point}"
    reason = str(detail.get("reason") or error.type)
    if error.type == "already_implied":
        if "measured" in detail and "value" in asked:
            message = f"asks for {asked['value']:g}, but the lines and the other sizes already make it {detail['measured']:g}: "
            message += "change or remove one of them"
        else:
            message = "the sketch already says this: remove it"
    elif error.type == "collapses_line":
        message = f"this would shrink the line {detail.get('line_id')} to nothing: check the sizes against the coordinates"
    elif error.type == "cannot_solve":
        blamed = [b for b in detail.get("blamed", []) if b.startswith("size--")]
        sizes = [f"sizes[{b.removeprefix('size--')}]" for b in blamed]
        message = "the sizes do not fit together" + (f" ({_names(sizes)})" if sizes else "") + ": check them against the coordinates"
    elif error.type == "sketch_too_large":
        message = f"a 3D sketch can have {MAX_LINES} lines at most"
    else:
        message = _REASONS.get(reason, f"the 3D sketch refused it ({reason})")
    return PlanSketchError(f"sketch_3d_{reason}", f"{where}: {message}" if where else message)


def _warnings(places: dict[str, Vec], state: Sketch3D) -> list[str]:
    warnings = []
    ends: dict[str, int] = {}
    for line in state.lines:
        for end in (line.a, line.b):
            ends[end] = ends.get(end, 0) + 1
    if loose := sorted(name for name, count in ends.items() if count == 1):
        warnings.append(f"loose ends (only one line there): {_names(loose)}")
    held = set(ends) | {p for item in state.sizes for p in item.points}
    if alone := sorted(p.id for p in state.points if p.id not in held):
        warnings.append(f"points on no line: {_names(alone)}")
    if moved := [p for p in state.points if norm(sub(p.at, places[p.id])) > _MOVED_MM]:
        warnings.append(
            "the sizes and the coordinates disagree, so points were moved: "
            + _names([f"{p.id} to {_mm(p.at)}" for p in moved])
        )
    return warnings
