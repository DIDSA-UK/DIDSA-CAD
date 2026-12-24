"""Joins solids into one model for the slicer: a program of its own (`python -m app.document.solid_joiner FOLDER`), as `solid_mesher` is.

Why the solids are joined here and not only put in one file: Orca joins loose meshes that touch or overlap by itself, but the offline slicer
(Kiri:Moto) then leaves out whole areas or prints them twice, without a word (docs/slicer-ux-scope.md, section 10). FOLDER holds:

- `job.json`: `{"parts": [{"solid": "0.brep", "matrix": [12 numbers]}, ...], "most_bytes": n, "seconds": n}`
- afterwards, `part0.stl` and `done.json`: `{"pieces": n}`, how many the result falls into, or `{"error": "too_large" | "not_joined" | "damaged"}`

A wrong union is not seen until the print breaks, so what comes out is always measured against the solids that went in (`same_inside`).
"""

import json
import math
import sys
from collections import defaultdict
from pathlib import Path

import numpy as np
from OCC.Core.BinTools import bintools
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Fuse
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Transform
from OCC.Core.gp import gp_Trsf
from OCC.Core.TopAbs import TopAbs_SOLID
from OCC.Core.TopoDS import TopoDS_Shape
from OCC.Core.TopTools import TopTools_ListOfShape

from app.document import solid_mesher
from app.document.file_solids import behave

# Solids nearer than this are taken to touch. An assembly puts parts together to about a millionth of a millimetre, and the offline slicer
# leaves areas out between two that are up to 0.0001 mm apart. From 0.001 mm on both slicers keep them apart rightly.
_TOUCHING_MM = (0.002, 0.001, 0.004)  # tried in this order
_APART_MM = 0.002  # how far two pieces that share only an edge are each drawn back from it
_NEAR_END_MM = 0.01
_LINES = 32  # `same_inside` looks along this many lines on each of as many heights
_THIN_MM = 0.07  # more than the facets of the parts and of the whole can differ together (`solid_mesher.deflection`)


class NotJoined(Exception):
    pass


def fuse(solids: list[TopoDS_Shape], touching: float) -> TopoDS_Shape:
    if len(solids) == 1:
        return solids[0]
    first, others = TopTools_ListOfShape(), TopTools_ListOfShape()
    first.Append(solids[0])
    for solid in solids[1:]:
        others.Append(solid)
    work = BRepAlgoAPI_Fuse()
    work.SetArguments(first)
    work.SetTools(others)
    work.SetNonDestructive(True)
    work.SetFuzzyValue(touching)
    work.SetRunParallel(False)
    work.Build()
    if not work.IsDone() or work.HasErrors():
        raise NotJoined
    return work.Shape()


# --- pieces that share only an edge ---


def _normals(v: np.ndarray) -> np.ndarray:
    return np.cross(v[:, 1] - v[:, 0], v[:, 2] - v[:, 0])


