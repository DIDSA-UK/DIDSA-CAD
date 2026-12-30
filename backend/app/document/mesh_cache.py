"""The meshes of the last shapes, so that only a Body whose shape changed is meshed again, and only what a client does not hold is sent
(docs/fabrications-worker-briefs.md, brief M). `keyed_mesh` is the whole of it: a Body's shape in, its `mesh_key` and its mesh out.

**One shape in many places is meshed once.** A `TopoDS_Shape` is a `TShape` (the geometry), a place and a side. A mesh is kept for the geometry at no
place, and its numbers are moved for each Body made of it. A mirrored or scaled place is not a move, and stays part of the shape it is kept for.

**An entry holds its shape**, and is found by it (`TopoDS_Shape.__eq__`, which compares the `TShape` itself): the memory of a shape that is still
held cannot be given to another one. A shape is never changed once it is a Body (`app.document.body_cache` relies on the same).

**`mesh_key` is a digest of what is sent**, with a random part drawn when the server starts. So it differs whenever anything in the mesh does, a
Body that was built again and came out the same keeps its key, and no key means anything to another run of the server.

**Two limits, both oldest first.** Over `MESH_LIMIT` an entry loses its numbers but keeps its shape and key: a client that holds that mesh still need
not get it again, which matters for a part so big that its meshes do not fit. Over `SHAPE_LIMIT` the entry goes.
"""

from __future__ import annotations

import base64
import hashlib
import secrets
import threading
from collections import OrderedDict

import numpy as np
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_FACE
from OCC.Core.TopExp import topexp
from OCC.Core.TopLoc import TopLoc_Location
from OCC.Core.TopoDS import TopoDS_Shape
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from app.document.mesh import tessellate_shape
from app.document.mesh_data import MeshData, MeshQuality
from app.document.schemas import MeshVertexData

MESH_LIMIT = 256 * 1024 * 1024
"""Bytes of numbers kept: about 1.3 million triangles."""
SHAPE_LIMIT = 256 * 1024 * 1024
"""Bytes, by a rough count, of the shapes kept (`_shape_bytes`). Most are held by `body_cache` as well."""

# How each list of numbers is kept: far smaller than Python's own lists. A field that is not here is kept as it is.
_ARRAYS = {
    "vertices": np.float64,
    "normals": np.float64,
    "triangle_indices": np.int32,
    "edges": np.float64,
    "face_ids": np.int32,
    "edge_ids": np.int32,
    "topology_vertices": np.float64,
    "topology_vertex_ids": np.int32,
    "edge_ref_indices": np.int32,
}
_POINTS = ("vertices", "topology_vertices", "edges")
_DIRECTIONS = ("normals",)

_RUN = secrets.token_bytes(16)


def mesh_vertex_data(mesh_data: MeshData) -> MeshVertexData:
    return MeshVertexData(
        vertices=mesh_data.vertices,
        normals=mesh_data.normals,
        triangle_indices=[(t.a, t.b, t.c) for t in mesh_data.triangles],
        edges=mesh_data.edges,
        face_ids=mesh_data.face_ids,
        edge_ids=mesh_data.edge_ids,
        topology_vertices=mesh_data.topology_vertices,
        topology_vertex_ids=mesh_data.topology_vertex_ids,
        face_edge_ids=mesh_data.face_edge_ids,
        face_is_planar=mesh_data.face_is_planar,
        edge_ref_indices=mesh_data.edge_ref_indices,
        edge_kinds=mesh_data.edge_kinds,
    )


class _Entry:
    """One shape at one quality. `lock` is held while it is meshed, so that two requests at once mesh it once."""

    def __init__(self, shape: TopoDS_Shape):
        self.shape = shape
        self.lock = threading.Lock()
        self.fields: dict[str, object] | None = None
        self.digest = b""
        self.mesh_bytes = 0
        self.shape_bytes = 0


