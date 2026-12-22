"""The plain-data half of `app.document.mesh` - `MeshQuality`/`Triangle`/
`MeshData` have zero OCCT dependency of their own (only `tessellate_shape`
and its helpers, which stay in `mesh.py`, actually touch pythonocc-core).
Split out so anything that only needs the *data shape* (e.g.
`app.document.mesh_export`'s hand-rolled STL/OBJ/glb encoders, and their
tests) can import it without dragging in OCC.Core, which has no install in
this project's sandbox - `mesh.py` re-exports these same names unchanged,
so every existing `from app.document.mesh import MeshData` call site keeps
working exactly as before.
"""

from dataclasses import dataclass, field


@dataclass
class MeshQuality:
    """Real OCCT tessellation tolerance controls, not a fake wrapper:
    `linear_deflection` and `angular_deflection` are passed straight
    through to BRepMesh_IncrementalMesh. Defaults are deliberately coarse
    (large deflection = fewer triangles) since the Pi 5 is the target
    deployment hardware for this stage's viewport, but every caller can
    override them per-shape."""

    linear_deflection: float = 0.5
    angular_deflection: float = 0.5


DEFAULT_MESH_QUALITY = MeshQuality()

# Polygon Resolution slider (client: hamburger menu > View > Polygon
# Resolution, same bottom-sheet-slider UX as Body Transparency): the
# client's own `quality` (0.0 = coarsest/fewest triangles, 1.0 = finest/
# most) maps onto both deflection tolerances via straight-line
# interpolation between these two bounds. Chosen so `quality=0.5` lands
# exactly on `DEFAULT_MESH_QUALITY`'s own 0.5/0.5 (symmetric bounds around
# that midpoint), so the slider's own default position reproduces every
# existing caller's un-parameterized tessellation byte-for-byte, and so
# `GET /parts/{id}/mesh`'s `quality` query param can stay optional
# (`None` = `DEFAULT_MESH_QUALITY`, completely unparameterized, for every
# existing/test call site that never passes it at all).
#
# The finest bound is deliberately conservative, not "as fine as OCCT
# allows" - `MeshQuality`'s own docstring already flags the Pi 5 as this
# viewport's target deployment hardware, and a too-fine deflection on a
# complex part multiplies both tessellation time and (per
# `client/lib/viewport3d/mesh_geometry.dart`'s own flat, unwelded
# triangle-soup convention - 3 fresh vertices per triangle, no sharing)
# the vertex/index buffer size the client has to upload to the GPU every
# time the mesh changes.
_FINEST_DEFLECTION = 0.1
_COARSEST_DEFLECTION = 0.9


def mesh_quality_from_slider(quality: float) -> MeshQuality:
    """`quality` (see this module's own `_FINEST_DEFLECTION`/
    `_COARSEST_DEFLECTION` doc comment) -> the `MeshQuality` it maps to -
    the same linear_deflection value used for both tolerances, since a
    curved surface's own triangle count is driven by both together and
    the client's slider only exposes one combined "resolution" knob, not
    two independent ones. Callers are expected to clamp `quality` to
    [0, 1] themselves (`GET /parts/{id}/mesh`'s own `Query(ge=0.0,
    le=1.0)` does) - this does not re-clamp, so an out-of-range input
    extrapolates past the two named bounds rather than silently clipping."""
    deflection = _COARSEST_DEFLECTION - quality * (_COARSEST_DEFLECTION - _FINEST_DEFLECTION)
    return MeshQuality(linear_deflection=deflection, angular_deflection=deflection)


@dataclass
class Triangle:
    """Indices into a MeshData's `vertices`/`normals` lists, one flat
    (face-normal, not vertex-averaged) normal per triangle - matches what
    BRepMesh_IncrementalMesh actually produces per-face, with no smoothing
    step added on top."""

    a: int
    b: int
    c: int