def _crowded_edges(faces: np.ndarray) -> dict[tuple, list[int]]:
    """The edges that belong to more than two triangles, and those triangles."""
    ends = np.sort(np.stack([faces, np.roll(faces, -1, axis=1)], -1).reshape(-1, 2), axis=1)
    _, back, counts = np.unique(ends, axis=0, return_inverse=True, return_counts=True)
    out = defaultdict(list)
    for i in np.flatnonzero(counts[back.reshape(-1)] > 2).tolist():
        out[tuple(ends[i].tolist())].append(i // 3)
    return out


def _wedges(edge: tuple, triangles: list[int], faces: np.ndarray, points: np.ndarray, normals: np.ndarray) -> list[tuple[int, int]]:
    """The triangles at an edge in pairs: the two between which there is material."""
    a, b = points[edge[0]], points[edge[1]]
    along = (b - a) / np.linalg.norm(b - a)
    x = np.cross(along, np.eye(3)[np.argmin(abs(along))])
    x /= np.linalg.norm(x)
    y = np.cross(along, x)
    around = []
    for t in triangles:
        far = points[next(i for i in faces[t].tolist() if i not in edge)] - a
        angle = math.atan2(far @ y, far @ x)
        # Whether the material begins at this triangle, going round: then it looks back.
        begins = normals[t] @ (-math.sin(angle) * x + math.cos(angle) * y) < 0
        around.append((angle, begins, t))
    around.sort()
    n = len(around)
    pairs = [(around[i][2], around[(i + 1) % n][2]) for i in range(n) if around[i][1] and not around[(i + 1) % n][1]]
    if len(pairs) * 2 != n:
        raise NotJoined  # two of them lie on each other
    return pairs


def part_at_edges(corners: np.ndarray) -> np.ndarray:
    """Pieces that touch along an edge only, drawn back from it by a few thousandths of a millimetre, each into itself. They hold nothing
    together there anyway, and the offline slicer, which follows an outline from point to point, may take the wrong way where two meet in
    one, and leave a whole piece out."""
    for turn in range(2):
        points, faces = np.unique(corners.reshape(-1, 3), axis=0, return_inverse=True)
        faces = np.asarray(faces).reshape(-1, 3)
        real = (faces[:, 0] != faces[:, 1]) & (faces[:, 1] != faces[:, 2]) & (faces[:, 2] != faces[:, 0])
        faces = faces[real]
        crowded = _crowded_edges(faces)
        if not crowded:
            return points[faces]
        normals = _normals(points[faces])
        # Which corners of triangles move together: those joined by an edge that only two triangles have, or by a wedge.
        parent = np.arange(faces.size)

        def root(i: int) -> int:
            while parent[i] != i:
                parent[i] = parent[parent[i]]
                i = parent[i]
            return i

        def tie(edge: tuple, s: int, t: int) -> None:
            for end in edge:
                a, b = (3 * k + faces[k].tolist().index(end) for k in (s, t))
                parent[root(a)] = root(b)

        busy = np.unique(np.array(list(crowded)))
        near = np.flatnonzero(np.isin(faces, busy).any(1))
        shared = defaultdict(list)
        for t in near.tolist():
            f = faces[t].tolist()
            for k in range(3):
                shared[tuple(sorted((f[k], f[(k + 1) % 3])))].append(t)
        for edge, triangles in shared.items():
            if edge not in crowded and len(triangles) == 2:
                tie(edge, *triangles)
        for edge, triangles in crowded.items():
            for pair in _wedges(edge, triangles, faces, points, normals):
                tie(edge, *pair)
        groups = defaultdict(lambda: defaultdict(list))
        for t in near.tolist():
            for k in range(3):
                if faces[t, k] in busy:
                    groups[int(faces[t, k])][root(3 * t + k)].append((t, k))
        # Where it is one piece at the end of the edge, a point close to that end is needed, to part them from there on.
        cut = {edge: [end for end in edge if len(groups[end]) < 2] for edge in crowded}
        if turn == 0 and any(cut.values()):
            corners = _with_points_near(points, faces, {edge: ends for edge, ends in cut.items() if ends})
            continue
        out = points[faces]
        for around in groups.values():
            if len(around) < 2:
                continue
            for corners_of in around.values():
                outward = sum(normals[t] / max(np.linalg.norm(normals[t]), 1e-300) for t in {t for t, _ in corners_of})
                length = np.linalg.norm(outward)
                for t, k in corners_of:
                    out[t, k] -= outward * (_APART_MM / max(length, 1e-9))
        return out
    raise NotJoined


def _with_points_near(points: np.ndarray, faces: np.ndarray, cut: dict[tuple, list[int]]) -> np.ndarray:
    """The triangles, with those at each edge of [cut] split so that the edge has a point close to the ends named."""
    pieces = [[points[i] for i in f] for f in faces.tolist()]
    out, extra = [], defaultdict(dict)
    for edge, ends in cut.items():
        a, b = points[edge[0]], points[edge[1]]
        far = min(_NEAR_END_MM / np.linalg.norm(b - a), 0.3)
        for end in ends:
            extra[edge][end] = a + (b - a) * (far if end == edge[0] else 1 - far)
    for f, piece in zip(faces.tolist(), pieces):
        ring = []
        for k in range(3):
            i, j = f[k], f[(k + 1) % 3]
            ring.append(piece[k])
            more = extra.get((min(i, j), max(i, j)))
            if more:
                ring += [more[end] for end in (i, j) if end in more]
        if len(ring) == 3:
            out.append(ring)
            continue
        middle = sum(piece) / 3  # a fan from the middle: no sliver has its corners on one line
        out += [[middle, ring[k], ring[(k + 1) % len(ring)]] for k in range(len(ring))]
    return np.array(out)


# --- is it right? ---


class _Inside:
    """Where lines along x are inside any of some closed meshes."""

    def __init__(self, meshes: list[np.ndarray]):
        self._v = np.concatenate(meshes)
        self._of = np.repeat(np.arange(len(meshes)), [len(m) for m in meshes])
        self._low, self._high = self._v[..., 2].min(1), self._v[..., 2].max(1)
        self._z = None

    def _cut(self, z: float) -> None:
        """The outlines at that height, as the two ends of each piece."""
        cut = np.flatnonzero((self._low <= z) & (self._high > z))
        tri, self._mesh = self._v[cut], self._of[cut]
        up = tri[..., 2] > z
        ends, filled = np.full((len(tri), 2, 2), np.nan), np.zeros(len(tri), int)
        for i in range(3):
            j = (i + 1) % 3
            crosses = np.flatnonzero(up[:, i] != up[:, j])
            # From below to above, so that an edge gives its two triangles the same point to the last bit.
            below = up[crosses, j][:, None]
            p, q = np.where(below, tri[crosses, i], tri[crosses, j]), np.where(below, tri[crosses, j], tri[crosses, i])
            ends[crosses, filled[crosses]] = p[:, :2] + ((z - p[:, 2]) / (q[:, 2] - p[:, 2]))[:, None] * (q[:, :2] - p[:, :2])
            filled[crosses] += 1
        swap = ends[:, 0, 1] > ends[:, 1, 1]
        ends[swap] = ends[swap][:, ::-1]
        self._z, self._a, self._b = z, ends[:, 0], ends[:, 1]

    def spans(self, y: float, z: float) -> list[tuple[float, float]]:
        if z != self._z:
            self._cut(z)
        hit = (self._a[:, 1] <= y) & (self._b[:, 1] > y)
        a, b, mesh = self._a[hit], self._b[hit], self._mesh[hit]
        x = a[:, 0] + (y - a[:, 1]) / (b[:, 1] - a[:, 1]) * (b[:, 0] - a[:, 0])
        order = np.lexsort((x, mesh))
        x = x[order][: len(x) // 2 * 2].reshape(-1, 2)
        out: list[tuple[float, float]] = []
        for start, end in sorted(x.tolist()):
            if out and start <= out[-1][1]:
                out[-1] = (out[-1][0], max(end, out[-1][1]))
            else:
                out.append((start, end))
        return out


def _in_one_only(a: list, b: list) -> list[tuple[float, float]]:
    ends = sorted([(x, 1) for span in a for x in span] + [(x, 2) for span in b for x in span])
    out, inside, since = [], 0, 0.0
    for x, which in ends:
        if inside in (1, 2) and x > since:
            out.append((since, x))
        inside, since = inside ^ which, x
    return out


def _in_both(a: list, b: list) -> list[tuple[float, float]]:
    return [(max(p, r), min(q, s)) for p, q in a for r, s in b if min(q, s) - max(p, r) > _THIN_MM]


def same_inside(parts: list[np.ndarray], joined: np.ndarray) -> bool:
    """Whether [joined] is solid where any of [parts] is, and nowhere else: along lines through all of it, and through each part. It knows
    nothing of how they were joined. A difference as thin as the facets of a round face make it does not count: one that is still there a
    little to all sides does."""
    lows, highs = np.array([p.min((0, 1)) for p in parts]), np.array([p.max((0, 1)) for p in parts])
    low, high = lows.min(0), highs.max(0)
    if (abs(joined.min((0, 1)) - low) > 0.05).any() or (abs(joined.max((0, 1)) - high) > 0.05).any():
        return False

    # Uneven steps, so that no line runs along a face at a round number, and others for the heights, or one would follow a face's diagonal.
    def steps(count: int, seed: float) -> np.ndarray:
        return (np.arange(count) + 0.5 + 0.31 * np.sin(np.arange(count) * seed + 1)) / count

    lines: dict[float, list[float]] = {}
    for a, b, count in [(low, high, _LINES), *((a, b, 3) for a, b in zip(lows, highs))]:
        for z in (a[2] + (b[2] - a[2]) * steps(count, 1.7)).tolist():
            lines.setdefault(z, []).extend((a[1] + (b[1] - a[1]) * steps(count, 2.4)).tolist())
    want, got = _Inside(parts), _Inside([joined])
    odd: list[tuple[float, float, list]] = []
    for z, ys in sorted(lines.items()):
        for y in ys:
            wrong = [span for span in _in_one_only(want.spans(y, z), got.spans(y, z)) if span[1] - span[0] > _THIN_MM]
            if wrong:
                odd.append((y, z, wrong))
    for y, z, wrong in odd:
        for dy, dz in ((-_THIN_MM, 0), (_THIN_MM, 0), (0, -_THIN_MM), (0, _THIN_MM)):
            wrong = _in_both(wrong, _in_one_only(want.spans(y + dy, z + dz), got.spans(y + dy, z + dz)))
            if not wrong:
                break
        else:
            return False
    return True


# --- all of it ---


def _placed(shape: TopoDS_Shape, matrix: list) -> TopoDS_Shape:
    at = gp_Trsf()
    at.SetValues(*matrix)
    return BRepBuilderAPI_Transform(shape, at, True).Shape()


def join(shapes: list[TopoDS_Shape], own: Path, most_bytes: float = math.inf) -> tuple[np.ndarray, int]:
    """The corners (n, 3, 3) of one mesh of all the solids, and how many pieces it falls into."""
    solids = [solid for shape in shapes for solid in solid_mesher._all(solid_mesher.only_solids(shape), TopAbs_SOLID)]
    if not solids:
        raise NotJoined
    parts = [solid_mesher.mesh(BRepBuilderAPI_Transform(solid, gp_Trsf(), True).Shape(), own, most_bytes) for solid in solids]
    for touching in _TOUCHING_MM:
        try:
            whole = solid_mesher.only_solids(fuse(solids, touching))
            pieces = len(solid_mesher._all(whole, TopAbs_SOLID))
            if not pieces:
                continue
            corners = part_at_edges(solid_mesher.mesh(whole, own, most_bytes))
        except solid_mesher.TooMuch:
            raise
        except Exception:  # noqa: BLE001 - whatever OpenCASCADE raises: another try may do
            continue
        if same_inside(parts, corners):
            return corners, pieces
    raise NotJoined


def work(folder: Path) -> dict:
    job = json.loads((folder / "job.json").read_text())
    read: dict[str, TopoDS_Shape] = {}
    shapes = []
    for part in job["parts"]:
        if part["solid"] not in read:
            shape = read[part["solid"]] = TopoDS_Shape()
            if not bintools.Read(shape, str(folder / part["solid"])) or shape.IsNull():
                return {"error": "damaged"}
        shapes.append(_placed(read[part["solid"]], part["matrix"]))
    corners, pieces = join(shapes, folder / "own.stl", job["most_bytes"])
    solid_mesher.write_placed(corners, [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0], folder / "part0.stl")
    return {"pieces": pieces}


if __name__ == "__main__":
    here = Path(sys.argv[1])
    try:
        behave(here)
        answer = work(here)
    except (solid_mesher.TooMuch, MemoryError):
        answer = {"error": "too_large"}
    except NotJoined:
        answer = {"error": "not_joined"}
    except Exception:  # noqa: BLE001 - whatever OpenCASCADE raises
        answer = {"error": "damaged"}
    (here / "done.json").write_text(json.dumps(answer))