class MeshCache:
    def __init__(self, mesh_limit: int = MESH_LIMIT, shape_limit: int = SHAPE_LIMIT):
        self.mesh_limit = mesh_limit
        self.shape_limit = shape_limit
        self.meshed = 0
        """How many shapes have been meshed (for tests and trials)."""
        self._entries: OrderedDict[tuple, _Entry] = OrderedDict()  # the one used last at the end
        self._mesh_bytes = self._shape_bytes = 0  # the sums over `_entries`
        self._lock = threading.Lock()  # over `_entries` and the sizes; never held while meshing

    def clear(self) -> None:
        with self._lock:
            self._entries.clear()
            self._mesh_bytes = self._shape_bytes = 0

    def keyed_mesh(self, shape: TopoDS_Shape, quality: MeshQuality, known: frozenset[str] = frozenset()) -> tuple[str, MeshVertexData | None]:
        """The `mesh_key` of `shape` at `quality`, and its mesh: None when the key is in `known`."""
        shape, place = _without_place(shape)
        name = (shape, quality.linear_deflection, quality.angular_deflection)
        with self._lock:
            entry = self._entries.get(name)
            if entry is None:
                entry = self._entries[name] = _Entry(shape)
            self._entries.move_to_end(name)
        with entry.lock:
            if not entry.digest:
                fields = self._mesh(name, entry, quality)
            else:
                fields = entry.fields
            key = _key(entry.digest, place)
            if key in known:
                return key, None
            if fields is None:  # it was let go; meshed again it can come out finer, if the shape has been meshed finer since
                fields = self._mesh(name, entry, quality)
                key = _key(entry.digest, place)
        return key, _placed(fields, place)

    def _mesh(self, name: tuple, entry: _Entry, quality: MeshQuality) -> dict[str, object]:
        try:
            fields = _packed(mesh_vertex_data(tessellate_shape(entry.shape, quality)))
        except BaseException:
            with self._lock:
                if self._entries.get(name) is entry:
                    self._drop(name)
            raise
        self.meshed += 1
        entry.digest = _digest(fields)
        mesh_bytes, shape_bytes = _bytes(fields), _shape_bytes(entry.shape, len(fields["triangle_indices"]))
        with self._lock:
            if self._entries.get(name) is entry:  # else it was let go meanwhile: this answer has its numbers, the cache does not
                self._mesh_bytes += mesh_bytes - entry.mesh_bytes
                self._shape_bytes += shape_bytes - entry.shape_bytes
                entry.fields, entry.mesh_bytes, entry.shape_bytes = fields, mesh_bytes, shape_bytes
                self._trim()
        return fields

    def _drop(self, name: tuple) -> None:
        """Under `_lock`."""
        entry = self._entries.pop(name)
        self._mesh_bytes -= entry.mesh_bytes
        self._shape_bytes -= entry.shape_bytes

    def _trim(self) -> None:
        """Under `_lock`. The newest entry stays whole, however big it is."""
        if self._mesh_bytes > self.mesh_limit:
            newest = next(reversed(self._entries))
            for name, entry in self._entries.items():
                if self._mesh_bytes <= self.mesh_limit or name is newest:
                    break
                self._mesh_bytes -= entry.mesh_bytes
                entry.fields, entry.mesh_bytes = None, 0
        while self._shape_bytes > self.shape_limit and len(self._entries) > 1:
            self._drop(next(iter(self._entries)))


def _without_place(shape: TopoDS_Shape) -> tuple[TopoDS_Shape, np.ndarray | None]:
    """`shape` at no place, and the place as three rows of four; None for no place, or for one that is not a plain move."""
    location = shape.Location()
    if location.IsIdentity():
        return shape, None
    move = location.Transformation()
    if move.IsNegative() or abs(move.ScaleFactor() - 1.0) > 1e-12:
        return shape, None
    place = np.array([[move.Value(row, column) for column in (1, 2, 3, 4)] for row in (1, 2, 3)])
    return shape.Located(TopLoc_Location()), place


def _packed(mesh: MeshVertexData) -> dict[str, object]:
    return {name: np.array(value, dtype=_ARRAYS[name]) if name in _ARRAYS else value for name, value in mesh}


def _placed(fields: dict[str, object], place: np.ndarray | None) -> MeshVertexData:
    out = {}
    for name, value in fields.items():
        if name in _ARRAYS:
            if place is not None and len(value) and name in _POINTS + _DIRECTIONS:
                moved = value.reshape(-1, 3) @ place[:, :3].T
                if name in _POINTS:
                    moved += place[:, 3]
                value = moved.reshape(value.shape)
            value = value.tolist()
        out[name] = value
    return MeshVertexData.model_construct(**out)  # nothing to check: it was, before it was packed


def _digest(fields: dict[str, object]) -> bytes:
    digest = hashlib.blake2b(_RUN, digest_size=32)
    for name, value in fields.items():
        data = value.tobytes() if isinstance(value, np.ndarray) else repr(value).encode()
        digest.update(f"{name} {len(data)} ".encode())
        digest.update(data)
    return digest.digest()


def _key(digest: bytes, place: np.ndarray | None) -> str:
    placed = hashlib.blake2b(digest + (b"" if place is None else place.tobytes()), digest_size=18)
    return base64.urlsafe_b64encode(placed.digest()).decode()


def _bytes(fields: dict[str, object]) -> int:
    # What is no array is a list of short lists, words or flags.
    return sum(value.nbytes if isinstance(value, np.ndarray) else 120 * len(value) for value in fields.values())


def _shape_bytes(shape: TopoDS_Shape, triangles: int) -> int:
    total = 2000 + 60 * triangles  # OpenCASCADE keeps its triangles on the faces
    for kind in (TopAbs_FACE, TopAbs_EDGE):
        found = TopTools_IndexedMapOfShape()
        topexp.MapShapes(shape, kind, found)
        total += 1500 * found.Size()
    return total


_cache = MeshCache()
keyed_mesh = _cache.keyed_mesh