@dataclass
class BodyTopology:
    """VR Measure tool: one Body's own edge / vertex / face-boundary data,
    kept per Body (not merged flat like `triangles`) so `assembly-mesh.glb`
    can name each edge and vertex by a real `SubShapeRef{body_id,
    shape_type, index}`. `edge_ref_indices[dense_edge_id]` is that edge's
    `SubShapeRef.index` - the raw 0-based `TopTools_IndexedMapOfShape`
    position `app.document.extrude.resolve_subshape_from_bodies` resolves
    against. `edge_ids` (the dense, degenerate-skipping drawing ids) are NOT
    that index: a Body with a degenerate edge (a cone apex, a sphere pole)
    has dense ids shifted down from the raw ones past the degenerate edge, so
    a client must never send a dense id as a SubShapeRef index."""

    edges: list[float] = field(default_factory=list)
    edge_ids: list[int] = field(default_factory=list)
    edge_ref_indices: list[int] = field(default_factory=list)
    topology_vertices: list[tuple[float, float, float]] = field(default_factory=list)
    topology_vertex_ids: list[int] = field(default_factory=list)
    face_edge_ids: list[list[int]] = field(default_factory=list)
    # VR Mates tool: what a mate can use each one as. `edge_kinds[dense_edge_id]` is "line" / "circle" / "other"
    # (a mate needs a straight or circular edge: `assembly_solver._resolve_local_geometry`), `face_kinds[face_id]`
    # is "plane" / "cylinder" / "other" (likewise), so a client only offers what the solver can use.
    edge_kinds: list[str] = field(default_factory=list)
    face_kinds: list[str] = field(default_factory=list)


@dataclass
class MeshData:
    vertices: list[tuple[float, float, float]] = field(default_factory=list)
    normals: list[tuple[float, float, float]] = field(default_factory=list)
    triangles: list[Triangle] = field(default_factory=list)
    # Stage 11: flat [x1,y1,z1, x2,y2,z2, ...] polyline segments, one run per
    # OCCT edge - straight edges collapse to a single segment, curved edges
    # subdivide per EDGE_CHORD_HEIGHT_TOLERANCE. Independent of `triangles`;
    # never derived from the mesh's own triangle edges.
    edges: list[float] = field(default_factory=list)
    # Stage 23: stable per-triangle face id (dense, TopExp_Explorer face
    # order), parallel to `triangles` - one entry per triangle, all
    # triangles from the same OCCT face share an id. Foundation for the 3D
    # viewport's face hit-testing/selection; only stable within one
    # response, since the underlying shape is rebuilt from scratch on every
    # request (see app.document.router.get_part_mesh).
    face_ids: list[int] = field(default_factory=list)
    # Stage 23: stable per-segment edge id, parallel to `edges` divided into
    # 6-float segments (one id per segment) - every segment sampled from the
    # same OCCT edge shares an id, dense over edges that actually emit
    # segments (a degenerate edge contributes none, so it never consumes an
    # id). Same per-request-only stability caveat as `face_ids`.
    edge_ids: list[int] = field(default_factory=list)
    # Stage 23: real OCCT topology vertices - the points where 2+ edges
    # meet - distinct from the flat triangle-soup `vertices` above, which
    # has no topology (every triangle owns 3 fresh, unshared vertices, so a
    # nearest-mesh-vertex hit-test could land on a tessellation seam that
    # isn't a real corner). `topology_vertex_ids` is its parallel dense id
    # list, same per-request-only stability caveat as `face_ids`/`edge_ids`.
    topology_vertices: list[tuple[float, float, float]] = field(default_factory=list)
    topology_vertex_ids: list[int] = field(default_factory=list)
    # Fillet follow-up: per-face boundary edge ids ("tap a face to select
    # all its edges" for Fillet) - dense, one entry per face in the same
    # `TopExp_Explorer(shape, TopAbs_FACE)` order `face_ids` is assigned in
    # (every face gets an entry, even one with no triangulation), each a
    # sorted list of the same dense edge ids `edge_ids` uses (degenerate
    # edges never appear, same skip `_extract_edges` already applies).
    face_edge_ids: list[list[int]] = field(default_factory=list)
    # Bug fix (on-device feedback: "create plane"/"new sketch on face" are
    # offered for a curved face, which can't actually be used with either -
    # both require a planar face, see app.document.create_plane's own
    # `_resolve_planar_face`): per-face planarity, dense one entry per face
    # in the same `face_ids`/`face_edge_ids` order, so the client can gate
    # its own face-selection context menu on this instead of only finding
    # out via a rejected `non_planar_reference` request after the fact.
    face_is_planar: list[bool] = field(default_factory=list)
    # `assembly-mesh.glb?include_hidden_bodies=true`: the Bodies in this mesh that Hide / Show hides (they are otherwise
    # left out of it). Empty everywhere else.
    hidden_body_ids: list[str] = field(default_factory=list)
    # Milestone 4 (VR assembly tools): stable per-triangle Body id, parallel
    # to `triangles`/`face_ids` - only ever set by `app.document.router.
    # _merged_body_mesh_data` when it flattens several Bodies' own MeshData
    # into one (assembly-mesh.glb's per-Part geometry), never by
    # `tessellate_shape` itself (which tessellates a single already-known
    # shape with no body_id of its own to stamp). `face_ids` is left
    # un-offset across that merge (still each Body's own dense 0-based
    # `TopExp_Explorer` order) precisely so `(body_ids[i], face_ids[i])`
    # reproduces a real `SubShapeRef{body_id, shape_type: FACE, index}` -
    # offsetting it the way `triangles`' own vertex indices are offset would
    # break that. `GET /parts/{id}/mesh`'s per-Body `BodyMeshResponse`s never
    # need this - each response is already scoped to one Body.
    body_ids: list[str] = field(default_factory=list)
    # VR Measure tool: `tessellate_shape` fills this, `edge_ids`' dense id ->
    # `SubShapeRef.index` lookup (see `BodyTopology`'s docstring). Empty when
    # the edges are the synthesized mesh-triangle wireframe (an
    # ImportFeature's mesh-format Body has no real B-rep edges to name).
    edge_ref_indices: list[int] = field(default_factory=list)
    edge_kinds: list[str] = field(default_factory=list) # dense edge id -> "line" / "circle" / "other"
    face_kinds: list[str] = field(default_factory=list) # face id -> "plane" / "cylinder" / "other"
    # VR Measure tool: per-Body edge/vertex/face-boundary data, only ever set
    # by `app.document.router._merged_body_mesh_data` (like `body_ids`), for
    # `assembly-mesh.glb`'s per-primitive `topology` extras.
    body_topology: dict[str, BodyTopology] = field(default_factory=dict)


