import os
import subprocess
from pathlib import Path

from fastapi import Depends, FastAPI
from fastapi.middleware.gzip import GZipMiddleware
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox

from app import py_slvs_check

# Before the routers are imported: they import py_slvs, which fails outright when it is not installed at all.
py_slvs_check.log_if_not_patched()

from app.auth import verify_access  # noqa: E402
from app.document.router import router as document_router  # noqa: E402
from app.session_hooks import SessionHooks  # noqa: E402
from app.sketch.router import router as sketch_router  # noqa: E402
from app.slicer import engine as slicer_engine  # noqa: E402
from app.slicer.router import router as slicer_router  # noqa: E402

# Applied at the app level (not per-router) so every route - including
# /health - requires the API key. /health is included deliberately:
# Cloudflare Tunnel makes this container internet-reachable with no auth of
# its own, and there's no separate uptime-monitoring integration that needs
# unauthenticated access yet, so leaving a working, unauthenticated endpoint
# up would both contradict "every endpoint" and let any scanner confirm the
# server is alive. Note this doesn't cover the auto-generated /docs and
# /openapi.json routes - FastAPI wires those up outside the normal
# dependency system, so they stay reachable (schema only, no data).
# `verify_access` is the API key check, or a live-session view token on an allowlisted GET (app/view_tokens.py,
# docs/live-sessions-scope.md section 5). It has to be HERE, app-wide: a router-level token check would run after a key check
# that had already refused the token request.
app = FastAPI(dependencies=[Depends(verify_access)])
# A part's mesh is plain JSON with full-precision floats (12.6 MB for a 33,000-triangle imported part, 2.1 MB gzipped, 0.25 s): compress anything over 1 KB
# for a client that asks (dart:io's HttpClient does by default and decodes it itself). Nothing here streams.
app.add_middleware(GZipMiddleware, minimum_size=1024, compresslevel=5)
# The document revision header and the per-session lock that keeps an observer's read off a half-made edit (app/session_hooks.py).
app.add_middleware(SessionHooks)
app.include_router(sketch_router)
app.include_router(document_router)
app.include_router(slicer_router)

_REPO_ROOT = Path(__file__).resolve().parent.parent.parent


def _read_git_branch() -> str:
    # Read once at import time (like app.auth's API key), not per-request -
    # the branch a running server is on doesn't change without a restart,
    # so there's no reason to shell out to git on every /health call. Used
    # by the Server Management screen's status pane to show which branch
    # the backend it's actually talking to is running, without needing a
    # separate Termux RUN_COMMAND round trip just to read a git ref -
    # informational only, so any failure here (git missing, not a repo)
    # falls back to "unknown" rather than affecting startup at all.
    try:
        result = subprocess.run(
            ["git", "rev-parse", "--abbrev-ref", "HEAD"],
            cwd=_REPO_ROOT,
            capture_output=True,
            text=True,
            timeout=5,
            check=True,
        )
        return result.stdout.strip() or "unknown"
    except Exception:
        return "unknown"


_GIT_BRANCH = _read_git_branch()


# The extras reached through the front door (docs/one-server-scope.md section 4): the name in /health's `services`, and the switch that turns it on.
# Only docker-compose.example.yml, which starts the front door, passes the switches: a phone server never names a path that does not exist.
_EXTRA_SWITCHES = {"store": "DIDSA_STORAGE", "sessions": "DIDSA_SESSIONS", "browser": "DIDSA_BROWSER"}


