"""Making and checking 3D sketches in tests. `check` uses plain formulas of its own, not `app.sketch3d.equations`."""

import math

from app.document.models import PlaneRef, Sketch3DPartRef, SubShapeRef, SubShapeType
from app.sketch.models import Plane
from app.sketch3d.models import Resolved, Sketch3D
from app.sketch3d.steps import Answer, edit

A_PLANE = Sketch3DPartRef(plane=PlaneRef(fixed_plane=Plane.XY))
AN_EDGE = Sketch3DPartRef(edge=SubShapeRef("body", SubShapeType.EDGE, 0))
A_CORNER = Sketch3DPartRef(vertex=SubShapeRef("body", SubShapeType.VERTEX, 0))


def point(i, x, y, z):
    return {"op": "add_point", "id": i, "x": x, "y": y, "z": z}


def line(i, a, b, **more):
    return {"op": "add_line", "id": i, "a": a, "b": b, **more}


def rel(i, kind, points=(), lines=(), axes="", **more):
    return {"op": "add_relation", "id": i, "kind": kind, "points": list(points), "lines": list(lines), "axes": axes, **more}


def size(i, kind, value, points=(), lines=(), **more):
    return {"op": "add_size", "id": i, "kind": kind, "points": list(points), "lines": list(lines), "value": value, **more}


def set_size(i, value):
    return {"op": "set_size", "id": i, "value": value}


def made(*steps, resolved: Resolved | None = None) -> Answer:
    return checked(edit(Sketch3D(), list(steps), resolved), resolved)


def then(answer: Answer, *steps, resolved: Resolved | None = None) -> Answer:
    return checked(edit(answer.state, list(steps), resolved), resolved)


def places(sketch: Sketch3D) -> dict[str, tuple[float, float, float]]:
    return {"origin": (0.0, 0.0, 0.0), **{p.id: (p.x, p.y, p.z) for p in sketch.points}}


def near(got, wanted, tolerance=1e-6) -> bool:
    return math.dist(got, wanted) <= tolerance


def _unit(v):
    length = math.sqrt(sum(c * c for c in v))
    return [c / length for c in v]


def _dot(u, v):
    return sum(p * q for p, q in zip(u, v))


def _cross(u, v):
    return [u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]]


def _from_line(p, a, b):
    """How far p is from the line through a and b."""
    d = _unit([q - r for q, r in zip(b, a)])
    c = _cross([q - r for q, r in zip(p, a)], d)
    return math.sqrt(_dot(c, c))


def off(sketch: Sketch3D, resolved: Resolved | None = None) -> dict[str, float]:
    """How far each relation and size is from holding: mm, and for directions the error times 1 (radians)."""
    at, lines = places(sketch), {li.id: li for li in sketch.lines}
    ends = lambda i: (at[lines[i].a], at[lines[i].b])  # noqa: E731
    along = lambda i: _unit([q - p for p, q in zip(*ends(i))])  # noqa: E731
    long = lambda i: math.dist(*ends(i))  # noqa: E731
    found = {}
    for r in sketch.relations:
        p = [at[i] for i in r.points]
        where = (resolved or {}).get(r.id)
        if r.kind == "same":
            error = max(abs(p[0]["xyz".index(k)] - p[1]["xyz".index(k)]) for k in r.axes)
        elif r.kind == "on_line":
            error = _from_line(p[0], *ends(r.lines[0]))
        elif r.kind == "middle":
            a, b = ends(r.lines[0]) if r.lines else p[1:]
            error = math.dist(p[0], [(q + s) / 2 for q, s in zip(a, b)])
        elif r.kind == "parallel":
            error = max(map(abs, _cross(along(r.lines[0]), along(r.lines[1]))))
        elif r.kind == "square":
            error = abs(_dot(along(r.lines[0]), along(r.lines[1])))
        elif r.kind == "in_line":
            error = max(_from_line(q, *ends(r.lines[0])) for q in ends(r.lines[1]))
        elif r.kind == "equal":
            error = max(long(i) for i in r.lines) - min(long(i) for i in r.lines)
        elif r.kind == "in_plane":
            error = max(abs(_dot([a - b for a, b in zip(q, where.point)], _unit(where.normal))) for q in p)
        elif r.kind == "beside":
            error = abs(_dot(along(r.lines[0]), _unit(where.normal)))
        elif r.kind == "square_to":
            error = max(map(abs, _cross(along(r.lines[0]), _unit(where.normal))))
        elif r.kind == "on_edge":
            error = _from_line(p[0], where.point, [a + b for a, b in zip(where.point, where.direction)])
        elif r.kind == "follow":
            error = math.dist(p[0], where.point)
        elif r.kind == "mirror":
            k = "xyz".index(r.axes)
            error = max(abs(p[0][n] - p[1][n]) if n != k else abs(p[0][n] + p[1][n] - 2 * p[2][n]) for n in range(3))
        else:
            assert r.kind == "pinned"
            error = 0.0
        found[r.id] = error
    for s in sketch.sizes:
        p = [at[i] for i in s.points]
        if s.kind == "length":
            now = long(s.lines[0])
        elif s.kind == "along":
            now = abs(p[0]["xyz".index(s.axis)] - p[1]["xyz".index(s.axis)])
        elif s.kind == "slope":
            h, v = {"front": (0, 1), "right": (2, 1), "top": (0, 2)}[s.plane]
            a, b = ends(s.lines[0])
            now = math.degrees(math.atan2(abs(b[v] - a[v]), abs(b[h] - a[h])))
        elif s.kind == "angle":
            one, other = ([lines[i].a, lines[i].b] for i in s.lines)
            for corner in set(one) & set(other):  # from the corner they share, else each from its a to its b
                one.sort(key=lambda q: q != corner)
                other.sort(key=lambda q: q != corner)
            u, v = (_unit([q - r for q, r in zip(at[e[1]], at[e[0]])]) for e in (one, other))
            now = math.degrees(math.acos(max(-1, min(1, _dot(u, v)))))
        elif s.kind == "to_line":
            now = _from_line(p[0], *ends(s.lines[0]))
        else:
            where = resolved[s.id]
            now = abs(_dot([a - b for a, b in zip(p[0], where.point)], _unit(where.normal)))
        found[s.id] = abs(now - s.value) if s.kind not in ("slope", "angle") else math.radians(abs(now - s.value))
    return found


def checked(answer: Answer, resolved: Resolved | None = None, to: float = 1e-7) -> Answer:
    """The answer, once everything it says holds by `off`, `to` so many mm."""
    assert answer.solved
    at = places(answer.state)
    span = max((abs(c) for p in at.values() for c in p), default=1.0)
    wrong = {i: e for i, e in off(answer.state, resolved).items() if not e <= to * max(1.0, span / 1000)}
    assert not wrong, wrong
    for li in answer.state.lines:
        assert math.dist(at[li.a], at[li.b]) > 1e-6
    return answer