def synthesize_wireframe_edges_from_triangles(mesh: MeshData) -> tuple[list[float], list[int]]:
    """On-device feedback: a shape with a triangulation but no real B-rep
    edge topology at all (an `ImportFeature`'s own mesh-format Body - see
    `app.document.import_geometry._shape_from_mesh_data` - a bare,
    surface-less face has zero `TopoDS_Edge`s to walk) rendered with no
    wireframe whatsoever in any render mode, since `app.document.mesh.
    _extract_edges` only ever samples real OCCT curves and had nothing to
    sample. `app.document.mesh.tessellate_shape` falls back to this
    whenever that real-edge extraction comes back empty (only reachable
    for exactly this kind of shape - every other Feature's own OCCT-
    constructed geometry always has real edges) - each triangle's own 3
    sides become one segment apiece, giving the client's existing edge-
    rendering pipeline something to draw.

    Deliberately not deduplicated across triangles that share a side (this
    bare mesh has no other topology to look a shared side up by) - two
    triangles sharing an edge draw over the same segment twice, which is
    harmless for a wireframe overlay. One dense edge id per triangle (not
    per side) is enough for this to slot into the same `edges`/`edge_ids`
    parallel-array shape every other consumer already expects; nothing
    downstream keys `ImportFeature` edges by individual side anyway."""
    edges: list[float] = []
    edge_ids: list[int] = []
    for i, triangle in enumerate(mesh.triangles):
        a, b, c = mesh.vertices[triangle.a], mesh.vertices[triangle.b], mesh.vertices[triangle.c]
        for p1, p2 in ((a, b), (b, c), (c, a)):
            edges.extend([p1[0], p1[1], p1[2], p2[0], p2[1], p2[2]])
            edge_ids.append(i)
    return edges, edge_ids