# What this backend can do that an older one cannot, for a client that must know BEFORE it runs a plan (an imported AI zip's
# mates): `GET /health` lists them as `api_features`. An older backend has no such key at all. Add a name when behaviour a
# client depends on lands; never rename or remove one.
API_FEATURES = [
    "ai_plan.face_selector.normal",  # a mate reference's face_selector may carry `normal` (a sloped face)
    "ai_plan.mate_paths",  # a mate reference may be a path into a placed sub-assembly (`outer/inner`)
    "ai_plan.face_selector.nearest_body",  # face_selector without body_id picks the Body by `near` on a multi-body component
    "mate.status_near",  # a mate's status may be `near` (solved within tolerance), with `status_residual_mm` / `_deg`
    "boss.split_targets",  # a Boss target id also names the pieces its body was split into
    "view_tokens",  # live sessions: POST/DELETE /document/view-tokens, GET /document/view-state, X-View-Token on the glb
    "document_revision",  # every /document and /sketch response carries X-Document-Revision
    "glb.node_names",  # assembly-mesh.glb node extras carry `name` (the occurrence's display name)
    "feature.insert_before",  # create calls take `insert_before`: a feature made while rolled back goes in at the bar (spec 13)
    "occurrence_moves",  # POST /parts/{root}/occurrence-moves and its undo (spec 16)
    # The origin (docs/origin-scope.md section 4.2): PointRef.fixed_point "origin", AxisRef (fixed_axis | edge_ref | face_ref |
    # sketch_line_ref) for every axis field and a mate's axis_ref, Revolve `axis`, and the visibility's origin_item_ids.
    "origin.references",
    # docs/origin-scope.md section 5 (O2): every sketch's origin Point sits at the part origin projected onto its plane, and the sketch response's
    # `world_axis_lines` names a locked construction Line for every world axis parallel to the plane.
    "origin.sketch_axes",
    # docs/origin-scope.md section 7 (O3a): Measure takes `origin_item` (an Origin point, axis or plane) in place of a `subshape_ref`,
    # measured analytically, and answers `angle_degrees` when one side is an Origin axis or plane.
    "origin.measure",
    # docs/origin-scope.md section 8 (O4): `POST /document/parts/{id}/occurrences/{occ}/mate-to-origin` (three coincident Origin-plane mates,
    # atomic), and mate_suggest's axis kind (an `axis_ref` against a round face, circle or axis suggests Concentric).
    "origin.mates",
    # docs/extrude-scope.md: a wall from an open line (Extrude `thickness`), Extrude `direction_ref`, Extrude `end_type`, Sweep `thickness`.
    "extrude.open_wall",
    "extrude.direction",
    "extrude.end_conditions",
    "extrude.restore",  # PATCH `restore` on Extrude and Sweep, and Sweep's `warnings`
    "sweep.thin",
    # docs/3d-sketch-scope.md: `/sketch-3d-features`, and `sketch_3d_ref` wherever an axis or a point is taken, `sketch_3d_line_id` in a path.
    "sketch_3d",
    "plane.sketch_3d_line",  # a Create Plane takes `sketch_3d_line_ref` with `sketch_3d_point_ref`: square to a 3D sketch's line at one of its ends
    "convert.sketch_3d",  # convert-entities/sketch takes a 3D sketch as its source (its points, `origin` and lines)
    "glb.sketches",  # assembly-mesh.glb takes `include_sketches`: the lines of every Part's sketches, so a Part without a Body can be shown
    # The same in an AI plan's steps: `thickness` / `thickness_direction` (extrude, revolve, sweep), extrude `draft_angle` / `draft_outward`,
    # `end_type` "through_all" / `end_side`, and `direction`.
    "ai_plan.thin_wall",
    "ai_plan.draft",
    "ai_plan.through_all",
    "ai_plan.direction",
    "ai_plan.sketch_3d",  # an AI plan's `sketch_3d` step, its `box_frame`, Sweep paths along its lines, and POST ai-sketch-3d-features
    # docs/slicer-worker-briefs.md, "Added by S1": `/slicer/files` makes a model of each solid of a STEP, IGES or .didsa file. Also without OrcaSlicer.
    "slicer.files",
    "slicer.join",  # "Added by S2": `/slicer/join` makes one model of several solids, joined where they touch
    "plane.square_to_line",  # a Create Plane of type `square_to_line`: along a line, arc, spline, edge or curve, through a point or at a place
    "plane.extent",  # a Create Plane has an `extent`, the size it is drawn and picked at; PATCH takes it, or `fit_extent`
    # docs/wrap-worker-briefs.md: `/wrap-features` (a sketch laid on a cylinder, cone, sphere or ring), and the face unrolled for a sketch.
    "sketch.wrap",
    "visibility.bodies",  # PATCH visibility takes `body_ids`: one Body of a Feature that made several; `hidden_body_ids` in the answers
    "mesh.changed",  # POST /parts/{id}/mesh: only the meshes whose `mesh_key` is not in `known`
    "fabrications",  # docs/fabrications-worker-briefs.md: `/fabrication-features`, frames of sections along lines; `name` on each body of a mesh
    "cut_list",  # docs/fabrications-worker-briefs.md: POST /document/parts/{id}/cut-list and cut-list.csv; `item` of a fabrication's members
    "sections",  # docs/fabrications-worker-briefs.md: GET /document/sections, the section catalogue and the materials it is sold in
    "sections.own",  # docs/fabrications-worker-briefs.md, brief F: POST /document/sections/from-sketch and /from-plan; /sections/outline takes `own`
    "ai_plan.fabrication",  # an AI plan's `fabrication` step, `<local_id>/<point>-<point>` as a body, and POST ai-fabrication-features
]


@app.get("/health")
def health() -> dict:
    box = BRepPrimAPI_MakeBox(10.0, 10.0, 10.0).Shape()
    body = {"status": "ok", "occt_shape_valid": not box.IsNull(), "git_branch": _GIT_BRANCH, "api_features": API_FEATURES}
    if slicer_engine.find():  # OrcaSlicer is in this image (docs/slicer-scope.md); without it every /slicer address but /slicer/info answers 503
        body["api_features"] = [*body["api_features"], "slicer", "slicer.send", "slicer.background", "slicer.model_files", "slicer.settings", "slicer.custom"]
        # slicer.send: bodies to models, Arrange, ways up. slicer.background: jobs that give way, and Hurry. slicer.model_files: a model can be fetched again.
        # slicer.settings: `more` in the defaults. slicer.custom: printers and filaments of the user's own
    # The project store (`project-store/`, docs/shared-storage-scope.md) is a different service; the backend only says where it
    # is, when told (PROJECT_STORE_URL: its public address, never its key). It never reads or writes a project file itself.
    store_url = os.environ.get("PROJECT_STORE_URL", "").strip()
    if store_url:
        body["project_store"] = store_url
        body["api_features"] = [*body["api_features"], "project_store"]
    # The live-session hub (`session-hub/`, docs/live-sessions-scope.md section 6), the same way: its public wss:// address, never its key.
    hub_url = os.environ.get("SESSION_HUB_URL", "").strip()
    if hub_url:
        body["session_hub"] = hub_url
        body["api_features"] = [*body["api_features"], "session_hub"]
    # Paths on this same address, for the extras that are on. A new field: an app saves what `project_store` and `session_hub` say as whole addresses.
    body["services"] = {name: f"/{name}" for name, switch in _EXTRA_SWITCHES.items() if os.environ.get(switch) == "on"}
    return body
