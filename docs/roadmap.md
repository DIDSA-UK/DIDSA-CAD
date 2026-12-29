# DIDSA-CAD Roadmap — Open Work

This tracks outstanding, not-yet-resolved work only. For project history and
everything already shipped/fixed, see `docs/status.md`. For the original
project spec, see `docs/project-brief.md`.

**Planning or building something new? Follow `docs/how-we-build.md`.**

---

## Bug report, 29 Dec 2026

Three sessions to run, one after another: A, hide one body of a feature; B, 3D sketch lines and points for New Plane and for 2D sketches (now a 404); C, planes made with New Plane at a size that suits the part, with handles. `docs/bug-report-2026-12-29-worker-briefs.md`. The other six findings are fixed.

---

## 3D sketches and Fabrications

**3D sketch: built and merged 29 Dec 2026, in the app and VR; the owner is testing it and is "generally happy" (29 Dec):** `docs/3d-sketch-scope.md`, `docs/3d-sketch-worker-briefs.md`. **Then Fabrications** (weldments), only after the owner has tried the 3D sketch on devices: `docs/fabrications-scope.md`,
`docs/fabrications-worker-briefs.md`. What others do, the trials and the owner's decisions: `docs/fabrications-investigation.md`.

Later, not in either plan:
- **Bodies to parts and back,** for any bodies: "Send out as parts" (each different piece becomes one part file, placed as many times as it occurs, in a new assembly) and "Bring in as a body". To decide: whether a sent-out part stays linked. Investigation 4.3.
- T-slot, timber, Japanese and Australian sections; weld symbols; notch templates to wrap round a tube; arcs and splines in 3D sketches.
- **Open from the 3D sketch, for the owner:** points from a PLY file (CSV is built); a plane square to a sloping 3D line, for a tube's profile. What the review left: the briefs, "Whole-plan review".

---

## Gear design tool

Full scope in `docs/gear-design/` (`README.md` is the index - start
there; `00-conventions.md` holds shared decisions every workstream needs;
one file per workstream after that, split specifically so a future
implementation session only needs to read the one workstream file it's
building, not one large combined doc). A new "Gear Design" entry point
(alongside the existing "3D Part Design"/"2D Drawing" tiles on
`ToolChooserScreen`) for parametric external, internal, rack-and-pinion,
helical, herringbone, compound, planetary, and straight bevel gears, plus
a general Loft feature. **Backend/API essentially complete**: Workstreams
1-5, 10, 11 done (gear math core, `GearFeature`, `RackFeature`, helical/
herringbone + `LoftFeature`, `GearChainFeature`/`PlanetaryGearFeature`/
`GearGroup`, `BevelGearFeature`, `BevelPairFeature`), plus a scoped-down
v1 entry screen/preview (Workstream 8, external/internal/rack only). Only
Workstream 9 (client-local presets) remains in this doc set. Key
decisions: gears are procedural Features (parameters -> solid), never a
DXF-round-trip or constraint-solved Sketch entities (`Spline`'s real
`py-slvs` solver backing makes it unsuitable for hundreds of involute-
curve points per gear); multi-gear systems (`GearChainFeature`/
`PlanetaryGearFeature`/`BevelPairFeature`) are each one live, re-derivable
Feature, mirroring Pattern/Mirror's existing "one Feature, many realized
Bodies" pattern, not a one-shot generator. Compound-gear geometry and
straight bevel gears were both pulled into v1 scope deliberately (the two
highest-risk items in the whole project) rather than deferred, and both
are now live; spiral/Zerol bevel gear/pair are scoped
(`docs/gear-design/12-spiral-bevel-gear.md`/`13-spiral-bevel-pair.md`) and
the single-gear half is now real, shipped code too. Three spikes ran first
(2026-08-21, Spike A, then Spike B, then Spike C). Spike A: NO-GO on the
originally proposed construction being conjugate "by construction" the way
Tredgold is for straight bevel - a corrected construction exists and is
close, but leaves a real residual. Spike B root-caused the two breakdowns
Spike A left uncharacterized, and found **neither is the flank-fold/
surface-quality risk both docs originally worried about** -
`_flank_fold_warning` never fires in either case, at any angle tested. The
high-spiral-angle breakdown is a fixed meshing-phase-convention artifact
(the same `±π/2` positioning constant calibrated for straight bevel, now
proven - not just suspected - to drift into a wrong-tooth alignment past a
geometry-dependent spiral angle; directly fixable by a small phase
correction, confirmed by direct recovery) - **a pairing-only concern**. The
extreme-tooth-count-ratio breakdown turned out to be an unrelated,
pre-existing defect in the existing straight-bevel profile-shift/solid-
assembly pipeline, not caused by or specific to spiral bevel at all - a
straight-bevel pairing-system bug this session surfaced and has since
fixed. Spike C designed and validated the two concrete pieces Spike B left
open: (1) a real per-build coarse-grid-plus-golden-section-refine phase
search (pairing-only), reliably recovering a good alignment across both
tooth-count ratios/both hands/a beta range spanning smooth through
notch-adjacent (a 96% overlap reduction at the one genuinely bad case
found) - **GO**, with a real, flagged cost risk (up to several minutes per
pair) concentrated exactly near the notch, where it matters most; and (2)
the calibrated tangential margin proxy Spike A/B's own numbers seemed to
require - which broader tooth-count-ratio testing found **isn't actually
needed**: the residual both prior spikes measured turns out to be mostly a
pre-existing, non-spiral structural property of equal-tooth-count Tredgold
pairs (a single balanced profile-shift correction can't resolve both
mating directions when the two members are identical), not a genuine
spiral effect - once tested on a resolvable tooth-count ratio, real
measured overlap is exactly zero across the whole spiral-angle range
tested, and the existing radial mesh-margin system, unchanged, already
predicts it correctly.

**Real implementation then landed for the single-gear half**:
`BevelGearFeature.spiral_angle_degrees`/`spiral_hand`, built directly
against the three spikes' own findings above, not a re-derivation -
`app.document.bevel_math.bevel_tooth_flank_sections` (the N-section,
default-3, layered-per-radius-rotation construction Spike A's own §2
corrected, reduces bit-for-bit to the existing straight-bevel case at
`spiral_angle_degrees=0.0`), a real N-section OCCT construction path in
`app.document.bevel._assemble_gear_solid` (reusing every existing flank/
tip-land/root-land/end-cap/sewing/validation helper unchanged, `ruled=False`
+ `CheckCompatibility(False)` per `gear.py`'s own established large-twist
fix), and `BevelDesignScreen`'s "Spiral" toggle on the client. Spike C's
own meshing-phase search was deliberately **not** part of this - it's a
pairing-only concern with no counterpart for a standalone gear.

**Real `BevelPairFeature` spiral-variant implementation has since landed
too** (the workstream that needed Spike C's own phase search): `BevelPair
Feature.spiral_angle_degrees` (pair-level shared - both members physically
mesh at one spiral trace) and `BevelPairMemberSpec.spiral_hand` (per-member,
so a real hand-of-spiral mismatch is representable and warned about); a real
`app.document.bevel_pair._search_meshing_phase` implementing Spike C's own
coarse-grid-plus-golden-section design, gated by the negative/`None`-overlap
guard and a marginal-solid pre-check that same spike called for; the
existing radial mesh-margin system reused completely unchanged, confirming
Spike C's own "no new tangential margin proxy needed" conclusion against
the real, committed code, not just a scratch harness; a dedicated, raised
client request timeout (`ApiConfig.spiralBevelPairRequestTimeout`) sized
against Spike C's own real per-trial cost numbers; and `BevelDesignScreen`'s
Bevel Pair mode gaining a shared "Spiral" toggle plus a per-member "Hand of
spiral" picker. Hypoid bevel remains the one thing still fully unscoped.
DXF import/export was originally scoped here too but has since moved to its
own doc set (`docs/dxf-io/`) - see the entry below.

## Slicer (3D printing)

**Built 23 and 24 Dec 2026, stages 0 to 5; nothing made by the app has been printed yet.** The Slicer tile turns a model into G-code: OrcaSlicer, run by the CAD backend, when a server is
connected, and Kiri:Moto (MIT) inside the app when not, so no AGPL code is in the app. One screen: several parts on the plate, a print time slider, coloured warnings, all settings, layer preview, "Send to slicer..." from the Part screen and
the mesh viewer, printers and filaments of your own, and an AI hand-off for settings. Scopes: `docs/slicer-scope.md`, and `docs/slicer-ux-scope.md` for the plate. Everything about the building, the review and **what the owner still has to
check**: `docs/slicer-worker-briefs.md`.

**First:** prints, a phone, the Pi and Windows (the owner's list there). Limits and ladders are guesses until then.

**Left for later,** none started:

- **More printers offline:** only the Ender-3 V2 Neo has a profile. A dozen popular ones once it has printed well.
- **Orca on a phone's own server (Termux),** session T: needs the owner's phone.
- **OctoPrint and Klipper,** Bambu Lab printers' own files, 3MF, DIDSA VR, settings for each part, a countdown for a running print, "How did it go?".
- **Small things left out:** shading an overhang, turning the view to a warning's part, recent files under Add part, a yellow note on small holes.
- **iPhone:** the hidden page of the offline slicer has only one of its two locks there. Add the second before a build is released.

## One server

**Built 23 Dec 2026 in DIDSA CAD, DIDSA VR and the server:** `docs/one-server-scope.md`. One address and, by default, one key for the CAD backend, project
store, session hub and browser relay, with only the CAD backend on unless the others are asked for in `.env`. The apps find what is on by themselves, and a button moves projects to the one address.
It runs on the owner's Raspberry Pi; no phone or headset has used it there yet.

**Left for later:** take the old ports 8100, 8200 and 8300 out of the example once the owner's devices have moved (OS-3); managing the server from the app (put off by the owner, section 10).

## AI Modelling

Full scope in `docs/ai-modelling/` (`README.md` is the index - start
there; `00-conventions.md` holds shared decisions every workstream needs;
one file per workstream after that, mirroring `docs/gear-design/`'s own
per-workstream split). A new "AI Modelling" entry point (alongside the
existing "3D Part Design"/"2D Drawing"/"Gear Design" tiles on
`ToolChooserScreen`) - a user describes a part in plain English, an LLM
asks clarifying questions to scope it, then a client-side translator turns
the resulting structured plan into a real Feature-tree part via this
app's own Sketch/Feature API. **Status: all eleven planned workstreams are built** (see `README.md`'s
own delivery-order table) - every step kind except `gear_request`
(detected and surfaced, not auto-executed - a real, deliberate gap, see
`04-translator-and-execution.md`'s "Real scope of `gear_request`
handling") goes from a plain-English request, or an attached hand-sketch/
drawing photo, to a real Feature-tree part. The `gear_request` full
hand-off remains, per that same table. First real on-device feedback
round (2026-09-01, `docs/status.md`) fixed three concrete bugs (attached-
photo EXIF orientation not baked into pixel data before display/vision
call; the system prompt never told the LLM each fixed plane's actual
local-to-world axis mapping, so a second Sketch on a different plane could
land mirrored/offset relative to a first one built on another plane -
including this app's own intentional XZ chirality flip, which a generic
CAD-convention guess gets backwards; the image-extraction prompt not
asking for edge-anchored, view-to-view-correlated positions - and added a
plain-text-units instruction after a provider emitted LaTeX into a chat
view that only renders plain text) - see that entry for the on-device
verification gap this session couldn't close (no Flutter toolchain
available).
Key decisions: client-direct (Flutter calls the chosen AI provider - local
or cloud - directly; no new backend AI-brokering endpoint), a structured
JSON plan + deterministic client-side translator rather than freeform
LLM tool-calling against the live API, one new backend addition only (a
stateless dry-run plan-validation endpoint reusing every existing Feature
type's own `resolve_X` functions, never persisting anything), and a
provider abstraction unifying local + OpenAI cloud on the OpenAI-
compatible chat-completions wire shape with a separate Anthropic adapter.
Composes only from Sketch's existing entity types and a subset of
existing Feature types (gear-shaped requests route to the Gear Design
screens instead of freeform generation); reverse-engineering a photo of a
real physical object (rather than a hand sketch/engineering drawing) stays
a non-goal.

**Fillet/Chamfer edge selection had a real gap - single-arbitrary-edge
targeting - closed 2026-09-01 (`docs/ai-modelling/12-provenance-edge-
selectors.md`, built).** `03-structured-plan-schema.md`'s original four
selectors (`top_face_edges`/`bottom_face_edges`/`vertical_edges`/
`all_edges_of_face_at_position: <cardinal direction>`) are geometric
heuristics with no way to express "just this one edge" or "just this one
corner" - real on-device testing hit this ceiling. Two new selectors,
`edge_from_sketch_point`/`edge_from_sketch_line`, now resolve a specific
single edge by sketch-entity lineage instead (OCCT shape-history via
`.Generated()`/`.Modified()`, the same idiom `app.document.gear`'s own
root-fillet code already used) - `edge_from_sketch_point` (a corner) works
uniformly on Extrude/Revolve/Sweep with no known failure case;
`edge_from_sketch_line` (a specific straight edge, near or far side) works
the same way except a full-360° Revolve's own radially-oriented edges,
which fail closed rather than guess. Real, disclosed remaining gaps: only
a single-profile Boss with no `target_body_ids` (a fuse/cut/MultiProfile
rebuilds topology in a way the cached indices wouldn't survive);
`sketch_rectangle`/`sketch_polygon`/`sketch_slot` shorthands have no
addressable internal Lines for `edge_from_sketch_line` to name (only their
corner points, which `edge_from_sketch_point` already covers fine); the
mixed Line/Arc/Spline wire path and curved Sweep paths are unconfirmed.
Still real, not-yet-scoped follow-on payoff: the identical mechanism could
unlock `PatternDirectionStep`/`PatternAxisStep`'s own already-documented
"same problem" gap, and a `face_from_sketch_entity` counterpart could
unlock `CreatePlaneStep`'s currently-excluded `OFFSET_FACE`/etc. plane
types - neither designed or built here.

## Analysis tools

- **Measure tool.** Not yet scoped in detail - needs its own design pass
  (what can be measured: distance, angle, radius, between which entity
  types, etc.).
- **Sectioning tool.** Not yet scoped in detail - needs its own design
  pass (single vs. multiple section planes, planar vs. offset/stepped
  sections, a live/interactive cutaway vs. a static section view, and
  whether it also supports measuring/dimensioning the cut face).
- **Centre of gravity (CofG)** calculation for parts/assemblies.
- **Basic static stress analysis.**

## MBD part-data compliance

- **Part data to support MBD (model-based definition) and comply with the
  project's STEP MBD policy.** Fields needed on a part: material, part
  number, description, supplier, supplier part number, mass (with a
  checkbox to override the calculated-from-volume value when the user
  wants to enter a known mass instead), volume (calculated), surface area
  (calculated), and pattern features/bodies (so patterned instances carry
  the same part data as their source).
- **Hole tool** covering common standards and sizes: screw clearance
  holes, tap drills, and common drill sizes - selectable from a standard
  table rather than typed in as a raw diameter.
- **Material database** so a part's material can be populated easily from
  a picklist, with dependent metrics cascading automatically from the
  chosen material: density, stress data, colour, texture, etc.

## Sketcher tuning package

Notes from an original scoping pass on sketcher UX (selection/drag
interaction, constraint feedback, 3D context while sketching, drawing
tools, overall feel) - engineering breakdown in
`docs/sketcher-overhaul-scope.md` Phases 1-6, narrative history in
`docs/status.md`. Essentially all of it has shipped, including the
package's last deferred item (Polygon vertex-drag reinterpreted as a
circumradius-dimension edit, the on-device-feedback fixes that
followed it, a further round removing the broken 3D backdrop, adding
New Sketch on Face, and reworking the sketch-start camera sequence,
and Phase 11's trim/extend tool - see `docs/status.md`'s 2026-07-14
entries) - with one real gap confirmed by a direct code audit:

- **Phase 5's reference-axis alignment was never built.** Picking a
  line/edge as an aligning feature to set a new sketch's Y-axis (the
  "when creating the sketch, a line or edge can optionally be selected
  as an aligning feature" ask) has no implementation anywhere - only
  the discrete flip/90°-rotate half of Phase 5 ever shipped. Not
  scoped in detail yet.
- **The structural UX rethink was decided and is mostly shipped** -
  `docs/sketcher-restructure-plan.md` (2026-07-16) adopted an in-process
  FFI SolveSpace solver (`client/lib/sketch/local_solver/`) over the
  client-side-reimplementation idea `docs/sketcher-architecture-ux-scoping.md`
  (2026-07-15) had considered and rejected. `updatePointDrag`'s mid-drag
  reflow already tries it before falling back to the network path;
  `updateLineDrag` got the same treatment in `docs/status.md`'s 2026-07-21
  session. **Open sub-item found along the way**: a Horizontal/Vertical
  Constraint between two simultaneously-anchored Points, combined with any
  other Constraint reaching from one of them to a free Point, can make the
  native solver silently move an "anchored" Point - worked around with a
  drift-detection fallback (see that entry), but not yet root-caused at the
  FFI/SLVS level. **Correction to an earlier version of this entry**: Phase 2
  (plane-embedded 3D sketching/Orbit View) is *not* still unstarted - direct
  verification found it already shipped and essentially complete (nearly
  every draw tool, Dimensions, Trim/Extend, and drag mode all already work
  embedded in the 3D viewport; only the Text tool is deliberately excluded) -
  see `docs/status.md`'s 2026-07-17 P1-P10+ entries, which an earlier
  research pass in this same session missed. Phase 3 (Slot's real backend
  entity) shipped in the 2026-07-22 session below - Phase 4 (scoped/partial
  re-solve) is still genuinely not started.
- **Drag/solve rebuilt on closed-form geometry for Polygon/Slot** (2026-07-22
  session, see `docs/status.md`) - the redundant-constraint-chain approach
  above (Phase 1's FFI solver) is no longer how these two shapes drag at
  all; a formula has exactly one answer, so it eliminates the wrong-root
  class of bug for them entirely rather than reactively guarding against
  it. Real follow-ups from that pass, not silently dropped:
  - **Bisection/sub-step retry** for the *general* solver path (arbitrary
    hand-built constraint combinations, and a Polygon/Slot's own remnants
    once trimmed) - when a direct local solve fails a guard, retry via
    halving sub-steps between the last known-good position and the target
    instead of falling straight through to the throttled network path.
  - **Port `solver.py`'s `_fix_circle_cardinal_point_signs`** (detect a
    discrete mirror-flip root, correct it with a direct reflection through
    the known-good axis instead of rejecting outright) to the client's
    local solver, where it's confirmed not yet present - and extend the
    same detect-then-reflect shape to the general path's own Arc chord-side
    branch-flip guard, so a caught flip self-heals instead of just
    stalling.
  - **Ghost-preview drag** (decouple live rendering from the authoritative
    solve - a cheap kinematic preview every frame, one real solve at drop)
    for the general path specifically. No longer needed for Polygon/Slot
    (the closed-form path already removes the "wrong root flashing
    mid-drag" risk for those), so this is now polish, not a live-bug fix.
  - **Slot's own delete-cascade-with-undo** (multi-select delete cleanly
    removing a whole intact Slot, not leaving a dangling backend entity if
    only its Lines/Arcs happened to be in the selection) - `Polygon` needed
    this exact same follow-up fix after its own entity first landed
    ("select all > delete doesn't work on polygons, says constraint not
    found" - see `docs/status.md`); Slot hasn't gotten the equivalent pass
    yet.
  - **A Slot's arc-apex construction Points (2026-07-22 follow-up, see
    `docs/status.md`) don't auto-update on drag/resize** - deliberately
    unconstrained (no existing solver primitive expresses "stays
    diametrically opposite this Arc's own chord"), so once materialized
    they go stale if the Slot is later dragged/resized, unlike the
    centreline midpoint (which stays live via a real `AtMidpointConstraint`).
    Acceptable for v1 (a reference point the user places when needed, not
    something dragged independently), but worth a real fix - most likely by
    teaching the closed-form drag rebuild's own `_closedFormSlotGeometry` to
    also re-sync any materialized apex Points it finds, the same way it
    already re-syncs a/b/c/d.
  - **Residual-based redundancy verification** (`_residual_verified_
    convergence`/`_residualVerifiedConvergence`, 2026-07-22) only covers
    Distance/EqualLength/EqualRadius/Angle/Tangent/LineDistanceConstraint -
    a closed allowlist, deliberately (falls through to ordinary failure
    reporting rather than guess for any other type present). If a future
    on-device report surfaces the same "doubly-redundant but consistent"
    symptom involving a Parallel/Perpendicular/Coincident/Collinear/
    PointLineDistance/SplineTangent Constraint, that's the function to
    extend, following the exact same per-type residual-formula pattern.
- **Sketch dimension rendering/hit-testing has two independent
  implementations** (`sketch_canvas.dart` for the flat 2D canvas,
  `sketch_constraint_overlay.dart` for the 3D-embedded sketcher) that can
  drift out of sync - confirmed happened once already (the 2026-07-21
  dimension-overhaul session only fixed the 2D canvas; the 3D-embedded one,
  which is what `SketcherPreferences.defaultUse3DSketcher = true` actually
  shows by default, had the same bugs independently, plus one of its own -
  ported in the same day's follow-up session, see `docs/status.md`). Worth
  a future pass to unify the two into one shared implementation rather than
  two hand-kept-in-sync copies, if a third such divergence shows up.

## Text tool: 3D viewport, font selection, resizing, letter/line spacing

Full design pass in `docs/text-tool-3d-viewport-scope.md`. **Phase 1
shipped**: Text renders in the 3D-embedded ("Orbit View") sketcher and the
main Part viewport's reference-Sketch display (`sketchGeometry3DFrom`
gained real glyph-outline rendering - the actual gap
`SketchSpeedDial.restrictToEmbeddedTools` used to paper over by excluding
Text entirely, now removed); the font allowlist grew from 8 to 20
(Simple/Technical/Decorative registers, all still SIL OFL 1.1, all still
static single-weight files - deliberately excludes fonts that are now
variable-only upstream and connected-script/handwriting faces, both for
closed-profile risk reasons the scope doc's §2.2 explains); and Text
gained real corner (size, uniform-scale-about-center) and center
(position - its own existing anchor Point, just handled/rendered at the
bounding box's center) drag handles, in both the 2D canvas and the
3D-embedded viewport, via the app's existing tap-to-grab/tap-to-drop
drag-mode gesture, plus a transient construction-line bounding-box/
center-line/dimension overlay and a new pattern-bar-style `TextValueBar`
(replacing the old modal "Edit Text" dialog) with an expand-to-preview-
in-its-own-face font picker and a height-in-mm field that PATCHes the
same `size` the resize handle does. **Follow-up round**: all of the above
was already generic across the 2D canvas and 3D-embedded viewport, but
placing a Text left nothing selected, so none of it was ever reachable
without a manual select-then-ribbon-chip step - much easier to stumble
into on the 2D canvas than via a 3D ray-cast tap. Fixed at the root
(`_clickTextTool` now exits to Select mode, selects the new Text, and
opens `TextValueBar` immediately after placement - see scope doc §2.3's
own follow-up note), which also satisfies the separately-requested "send
the user straight to text edit after placing" behavior in one fix.

**Phase 2, not started**: letter spacing / line spacing. Genuinely new
backend work, and the one item with a real unconfirmed unknown - whether
`OCC.Core.Addons` exposes a font-metrics source (advance widths, line
height) for per-character/per-line layout, alongside `text_to_brep`/
`register_font`. Recommend checking this on-device before locking in
field names/schema shape, the same way the original Text-tool OCCT-
availability check was run before that work started. Multi-line content
entry (a prerequisite for line spacing to have anything to control) isn't
built yet either.

**Known follow-up, not yet done**: the 12 newly-added fonts have not been
run through a real on-device OCCT `text_to_brep` check (this project's
dev sandbox has never had `pythonocc-core` installed) - chosen
conservatively to manage that risk, and `test_stage19_text.py`'s existing
per-font parametrized test will exercise all 20 for real the next time
the full backend test suite runs somewhere `pythonocc-core` is actually
installed (this repo's own CI does, via the real Docker image).

## Standalone "2D Drawing" tool follow-ups

Thin v1 shipped 2026-07-21 (see `docs/status.md`): a bare, Part-free
`SketchScreen` reachable from a new `ToolChooserScreen` (between Connect and
the app's actual tools), with local file Save/Open via two new backend
endpoints (`GET`/`POST /sketch/sketches/{id}/export`, `.../import`, reusing
the Part-level native format's own `sketch_to_dict`/`sketch_from_dict`).
Deliberately deferred, not yet scoped in detail:

- **DXF import/export.** Now fully scoped (moved out of `docs/gear-design/`,
  which originally proposed it for a gear-round-trip workflow that's since
  been dropped - see `docs/dxf-io/README.md`). DXF-only, no DWG (no viable
  open-source writer/reader). Import lands as a positionable, constrainable
  "block" inside a Sketch (ghost geometry positioned by two real Points +
  a construction Line, not a plain numeric transform); export covers both
  a whole Sketch and any Body's own planar face, through one shared
  `ezdxf` writer. Not started - `docs/dxf-io/`'s own three workstream
  files are ready for implementation.
- **A "my drawings" list/browse feature.** No multi-document concept exists
  anywhere in the backend today (not even for Parts) - the current
  file-based Save/Open sidesteps needing one entirely. Would need either a
  real multi-document backend store or a client-side recent-files list at
  minimum.
- **Drafting fundamentals**: no units/scale, no layers, no sheets/paper
  size, no annotation beyond the existing Text entity - all absent, all
  real scope for a genuine floor-plan/drafting tool, not yet designed.

## Convert Entities / Offset Entities follow-ups

Both tools shipped (Convert Entities v1→v2, Offset Entities v1→v2 with
chain-aware corner-joining, curved-edge-to-Arc conversion - full history in
`docs/status.md`'s 2026-07-18 through 2026-07-21 entries). Known gaps left
deliberately unbuilt along the way, not yet scoped further:

- **A full circular Body edge (a real closed loop - both topological
  endpoints the same Body vertex) still 422s as `degenerate_edge`** before
  ever reaching curve-type detection, for both Convert Entities and Offset's
  body-edge picking. Real Circle extraction (as opposed to the now-shipped
  open-Arc case) is a separate, not-yet-built follow-up.
- **A converted circular edge's Arc centre Point is non-associative**
  (a plain `add_point`, not an external vertex reference) - unlike its
  start/end Points, it won't itself track a later change to the Body's
  shape. No existing mechanism pins a circular edge's own centre the way a
  vertex reference pins a corner; would need new backend design, not
  attempted.
- **Dragging a Convert-Entities-created (associative) Point visually works
  but snaps back on the next solve** - `dragTargetPointIdAt` has no
  exclusion for external-reference Points, the same inherited limitation
  every other pinned reference already has. Not fixed, not newly introduced.

## Reference drift / "potentially broken reference" health flag

**Status 2026-10-06: done for Sketch external references (including circle / arc centres) and for every other `SubShapeRef` consumer (Fillet, Chamfer, Create Plane, Pattern, Mirror, Shell, Delete / Move Face, ...); OCCT history lineage now covers vertices, edges and faces, and every in-place Body operation is hooked into the recorder.** A Sketch's `external_references` now carry a geometric
signature (position in the Body frame, valence, adjacent-face normals / kinds, incident-edge directions, Body diagonal) and an OCCT-history lineage, are re-validated on
every refresh, are re-found by signature / history when the index goes stale, and are flagged - never silently rebound - when they cannot be found unambiguously
(`has_lost_reference` plus `lost_reference_point_ids`, `moved_reference_point_ids`, `reference_reasons`; new `GET external-references`, `.../reattach`, `.../confirm` routes). The four
xfail probes pass. Design, tolerances, routes and what is still open (mates, history for edges / faces, a re-attach route for non-sketch Features): **`docs/reference-identity-design.md`**. The flat app makes referencing implicit (any select / draw tool aimed at a body corner, select aimed at an edge) and
shows the lost / "potentially moved" state on the sketch, in a banner with Fix / Keep, and in the feature tree. The text below is the original brainstorm and findings, kept for the reasoning.

User brainstorm (2026-07-31, prompted by the same day's three related bug
fixes - see `docs/status.md`'s "Bug fix: face-anchored Plane and Sketch
external references drifting..." and "Bug fix: Pattern/Mirror
`tool_feature_id` mode re-deriving an upstream Cut's tool shape..."
entries): those bugs were a *fixable* implementation defect (resolving a
`SubShapeRef` against the wrong point in the Part's own history), but the
underlying vulnerability they exposed is not fully closed by that fix - a
raw OCCT face/edge/vertex index (`topexp.MapShapes`'s own enumeration
order over one specific shape - see `SubShapeRef`'s own docstring) is
*never* a guaranteed-stable identity across a genuinely restructured Body
(a later fillet merging two faces, a cut consuming one entirely). This is
the industry-wide, still-not-fully-solved "Topological Naming Problem"
every history-based CAD kernel (Parasolid, ACIS, OCCT here) has some
version of - not unique brittleness in this project. Today, that
remaining case is handled by failing closed (a structured
`missing_reference` 422, or `has_lost_reference` for Sketch external
references) when resolution genuinely can't find a match at all. The gap:
nothing catches the case where resolution *succeeds* but against a
different face/edge than intended - exactly what happened here (a Plane's
`face_ref` silently landing on a side face instead of the top face it was
created against).

**The idea, not yet designed in detail**: alongside a `SubShapeRef` (or
`PatternDirectionRef`/`PatternAxisRef`/a Mirror's `mirror_plane`), store a
lightweight geometric signature captured when the reference was created
(or last confirmed healthy) - a face's centroid + normal, an edge's
midpoint + direction, a vertex's position. On every later resolution,
compare the newly-resolved shape's own signature against the stored one.
Small drift (the body legitimately grew/shrank a bit, the referenced
face moved slightly) is expected and fine; a normal that flipped
90°+, or a centroid that jumped to a different corner of the body
entirely, is exactly the "resolved successfully but wrong" failure this
session hit twice. Past some threshold, don't silently trust the new
value the way `refresh_external_references` currently does (it persists
whatever it resolves to, on every read) - flag the feature instead
("potentially broken reference"), the same way `has_lost_reference`
already flags a Sketch whose external reference can't resolve at all, but
generalized to every reference kind that can silently drift rather than
only the one that currently fails closed. Critically (the user's own
framing): don't auto-correct the feature's behavior based on the drifted
value - surface the flag and let the user decide, rather than the system
silently accepting a value that might be wrong.

The user's own rough starting language for thresholds - "normal changed by
more than ___", "sketch vertical changed by more than ___" - is a
reasonable first cut at the two most obviously-affected reference kinds
(a face-anchored Plane's own normal; a Sketch's in-plane orientation via
its anchor Plane's x/y axes) and is roughly the design direction to start
from, not yet worked out as real numbers/formulas.

**Precedent** (general industry concepts, not verified against any
specific vendor's documented internals - worth a real research pass before
or during implementation if matching prior art precisely matters, per the
user's own "align with NX or something" ask): the general "diff the
before/after state and require confirmation on a large change" pattern is
well-established outside CAD too (`terraform plan` refusing to silently
apply a change that would destroy more resources than expected; migration
tools that abort rather than silently touch an unexpectedly large row
count). Within CAD specifically, mature kernels/wrappers are understood to
mitigate the Topological Naming Problem partly via geometry-based
re-identification ("shape matching" / "sticky IDs") layered on top of raw
topological indices, rather than trusting a bare enumeration index alone -
OCCT itself exposes `BRepAlgoAPI_BooleanOperation::Modified()`/
`Generated()`/`IsDeleted()` for a boolean operation to report what became
of a given input face/edge directly, which this codebase does not
currently use anywhere (every resolver here re-derives identity purely by
re-enumerating a shape after the fact). A geometric-signature health check
is a heuristic safety net *on top of* the current approach, not a
replacement for wiring in that boolean-native tracking, which would be the
more thorough (and more involved) fix for the same underlying class of
problem.

**Open questions, not yet resolved:**
- Threshold values, and whether they should be absolute (a fixed angle/
  distance) or relative (e.g. a percentage of the Body's own bounding-box
  diagonal, so the same check behaves sensibly on a 10mm bracket and a
  10m assembly).
- Which reference kinds get this first - `CreatePlaneFeature.face_refs`
  and `PatternDirectionRef.edge_ref`/`PatternAxisRef` are the two directly
  implicated by this session's own bugs; `Sketch.external_references`
  already has a (weaker, resolve-or-fail-only) version of this via
  `has_lost_reference`, so may just need widening rather than a new
  mechanism; `tool_feature_id` itself is a Feature-id reference, not a
  raw topology index, so may not need a signature scheme at all.
- Whether a flagged feature still renders its best-effort (possibly wrong)
  resolved geometry, or freezes at its last known-good state until the
  flag is addressed.
- Whether/how a flag is dismissed once reviewed - does the user
  acknowledge "yes, this drift is intentional, stop flagging it" (updating
  the stored signature to the new value), or does it just clear itself
  once the signature re-stabilizes?
- Where the comparison logic would live - most likely a new sibling to
  `resolve_subshape_from_bodies` (`app.document.extrude`), called from the
  same handful of `_feature_response` branches `excluded_feature_ids_after`
  already touches, plus `pattern.py`/`mirror.py`'s own tool_feature_id
  resolvers.

Not scoped enough to estimate effort or start implementation - written up
here to capture the idea and the concrete bug reports that motivated it
before they're forgotten, per the user's own explicit "let's scope the
roadmap entry" ask.


**Findings, 2026-10-06 (measured, not a guess).** Probed through the VR design table's work on dimensioning to the part's own geometry
(`backend/tests/test_reference_follows_upstream_topology_change.py`, written as passing regressions plus an xfail for the wanted behaviour).
A Sketch's `external_references` Point is `body_id` + a raw OCCT vertex index. A box with one filleted edge, then a Sketch that references the
corner at (10, 10, 10):
* a fillet **radius** change, an extrude **depth** change and base-Sketch dimension changes are followed correctly (topology unchanged, the index still
  names the same corner), `has_lost_reference` false;
* **moving the fillet to another edge**, or adding a second edge, renumbers the vertices: in 5 of 7 trials the reference then resolved to a **different
  corner** (e.g. vertex 8 from (10,10,10) to (0,10,10) or (-0,2,10)), and `has_lost_reference` stayed **false**. This is the "resolves successfully
  but wrongly" case described above, now reproduced on the smallest possible part.
* A Sketch only sees the Body as of its own place in the feature history (later features do not move its references): correct, and what SolidWorks does.
So the heuristic in this section (a geometric signature checked on every refresh, flag rather than silently accept) is confirmed worth doing, and OCCT's
`Modified()` / `Generated()` history is the thorough fix. The flat app's picking flow (Dimension mode's ghost vertices and edges, plus a separate Convert
mode) should then be made implicit, as the VR design table now does: aiming at a part corner or edge in any tool makes the reference on demand.

## DIDSA-VR: next-work candidates (added 2026-10-08)

Built from a read of the DIDSA-VR README, `docs/vision-brief.md`, `docs/status.md` and `docs/design-table-gaps.md`, and this repo's README, roadmap and
`docs/didsa-longterm-vision-and-model.md`. There is no usage data and the issue trackers are empty, so the order below is **inferred from the docs, not from
measured demand**. Milestones 0, 1 and 4 of the VR client are done and 2 and 3 mostly so, all headless- and backend-verified; almost none of it has been
tried on a real Quest. Items marked **backend** land in this repo.

### Items

1. **Quest hardening (blocks trust in everything else).** Standalone APK export and sideload never tested; cleartext HTTP on Android unresolved (needs a TLS or tunnel
   URL); performance on Quest 2 / 3 / 3S unmeasured (everything so far is PCVR via Virtual Desktop). Not a feature, but every feature below is unproven until this is done.
   Not scoped in detail.
2. **References and dimensioning (design table).** Scoped, decisions recorded: `DIDSA-VR/docs/scope-references-and-dimensioning.md`. Centres, edges and vertices all usable in sketches, with the
   linking mechanism silent so a dimension feels attached to the part's own edge, point or centre, and robustness as the acceptance bar (R-C). Also: R-A at-midpoint refused next to a
   converted hole (**backend**, solver); R-B persistent reference dimensions as a separate list, decided over a `driven` flag (**backend** + flat app); R-D re-attach for non-sketch features and
   one-call edge re-attach (**backend**); R-E make `convert-entities/edge` idempotent (**backend**); R-F ellipse edges (with Ellipse); R-G headset tuning.
   **Progress (2026-10-08, branch `ccr-b3b16f97-0i1850`, headless / real-backend, not headset-verified):** R-A **done** (a converted circle / arc no longer carries constraints that are
   redundant with its pinned points, and `add_fixed_constraint` fixes each point once; the at-midpoint next to a hole converges: `tests/test_reference_convert_edge_robustness.py`);
   R-E **done** (`convert-entities/edge` returns the existing Circle / Arc / Line for the same edge); R-C **done for corners, edges, rims and faces**: `reference: true` on the convert
   routes, `Sketch.reference_ids` / `is_reference` (additive in the responses, the export and the native file), `convert-entities/face` (a flat face square to the sketch plane as a pinned
   line, a round face with its axis square to it as a live centre: a blind hole works), clean-up of helpers nothing depends on (`tests/test_reference_helpers.py`); the flat app draws helpers
   quietly in both renderings and excludes them from hit-testing, with `ensureReferenceFace` and the API call in place but **no face-picking UI yet**. R-B **done**: `Sketch.reference_dimensions`
   (separate list, value computed on read, solver untouched), `POST / GET / PATCH / DELETE .../reference-dimensions`, values in `solve-and-refresh`, export and the native file (additive); the flat app
   draws them in brackets in 2D and in the 3D overlay and adds / removes them from the Dimension bar (`tests/test_reference_dimensions.py`, `client/test/sketch_reference_dimension_overlay_test.dart`).
   R-D **done** (backend): PATCH on fillet / chamfer / shell / mirror / pattern accepts new references and clears the lost / moved flags; `POST .../external-references/reattach-edge` re-picks both ends of an edge
   (`tests/test_reference_reattach_features.py`). Pattern re-attach is not tested; the flat app has no UI for either. R-F **done** (backend + VR): `convert-entities/edge` turns a full elliptical edge lying in the sketch plane into a pinned Ellipse (`tests/test_reference_ellipse_edge.py`); mesh edge kinds name `"ellipse"`; its centre is a plain pinned point, not a live reference. R-G (headset tuning) is open. The VR modelling tools of DIDSA-VR Phase 6 (Create Plane, Loft, Sweep, Pattern, Boolean, Merge, Split, Trim, Offset, Ellipse, Ellipse Arc, Spline, Text, Modify) use the existing routes unchanged, with one backend change found by them: editing an Ellipse / EllipseArc radius no longer rescales the other radius (it used to, via the "first dimension scales the whole sketch" rule; `test_stage15_constraints` was rewritten to the new rule, revert `_is_ellipse_axis_constraint` in `sketch/router.py` if the old scaling is wanted). Delete Face on a plain primitive wall stays a fail-closed `delete_face_failed` by design (nothing to heal into).
3. **Modelling depth (design table).** Scoped, decisions recorded: `DIDSA-VR/docs/scope-modelling-depth.md`. Order: a per-feature interface and a docked properties panel first (M0), then
   Create Plane, **Loft, Sweep**, then Pattern / Boolean / Merge / Split, Trim / Offset and direct edit, then Ellipse / Spline / Text. Preview uses both mechanisms (coarse-preview for Pattern
   and Loft, create-then-PATCH for the rest); redo covers features only. The backend already has routes for almost all of it, so this is mostly VR client work.
4. **Mate parity with the flat app.** Editing an existing mate's value or flip is not built (create, list, delete only); mates through sub-assemblies are not checked or
   enforced (G14); a mated, enforced part cannot be carried onto the table (G15, workaround exists); sub-assemblies are refused and New part cannot be made inside one (G16).
   Needs a nested-solve decision in the **backend**. Not scoped in detail.
5. **Shared storage and multi-file assembly composition.** Already tracked under "Other open items" below (placeholder, needs its own scoping doc reopening decisions #4 and #6 in
   `docs/assembly-scope.md`). Cheapest first step: a version check on write so a stale save is rejected. Also the prerequisite for multiplayer stage 1.
6. **Analysis and MBD data in VR.** Centre of gravity, the hole tool and the material database (see "Analysis tools" and "MBD part-data compliance" above) have no VR
   counterpart; when they land in the **backend** they are cheap to expose as a VR "Inspect" category (the deck already defines an accent colour for it). Measure and Section
   exist on the wrist tablet today.
7. **Smaller VR items.** Dragging a row out of the assembly tree into world space; "DIDSA-CAD as a flat window" (blocked on the Flutter client gaining a web build, though
   the browser relay might serve it once it has one); keeping the VR docs honest (done 2026-10-12: gap-list item 7, `design-table.md`, the README and `scope-modelling-depth.md` now match the code).
8. **Design-table dock (properties panel): layout and human factors (VR).** The dock is the docked properties panel that holds the active tool's settings (item 3). Its visual style is
   good; its layout is not good enough, and its use of space and colour needs a human-factors pass (reach and reading distance at arm's length, how much sits in the primary view,
   grouping, size and contrast of targets, colour meaning and accessibility including colour-blind safety). It replaces the deck's single options row of six buttons plus More. Scope: audit
   the current deck against a headset session, propose a layout, then rebuild. Not scoped yet; needs its own scoping doc.
9. **Dimensions and constraints at parity with the flat app (design table).** Scoped, decisions recorded (2026-11-18):
   `DIDSA-VR/docs/dimension-constraint-parity-scope.md`; **sessions S0-S10 in `DIDSA-VR/docs/dimension-constraint-parity-plan.md`, to start once
   `docs/bug-report-2026-11-18-plan.md` is complete and merged** (its gate). Every dimension type and option the flat app has (including the six part D types of
   `docs/bug-report-2026-11-18-plan.md`), the flat app's preview / choose / drop workflow on the controllers, saved label placement and angle sides,
   constraint-state colours, one rule for conflicting constraints in both apps, and a shared option catalogue (`docs/sketch-dimension-catalogue.json`)
   with a test in each client so the two move together. Constrained sketch drag in VR by a GDScript port of the projector. Pieces P0-P6; small flat-app
   changes ride along (reference dimension offered between pinned things, the part D reference kinds, the conflict rule).
10. **Hand tracking across the whole VR client (VR).** Hands as an input alongside the controllers (pinch to select, poke for panels and buttons, aim
   from the hand), rolled out client-wide rather than tool by tool: every tool, window, the wrist tablet, the tool wheel and the rooms need it. Pieces
   to scope: an input-intent layer every tool uses (select, cancel, next / previous, adjust, drag, grab), so a hand source plugs in beside the
   controller; a button for every thumbstick action (hands have no stick); hit sizes per input; what replaces the grips for move / turn / scale; and
   tuning on the owner's Quest. The design-table sketcher prepares for it in item 9 (P5). Not scoped yet; needs its own scoping doc and a headset.

### DIDSA-VR: parity gap review and rollout order (added 2026-10-12)

A code-level comparison of DIDSA-VR against this repo's flat app and backend (read from source; nothing run, nothing seen in a headset). **The items above are partly
stale:** since 2026-10-08 VR has built Create Plane, Loft, Sweep, Pattern, Boolean, Merge, Split, the five direct-edit (Modify) tools, and Trim, Offset, Ellipse, Ellipse Arc,
Spline and Text (`DIDSA-VR/scripts/design_table/table_tools.gd`), and mate edit (value / flip / rotation lock / suppress). `DIDSA-VR/docs/scope-modelling-depth.md`,
`design-table.md` ("Not built") and the item-7 line of `design-table-gaps.md` still say otherwise and need updating. What remains is mostly **option-level depth** plus a few whole families.

**Where VR is already at parity:** sketch constraints (19 of the backend's 21; missing `point_on_ellipse` and `spline_tangent`) and the five mate types (the backend has no others).
Advanced mates (tangent, gear, slider, hinge, path, symmetry, width, limit) exist in no client or the backend; that is new backend work and a product decision, not VR parity.

**Rollout order (agreed 2026-10-12):**

1. **Finish what is there. DONE 2026-10-12 as Phase 7 (`DIDSA-VR/docs/phase-7-plan.md`, `docs/status.md`): tests and real-backend runs, nothing seen in a headset or opened in the flat app; Extrude profile selection and plane Edit were not built.** Original scope (all backend-ready, VR client work; one small backend change was needed, Loft wall clearing): (7.0 panel density (two columns, smaller rows), 7.1 Extrude depth, 7.2 small tool options, 7.3 Create Plane types, 7.4 sketch construction methods; no backend change needed).
   - Extrude: symmetric / two-sided (`start_distance`), thin wall + `thickness_direction`, `draft_angle`, profile selection (`profile_refs`).
   - Chamfer: per-edge distance-angle and flip (`edge_options`).
   - Create Plane: the seven other construction methods (VR does offset-from-face only), starting with midplane, three points, normal-to-edge-through-vertex.
   - Move Face: direction mode. Pattern: `skip_indices`, `orientation_mode`, patterning a feature (`source_feature_ids`). Mirror: features as well as bodies. Loft: guide curves, thin wall.
   - Sketch: construction methods (3-point circle, centre-corner and 3-point rectangle, midpoint line) and the `point_on_ellipse` constraint.
2. **Sub-assemblies via the table or a "room" (idea, not yet scoped).** Edit a sub-assembly on the design table, or in a separate room, while the parent assembly stays in the world.
   Covers G14 (mates through sub-assemblies), G15 (carrying a mated part) and G16 (New part inside one); needs a nested-solve decision in the backend and its own scoping doc before building.
   Component patterns (linear / circular, skipped instances; backend and flat app have them, VR does not) belong with this step, as do component rename and multi-file external references.
3. **Gears on the table.** Generate gears as table features; the backend is complete (gear, rack, chain, planetary, bevel, bevel pair) and the flat app has the design screens.
   A gear next to its mate at true scale is the natural demo.
   **Planned 2026-10-22, with motion folded in:** `DIDSA-VR/docs/gears-and-motion-plan.md` (gear bore, VR gear tools, coupler mates gear / rack and pinion / screw in backend, flat app and VR, constraint model v5, a VR Drive tool; branch `claude/gears-and-motion` in both repos). Further motion mates (belt, worm, path, cam, angle limits...) are listed there as future features, §5a.
   **Done 2026-10-22 (M1-M8, branch `claude/gears-and-motion` in both repos, not merged):** gear bore; gear tools on the VR table; Gear, Rack and pinion and Screw mates in the backend, the flat app and VR; constraint model v5 (analytic coupler rows); the VR Drive tool; a gear train demo (`DIDSA-VR/demo/assemblies/gear_train/`). Headless and live-backend tested only; nothing here has been checked on a headset. See `docs/status.md` and the plan's Progress table. **Limit mates (M9) done 2026-10-23** on the same branch (`limit_distance` / `limit_angle`, constraint model v6, the rack in the gear train demo stops at both ends). Left for later: the §5a motion features.
4. **Sketch ergonomics and picks (moved up from fifth to fourth; widened 2026-10-12 with the items Phase 7 deferred).**
   - Sketch: constrained drag of sketch entities, auto-constraint inference while drawing (parallel, perpendicular, tangent, collinear, point-on-curve; VR has axis inference only), sketch-level Pattern / Mirror
     instances, offset of a whole chain, explode polygon / slot / rectangle, DOF and open-profile feedback, `spline_tangent`.
   - Feature picks: Mirror and Pattern of **features** (`source_feature_ids`; needs a "pick a feature" mode in the Build tree and viewport), Loft **guide curves** (done 2026-10-26 as `guide_curves` on Gordon surfaces, see `docs/loft-gordon-spike.md`), Pattern ghost-tap to skip instances.
   - Create Plane from sketch things: `normal_to_line_at_point`, `normal_to_curve_at_point` (sketch line or arc plus a sketch point), sketch points in `three_points`; `normal_to_curve_feature_at_parameter` waits for the curves work in step 5.
   - Direct edit leftovers: per-edge chamfer overrides, Move Face by `delta`, Move Body rotation and copy-along.
5. **Surfacing and curves.** Start with Thicken, Offset Surface and Helix, then the rest of the 11 surface feature types and Intersection curve, with the Planes / Surfaces / Curves Build-tree sections alongside.
6. **Inspect and output.** Materials and mass properties, STEP / STL / OBJ / GLB export from VR, then AI modelling. Hole tool, centre of gravity and DXF remain unbuilt in every client (see above).

**Caveats:** found by grep and reading, so a feature built through an unusual path could be missed; whether the VR Build tree's Edit covers the newer features, and whether VR displays the `dof` it stores, were not checked.
Each item still gets its own scoping doc before it is built, as the earlier VR scopes did.

### Brainstorm (not committed; sources noted)

From the VR vision brief's parked list: AI-assisted modelling by voice or from a sketch on an easel (the AI module already ships in the flat app, so this is mostly plumbing and
microphone capture); a Bluetooth pen for sketching on a real table (hardware question first); multiplayer with per-user design tables, in two stages (shared files, then live presence,
which is a separate backend project: session and document split, persistence, a push channel, per-user identity); an environment library (hangar, warehouse, paved area,
laboratory, clean room; open-source availability is an open research question); Pico, Steam Frame, Galaxy and Apple builds.

From this repo's README ("Future ideas"): **VR design review and manipulation** is already listed there. A review mode could be a distinct, smaller product: open a model, walk it,
mark it up, no authoring tools.

New suggestions, not from any doc, flagged as such:
- **Review markup:** pin comments or spatial annotations on parts, saved with the file and visible in the flat app.
- **Exploded view / assembly animation:** drive mates through a range and record it for review (the VR **Drive tool**, 22 Oct, turns a mated part continuously so a gear train runs; recording a run is not built). Its static half, **scenes** (named arrangements stored on an assembly Part, made in the VR sandbox), is scoped in `docs/scenes-scope.md`; **its backend (S1) and the DIDSA-VR side (S2: Show / Update / Save as new / Back to default on the sandbox, viewpoint, the tablet page and a wheel sub-wheel) are built**, and the flat app (S3: the Scenes panel and scene mode of the assembly lens) too, merged to `main` (model, CRUD, validation, cascade, composition reference + golden vectors `docs/scenes/vectors.json`).
- **Appearance tool** (first called the Vision tool): grow the colour tool into colour, transparency, reflectivity (metal / shine) and glow, a full picker as well as the palette, and a paint gun aimed at a face, a body, a part or its parent assembly; in an assembly it is stored there, never in the parts' own files, and higher levels beat lower ones. Scoped in `docs/appearance-tool-scope.md`; scenes reuse its appearance record. **Backend (V1), DIDSA-VR tool (V2), the flat app (V3) and STEP colours (V4) built**, merged to `main` (record, overrides, resolution + golden vectors `docs/appearance/vectors.json`, glb and assembly-mesh materials; the VR gun, breadcrumb, picker and sliders; the flat app's Appearance panel; colour and opacity per body and per face in `export/step` and `export/assembly-step`, as seen from the exported root); see that doc's Progress table.
- **Finding moved files:** an occurrence finds its file only by a relative path, so a moved or renamed sub-assembly file isn't found. Store the file's own root Part id next to the path, and when the path misses, look the id up in an index of the project folder (one match: use it and offer to save the corrected path; several or a name-only match: ask; never guess). See `docs/scenes-scope.md` D11; **scoped in `docs/moved-files-scope.md` (approved 20 Oct 2026); the backend (F1: `Occurrence.ref_part_id`, the lookup rule + golden vectors `docs/file-lookup/vectors.json`) DIDSA-VR (F2: the index, Files > References, Locate...) and the flat app (F3: the rule in Dart, the project index, the composer, the banner and Review sheet) are built (merged to `main`).**
- **Gear Design in VR:** built 22 Oct (the table's Gears group: Gear, Rack, Bevel; coupler mates; a gear train demo). Open: gear chain / planetary / bevel pair on the table, and several gears in one part cannot be coupled or driven.
- **2D drawing / DXF in a floating window** once the DXF work (`docs/dxf-io/`) lands, shown through the browser relay or as a flat panel.
- **Capture:** screenshots or a turntable video of the current view for sharing; a related earlier idea is the Cast option under "Other open items".
- **Hand tracking** as an alternative to controllers (the current spike turns it off on purpose).
- **Reference photo on an easel** as a backdrop for sketching to scale.

Anything promoted out of this list should get its own scoping doc before it is built, as the two above did.

- **The headset's folder of local copies: changing it and going back can lose a change** (found 23 Dec 2026 by session H4, older than that work, not fixed). After changing the folder of local copies of server projects and later setting the old one again, an old copy there can be sent as a change of the
  newest version, or a waiting save can be dropped. Until it is fixed: sync everything before changing the folder. A tried version is in DIDSA-VR's history, commits `27fdc85` to `930d883`.

## Other open items

- **An angle dimension on long lines is called over-defined** (found 25 Dec 2026 while planning 3D sketches, not fixed). `solve_sketch` on two lines of 6 m or more with a 15 degree angle gives the right shape but `result_code` 5,
  so "not converged"; 3 m is fine. The solver's rank test uses a fixed limit, and an angle changes too little per mm on a long line. Solving in units of the sketch's own size cured it in the 3D trials (`docs/fabrications-investigation.md` 3.2). In 2D
  that also touches the calibrated limits in `freedom.py` and `redundancy.py`. Tried on the solver directly, not through an app.

- **A gear test that fails now and then** (seen once in CI, 23 Dec 2026, on `fd7d04b`, passed on every commit since; cause not looked for): `backend/tests/test_bevel_pair_jobs.py::test_cancel_during_an_active_phase_search_pool_kills_workers_and_never_persists`, "settled on running, not cancelled". The last one of these
  in the slicer turned out to be a real fault.
- **Mouse, keyboard and big-screen use (Samsung DeX, Android desktop mode, Windows):** SOLIDWORKS-style mouse navigation in every
  mode, keyboard shortcuts, right-click menus, navigation presets, and up to a full desktop layout for a docked phone. **Scoped in
  `docs/desktop-input-scope.md` (decisions 26 Oct 2026); D1 (middle/right drag navigation, one cursor, scaled wheel zoom) and D2 (orbit about the
  cursor, mouse box select with window/crossing, middle double-click fit, SOLIDWORKS click selection) and D3 (keyboard
  shortcuts, Enter/Esc on every tool panel), D4 (right-click menus on tree rows, part geometry, empty space and the sketch) and D5
  (SOLIDWORKS / Fusion 360 / Onshape presets and a Controls screen, view cube on Space, Ctrl+8 normal to, number-field nudging)
  built on `claude/flutter-desktop-mode-ui-pxmq0q`, not merged. D7 (3D box select) scoped there; D6 (the desktop layout) in
  `docs/desktop-layout-scope.md`.**
- **Dimension labels: saved placement, one drag routine, no minus signs.** Built on `claude/flutter-desktop-mode-ui-pxmq0q`, not merged
  (`docs/dimension-labels-scope.md`, "As built"): a label's place is saved on the backend with the sketch and is the same in the flat
  canvas and the 3D sketch view, a mouse can drag a label in both, labels show the magnitude only, and the VR design table's sign fix
  is on `claude/dimension-sign-fix` in `DIDSA-VR`. **Open:** nothing run on a device or in a Linux build by hand; the typed-minus "flip side" rule
  has no effect until the backend's value PATCH honours the sign; relationship glyphs (V, H, parallel...) still use session-only pixel
  offsets; the two views' default (unplaced) layouts still differ; VR does not read or drag saved placements.
- **Redo, and undo for Part features:** the flat app has no redo anywhere (the sketch's is a `TODO`) and the part screen can only
  undo assembly moves/deletes. Found while binding Ctrl+Z / Ctrl+Y (`docs/desktop-input-scope.md` D3); not scoped.
- **Shared network storage + server-side assembly composition for a
  non-Flutter VR/XR (Quest) client - not scoped, placeholder only.**
  `docs/vr-recon-2026-09-24.md`/`docs/vr-recon-2-2026-09-24.md` (two
  read-only recon sessions) found no existing roadmap item covering a
  shared-storage model with composition moved server-side - the two
  closest hits in `docs/assembly-scope.md`, decisions #4 (multi-file
  assembly composition is entirely client-side) and #6 (this backend has
  no filesystem/SAF access of its own), state the *opposite* as
  "locked in." Moving composition server-side and adding shared storage
  would explicitly supersede both decisions, not silently contradict
  them - needs its own dedicated scoping doc (reopening #4/#6 by name)
  before any implementation starts, covering at minimum: the server's own
  mount/storage model, per-file optimistic-concurrency writes as the cheap
  first step before attempting real occurrence/mate-level merge, and how
  the existing single-session-per-`X-Document-Session` model relates to
  "who can write which file" once composition is server-owned. Not
  implemented here - this entry is a placeholder marking the gap, per the
  recon sessions' own §5/§6 findings.
  **Update, 2026-09-27**: the specific thing this gap was blocking - the VR
  client having no way to open a second file or add a component to its
  loaded assembly - is now closed by a narrower, storage-decision-free
  route instead: `POST /parts/{root_part_id}/add-component`
  (`backend/app/document/add_component.py`, `docs/status.md`'s 2026-09-27
  entry), a backend port of `client/lib/assembly/add_component.dart`'s pure
  merge that needs no filesystem access of its own (the caller already read
  the file). Decisions #4/#6 are **not** superseded by this - it doesn't
  resolve a path or touch storage, it just merges a payload the caller
  already fetched into the live session. The actual shared-network-storage
  scoping doc this entry calls for is still not written; this update only
  narrows how urgent it is, since VR no longer needs it just to get a real
  multi-Occurrence assembly to test Mates against.
  **Update, 2026-11-13:** scoped in `docs/shared-storage-scope.md` (phase S0
  of `docs/mates-storage-sessions-plan-2026-11-12.md`): a project store as its
  own service beside the backend, with a version check on every write.
  Decision #4 is superseded in part, #6 is kept for the backend, and
  composition stays on the client (no server-side composition).
  **Update, 2026-11-13:** the store (S1) and the flat app's server projects
  (S2: Server projects, local copy and queue, conflicts, Save All as one
  commit) are built. **Update, 2026-11-14:** the DIDSA-VR side (S3: a visible mirror
  folder per server project, the same sync rules, offline queue and conflict
  choices) is built (DIDSA-VR PR #85). Still to do here: the pairing screen
  writing `p` / `pk`. See "S2 results" and "S3 results" in
  `docs/mates-storage-sessions-plan-2026-11-12.md`.
- **A sketch's origin point reportedly doesn't line up with the correct 3D
  viewport origin.** User report (2026-07-21), investigated the same day -
  every basis-resolution path audited (backend `basis_for_sketch`, client
  `SketchPlaneBasis`, "New Sketch on Face") reads internally consistent, no
  bug found via static reading. The design question this was paired with
  has an answer: the origin is already a real, pinned backend Point, not a
  good candidate for the Convert-Entities-style external-reference
  mechanism (the world origin isn't a Body vertex to reference against).
  Needs an on-device repro to make further progress - does it happen on a
  fixed-plane Sketch, a custom-plane one, or specifically "New Sketch on
  Face"? Immediately on entry, or only after orbiting the camera?
- **Cast option for the main CAD viewport and the 3D mesh viewer.** User
  ask (2026-07-18): a proper in-app Cast button (matching YouTube/Netflix-
  style casting), not just Android's built-in screen-mirror toggle - lets
  a Chromecast/Cast-enabled TV show the 3D view directly. This needs
  Google's Cast Application Framework: a Custom Receiver (an HTML/JS page
  using the CAF Receiver SDK - effectively a second WebGL renderer for the
  mesh, since a live interactive 3D view can't just be a video stream)
  registered under a Google Cast SDK Developer Console account (one-time
  $5 fee), hosted at a public HTTPS URL, plus a sender-side integration in
  the Flutter app (no official Flutter plugin - would need a platform
  channel wrapping Android's native Cast SDK). Real scope, not a small
  addition. Not started - open questions before any implementation: does
  the user want to set up (or already have) a Google Cast developer
  account, and where would the receiver page be hosted (their own Pi, or
  a static host like GitHub Pages)? A sensible v1/v2 split once scoped:
  v1 a simpler static/turntable render or periodic snapshot pushed to the
  receiver, v2 a fully live orbit-synced remote render.
- **"Hidden lines" view mode.** Mentioned by the user as a wanted future
  addition. Not implemented. Would need its own render-mode entry
  (alongside Shaded / Shaded+Edges / Wireframe) that renders occluded
  edges distinctly (e.g. dashed) rather than hiding them entirely. (No
  longer tied to any occlusion bug - the C3 edge/face-highlight
  occlusion bug this was once floated as a workaround for turned out to
  have a real fix; see `docs/status.md`'s "C3 residual edge/face-highlight
  occlusion bug: resolved" entry.)
- **CI is green: 534/535 client tests passing, confirmed by real CI runs
  (not assumed).** All 26 pre-existing failures the new CI workflow first
  surfaced (see `docs/status.md`'s "CI now shows the real state of this
  test suite" entry and its many follow-up entries) are resolved - almost
  all were the test suite itself never having been updated to match
  already-shipped product changes, plus a handful of genuine small app bugs
  (`OrbitCamera._defaultDistance` contradicting its own doc comment's math;
  `dragTargetPointIdAt` able to return the sketch origin as a drag target;
  a `feature_context_menu.dart` bottom-sheet overflow) found and fixed along
  the way. Getting to green took nine CI round-trips, several of which
  caught mistakes in this session's *own* fixes (an unscoped `Listener`
  finder, a `find.byTooltip` position mismatch, a Hero-flight duplicate FAB)
  rather than declaring victory on the first apparent fix - see
  `docs/status.md`'s dated entries for the full history.
  - **One remaining failure, confirmed as CI-sandbox environment flakiness,
    not a code bug**: `part_viewport_test.dart`'s "Fix 4: tapping the
    viewport in selection mode over empty space" test intermittently hits
    this CI runner's lack of real Impeller/GPU support (`Flutter GPU
    requires the Impeller rendering backend, but Impeller is not enabled`)
    for that specific widget configuration - reproduced identically across
    multiple runs, with a sibling test in the same file only passing
    reliably because its own assertions happen to hold whether Scene setup
    succeeds or not. Not fixable from test-file changes; flagged rather
    than chased further.
  - Everything learned along the way about writing/fixing Flutter widget
    tests correctly (not just this project's specific bugs) is written up
    as a standalone reference in `docs/flutter-widget-test-lessons.md`.
- **Draco-compressed glTF/GLB support (`KHR_draco_mesh_compression`) - not
  implemented.** A real ODM/OpenDroneMap `.glb` export uses it; the mesh
  viewer currently detects it up front and fails with a clear, specific
  error rather than crashing (see `docs/status.md`'s "Same ODM file, real
  root cause found: Draco mesh compression" entry) - it does not actually
  decode the compressed geometry. Real Draco decoding needs an
  entropy/range decoder plus edgebreaker-style connectivity
  reconstruction - a genuine binary-codec implementation, not a small
  addition - and there's no ready-made pure-Dart package to lean on; a
  native/FFI Draco library would be a materially bigger dependency change
  (platform-specific binaries). Whether to pursue this, versus relying on
  re-exporting without mesh compression (available in most pipelines that
  use it, including ODM's), is an open question for the user - not decided.
- **glTF node transforms: full scene-graph walk now implemented, but
  `matrix`-based nodes are still rejected rather than decomposed.** The
  original fix only inspected root scene nodes, which turned out to be
  wrong for a real Blender export (the transform-bearing ancestor is often
  several levels above the actual mesh node) - now fixed via a full
  recursive walk composing every ancestor's transform (see
  `docs/status.md`'s "glTF node transforms, round 2" entry). The remaining
  gap: a node anywhere in the hierarchy using a raw `matrix` instead of
  separate translation/rotation/scale fields is rejected with a clear
  error rather than decomposed (correctly handling non-uniform
  scale/reflection when decomposing an arbitrary matrix is real
  complexity, not attempted here). Not decided whether it's worth building
  without a real file that needs it.
- **Larger Blender-exported `.glb` crash - root cause confirmed and fixed,
  not yet re-tested on-device.** A real `adb logcat` capture (see
  `docs/status.md`'s "The real, confirmed cause of the crash" entry) showed
  a genuine `java.lang.OutOfMemoryError` inside `file_picker`'s own
  `MethodChannel` encoding of the picked file's bytes (`withData: true`
  reads the whole file into a Java byte array and re-encodes it through a
  `StandardMessageCodec` envelope, needing roughly double the file's size on
  Android's small default Java heap) - not a texture or decode issue at
  all, and not a native/GPU fault either. Fixed by reading the file via its
  own path (`dart:io`) instead of requesting `PlatformFile.bytes`, so the
  platform channel never carries the file's actual content. Needs the user
  to confirm the same larger file now loads without crashing.
- **Mesh viewer Up-axis toggle only handles a Y/Z mismatch, not an
  arbitrary one.** Resolved for the real case that motivated it - a
  Blender export that skipped its "+Y Up" conversion, leaving the file's
  real "up" in Z instead of the glTF-spec-mandated Y (see `docs/status.md`'s
  "Root cause found: the file's own data isn't Y-up" entry) - via a new
  manual `MeshUpAxis` (`y`/`z`) View-menu toggle, since there's no reliable
  way to auto-detect this from the file alone. Not handled: a file with a
  totally different/arbitrary axis convention (e.g. X-up, or a non-90-degree
  misalignment) would need a more general fix than a simple Y/Z choice -
  not attempted, since no real file needing it has come up yet.
- **Mesh viewer decimation triangle-budget and default Up-axis settings are
  global, not per-device-profile.** `MeshViewerPreferences` (new this
  session) is a single flat set of values, not a saved list of profiles a
  user could switch between (e.g. "this phone" vs "that tablet") - fine for
  a single device, would need real design work to extend to multiple.
  Not requested, not attempted.
- **Silent re-save on Android.** On-device feedback: after PR #110's Save
  fix (`_canPersistFilePathForReuse` - see `part_screen.dart`), Android
  still prompts for a location/filename on every save, even a re-save of
  an already-saved Part - by design, not a bug: `file_picker`'s Android
  `saveFile()` only ever hands back a fabricated `Downloads`-guessed path,
  never a real, `dart:io`-writable one, so there is currently no way to
  silently reuse a prior save location there (desktop already does, since
  its path *is* real). Closing this gap for real would need a native
  Android Storage Access Framework integration - persisting a writable
  `ACTION_CREATE_DOCUMENT` URI's permission grant across app sessions (via
  `ContentResolver.takePersistableUriPermission`) and writing through that
  URI on subsequent saves via a platform channel - not something
  `file_picker`'s existing Flutter API exposes. Real scope (new platform
  channel/native Kotlin code, not a `file_picker` config tweak), not yet
  designed or attempted.
- **Investigate unifying sketch-level Pattern/Mirror's three duplicate
  translate/reflect implementations.** Phase 7 (`docs/pattern-mirror-scope.md`)
  and its on-device-feedback follow-up rounds (see `docs/status.md`'s
  2026-07-30 entries) ended up with the identical 2D pattern/mirror
  expansion math implemented three separate times: the backend
  (`Sketch.expand_pattern_and_mirror_instances`, `app/sketch/models.py`),
  the 2D sketch canvas's own client-side mirror
  (`pattern_mirror_expansion.dart`'s `expandPatternAndMirrorInstances`,
  consumed by `SketchController`), and - added for the embedded-3D (Orbit
  View) sketch editor's own hit-testing - a third,
  `hitTestSketchPatternMirrorInstances`/`_embeddedPatternMirrorGhostSegments`
  path in `selection_hit_test.dart`/`sketch_screen.dart`. Each was a
  deliberate, individually-justified instance of this codebase's existing
  "accepted duplication" convention for live-preview math (matching how
  `offsetPreviewGhosts` already duplicates real Offset logic client-side) -
  not an oversight, but three copies of the same translate/reflect/welding
  rules is more than that convention originally anticipated, and nothing
  enforces they stay in sync if the math changes again. Worth a dedicated
  investigation later (not attempted now): whether the two *client-side*
  copies (2D canvas + embedded-3D) could share one Dart implementation
  behind a thin per-consumer adapter, and whether that's worth the
  refactor risk against a working, well-tested feature - the backend copy
  almost certainly stays separate regardless (different language, and the
  one authoritative source of truth `detect_profile`/wire-building must
  use).
- **XYZ triad hidden behind any open tool panel - fixed (2026-07-31),
  not yet confirmed on a real device.** Every tool panel (`PatternPanel`,
  `ExtrudePanel`, `CreatePlanePanel`, `FilletPanel`, `ChamferPanel`,
  `SweepPanel`, etc.) is a `Stack` overlay sitting on top of the
  full-canvas `PartViewport`, while `triad.dart`'s `paintTriad` used to
  always draw the orientation triad at a fixed screen-space bottom-left
  offset inside that same canvas - so any open panel covered it
  completely, with no way to check orientation while actually using a
  tool. Fixed via a new `PartViewport.anchorTriadAtOrigin` flag
  (`PartScreen._anyToolPanelOpen`, ORing together every existing tool-panel/
  picker-ribbon active flag) that re-anchors the triad to the world
  origin's own projected screen position (`triad.dart`'s new, pure
  `triadCenterFor` helper, following the camera the same way
  `reference_planes.dart`'s real 3D-space geometry already does for free)
  while a panel is open, clamped to stay on-screen and falling back to the
  original fixed corner when the origin can't be projected at all (behind
  the camera) - falling back to the same fixed corner otherwise, unchanged
  from before this fix. Verified via `flutter test` (a new `triadCenterFor`
  unit-test group plus a `part_screen_test.dart` wiring test reproducing
  the bug's own absence/presence across two different tools - the New
  Sketch plane picker and `ExtrudePanel`, not just Pattern/Mirror) - **not**
  verified on an actual device with real GPU rendering and real panel
  layouts, since this sandbox has no display/GPU. Worth a real on-device
  glance before fully trusting the clamp-fallback behavior looks right at
  a variety of screen sizes/panel heights.

## Candidate: Delete Face that cannot heal (surface bodies / Delete and Fill)

Today Delete Face is fail-closed: where `BRepAlgoAPI_Defeaturing` cannot heal the gap (a plain wall of a box or cylinder), the route returns `delete_face_failed` (see `app/document/delete_face.py`). Other CAD tools treat the non-healing result as an explicit mode, never the silent fallback: SolidWorks offers Delete / Delete and Patch / Delete and Fill, Fusion and Onshape have a heal option. A solid that quietly becomes a surface body is a known source of confusion, because Fillet, Shell, Boolean, volume, mesh and export all assume solids.

Order of work:
1. Keep the current fail-closed default (done, with a clear message in DIDSA-VR).
2. **Delete and Fill** first: cap a hole or pocket opening with a planar / filled face so the body stays solid. Covers many real cases at low cost.
3. **Delete without healing -> surface body** only as an explicit per-feature option, as its own project: a non-solid body kind in the document model, a visible "surface" marker in the Build tree and the Parts list, downstream features (Fillet, Shell, Mirror, Pattern, Boolean, Split, Merge, scale) refusing it with a clear named error, and export / volume behaviour decided. Needs a decision on how a surface body is meshed and picked in the VR table.

Not started; the community-practice notes above are background knowledge, not a sourced survey.

## Candidate: spike OCCT 8's topology graph (`BRepGraph`) for reference identity (added 2026-10-26)

OCCT 8 adds `BRepGraph`: topology and geometry as a graph next to `TopoDS_Shape`, with durable ids (`UID`, `RefUID`, `ItemUID`, stable across compaction and reordering), a history layer and conversion both ways. pythonocc-core 8.0.1 wraps it (157 classes). It is aimed at the problem `docs/reference-identity-design.md` solves today with signatures plus `BRepTools_History` lineage (`reference_signature.py`, `reference_history.py`). Too new to adopt (rebuilt in 8.0.0p1, still being hardened), so a time-boxed spike only:

1. Build a graph from a Body, apply one in-place operation the recorder already hooks (a fillet, a cut), and see whether faces, edges and vertices keep their `UID`s where our lineage says they survive, and get new ones where it says they were replaced.
2. Compare against the four reference-identity probes and the drift cases in `docs/reference-identity-design.md`.
3. Measure the cost of building the graph for a gear-sized Body.
4. Write down whether it could replace, back up or not help the signature and history scheme, and what pythonocc gaps there are.

Background: `docs/occt-8-upgrade-evaluation.md` section 4. Not started.

## Candidate: Thread feature (added 2026-10-26)

A modelled thread (external on a cylinder face, internal in a hole) built by sweeping a thread profile along a helix, now that OCCT 8's `HelixBRep` builds tapered helices (pipe threads) and sweeps along a helix about 8x faster than our old recipe (`docs/occt-8-upgrade-evaluation.md`). Needs scoping first: standards and sizes (ISO metric coarse/fine first, then UNC/UNF, BSP/NPT tapered), picking the target face and its start edge, run-out at the end, left/right hand, a cosmetic (texture-only) option for the many-threads case, and how it shows on the VR table. Depends on the helix adoption in `docs/loft-gordon-and-helix-plan.md` (tapered, variable-pitch helices). Not started.

## Extrude: open sketches, and where it stops

Built 24 Dec 2026 (backend, phone, AI, VR), not tried on any device: `docs/extrude-scope.md`, briefs in `docs/extrude-worker-briefs.md`. Open: the owner's device checks (scope, section 7). Extrude an open sketch as a wall, through all, up to a flat or curved face, along a direction; thin Sweep; the same in VR and AI
modelling. It takes in the "thin Extrude of an open line chain" candidate of 8 Dec. Left for later, in the scope's section 6: Rib, draft on thin walls, several open lines in one sketch.

## Candidate: cheap, local and lazy validity checks (added 2026-12-17, from W3)

**Problem.** OCCT builds some solids that `BRepCheck_Analyzer` calls valid but that overlap themselves, and every boolean on them (Split, Combine,
volume) is then wrong. W3 (#479) reproduced it: a Thicken of a ruled surface between an arc and a kinked polyline, 1 mm. The one check that sees it,
`BRepAlgoAPI_Check(shape, False, True)` (self-intersection only), is too costly to run freely: the repro (few faces) takes 1.2 to 1.8 s, spur gears 0.3 s
at 82 faces, 1.3 s at 242, 4.9 s at 602, a box 2 ms, a clean planar Thicken 45 ms. It has no time limit and cannot be cancelled. Today it runs once per real rebuild
of a Thicken (and of anything upstream), on the request thread, capped at 250 faces (`thicken.py`, `SELF_INTERSECTION_CHECK_MAX_FACES`). That cap bounds face count,
not time. Full numbers and the review's "known limit": `docs/status.md`, "W3: Thicken that overlaps itself".

**Idea.** Keep OCCT for all geometry. Change only when and where validity is checked, so a rebuild stays responsive and the full check is a confirmation, not a gate:
1. **Local / targeted:** test only where an overlap can occur. For an offset (Thicken, Offset Surface, Shell, Fillet's neighbours), that is where the offset distance
   exceeds the local radius of curvature or a kink is sharper than the distance. A cheap analytic or sampled test (curvature of each face against the distance, or
   `BRepExtrema` / `BRepAlgoAPI_Check` on only the faces near a flagged edge) could clear most shapes with no full check and point at the exact region.
2. **Cheap gate first:** run the cheap test, and run the full check only on a suspect shape.
3. **Lazy / off the request thread:** do not check during an interactive edit (a sketch dimension drag); check when the model settles, on demand, or in a worker with a
   timeout, and attach the warning when it arrives (the response then carries "not checked yet" as a state, which today's `warnings: list[str]` cannot say).
4. **Reuse:** a result keyed on the solid's inputs (feature parameters and upstream state) so an unrelated rebuild does not repeat it.

**Investigation (a spike; measure before building).**
1. Reproduce: `backend/tests/test_thicken_feature.py`, `_arc_and_kinked_polyline_ruled_surface` (the repro) and `probe`-style timing for the gears; add a few more
   offset failures (a tight concave curve, a Shell with a thickness over the radius, an Offset Surface) so the test set is not one shape. Get the owner's file if they
   will share it (`BRepAlgoAPI_Check` was never run on it).
2. Find what the cheap test needs: for the repro, do the 14 `BOPAlgo_SelfIntersect` faults all sit at the polyline's kinks? Does a local per-face-pair test
   (`BOPAlgo_ArgumentAnalyzer` on a sub-compound, or `BRepExtrema_DistShapeShape` between non-adjacent offset faces) find the same faults, and how fast? What is the
   false-negative rate against the full check on the test set?
3. Try the settings the check supports and nothing here has tried: `SetRunParallel`, a fuzzy value, `SetNonDestructive`; and whether `BOPAlgo_CheckerSI` directly is
   faster than `BRepAlgoAPI_Check`. Note the third-party failure mode in the W3 review: a native OCCT fault is not catchable by `except Exception`, so a worker or
   subprocess with a timeout is the only real bound.
4. Look at how the other call sites do it and whether one helper can serve all: `backend/app/document/fillet.py` (`opened_a_closed_body`), `loft.py`
   (`_mid_section_warnings`, a hand-made mid-section check, because the OCCT checks missed a twisted loft), `bevel.py`, `thicken.py`.
5. Decide the response contract: `warnings: list[str]` plus a "check pending" state (or a second field), what the client shows, and whether a lazy check needs a job
   (`backend/app/document/jobs.py` already runs long work as jobs).
6. Write the result down: which of local / gate / lazy / reuse to build, the measured gain, what it still misses, and the cost of being wrong (a warning that is
   missing on a bad solid). Do not change `thicken.py` until the spike says what to keep.

**Out of scope.** Repairing an overlapping offset (a different kernel problem); refusing the feature (W3 chose to warn so a saved model still loads); client UI for
the warning (neither the Flutter nor the VR client reads `ThickenFeatureResponse.warnings` yet; that is a separate small item).

Not started. Medium; a spike first, with numbers, then a short scope.

## Assembly tree: left for later (added 2026-12-02)

Features the assembly tree overhaul (`docs/assembly-tree-overhaul-scope.md`) chose not to build, so they are not lost when its
phases close. Each names where it was left out. None is scoped; each needs a short scope before it is built.

**From Phase D (section 14; the owner's answers of 2 Dec, 14.8):**
- **Form a new sub-assembly from rows, and dissolve one** (answer 7). Each makes or removes a file; builds on D2's move, which
  already carries mates between levels.
- **Carry component patterns in a move.** D2 refuses to move a pattern's seed or copy (`pattern_member`); carrying the pattern
  with it, or rebuilding it in the target level, is the follow-up.
- **Move several rows at once; drag a user folder or a group** (D5 drags one occurrence row).
- **Reorder features by drag** (asked again at the 3 Dec device checks, D-13 and D-14, with feature folders). The backend's feature graph (`graph.py` dependants) would refuse a move above something a feature
  depends on; D3's insert at a point is the first step.
- **Feature folders and nested folders** (answer 3). Phase D's folders hold placed components, one level. Feature folders must
  keep build order and the rollback bar's place, which makes them harder.
- **The rollback point saved in the file** (answer 2's other option). Phase D keeps it as view state on the device; saving it
  would need a Part field, and every placement of the Part would show it rolled back.
- **VR: drag and Move to...** (#16 is Flutter's in Phase D) and **Rename file...** (#20, "VR to follow").

**From earlier phases (still open):**
- A **Transparency** column in the desktop tree, once per-placement transparency exists (Phase C, 12.8 answer 7).
- Crumbs that act in the VR room tree's "in Rover > Mast" line (Phase C, 12.8 answer 9: read-only for now), and a room tree
  for nested rooms beyond what the Room scope gives (C7).
- Referencing other placed parts' geometry from a sketch made in context (X8 draws them, view only: 13.8 answer 7).

## Origin follow-ups (added 2026-12-16, from the O1-O5b assessment and O7)

What the origin work (`docs/origin-scope.md`, O1 to O5b) left out, copied from its section 14 when O7 closed (DIDSA-CAD #474, DIDSA-VR #126, merged 16 Dec) so that the list lives here. O7 built the cheap items
(the converter, the Flutter lost-axis label, a rack on an axis, the flaky planetary jobs test, clearing a Move Body's turn, VR's `origin.mates` and grounded-to-Origin
refusals); what follows was not built. None of it blocks anything; none is scoped beyond the sentence given.

**Not in scope of the origin work (new features, not consumers of it):**
- A **plane at an angle about an axis** (`PlaneType`): the obvious next use of `AxisRef`.
- **Helix about an `AxisRef`**: it needs a start direction too; an origin plane already gives a helix about Z.
- `NORMAL_TO_EDGE_THROUGH_VERTEX` / `PARALLEL_TO_FACE_THROUGH_VERTEX` taking an `AxisRef` / `PointRef` (they take a Body edge and vertex).
- `ComponentPatternAxis` from an occurrence's axis.
- Picking an origin by hand in VR's sketch frame (the 3d note of the sketch-origin plan; VR still has no orientation step).
- Showing other parts' Origins in 3D outside a mate picker (VR).

**DIDSA-VR gaps found after O5b (the O6 brief in `docs/origin-worker-briefs.md`; after the owner has tried O5b on the headset):**
- **Origin planes in VR's 3D.** The assembly's and a component's Origin planes are picked only from the tree's rows; nothing draws or hit-tests them in the world
  (the design table's `plane_markers.gd` does, for its own part). A mate to a plane is the most common Origin mate. Needs a hit spot on an infinite plane: draw the three squares at
  the assembly's scale and test the ray against each.
- **Mate to origin's reach.** Only the World tree's bar has it: not the tool wheel, the table's PARTS tab or a room's tree (their bars have no room for another label; a "more" overflow
  or a tablet-side button would give it room); refused for a nested component (O4's route takes top-level occurrences) and for a pattern copy.
- **The in-world Origin's visibility.** Drawn only while the Mates tool or Measure picks, for the assembly and the component under the laser; it ignores the "Origin, axes" and
  "Ref. planes" switches (a hidden item can still be picked in 3D, the tree rows follow the switches), and a pattern copy's own Origin has no 3D hover (its tree row works). Decide
  whether the switches apply to the pickers; D5 says the pickers may reach any part's Origin.
- **Measure to the assembly's own Origin** has no in-world dimension (no hit spot); the value shows on the tablet only.
- **Live sessions:** the lit Origin axes and Mate to origin send nothing to observers, and nobody has looked at what an observer should see.
- **VR's Move Body "No turn"** sends `rotation_angle_degrees: 0.0` (the axis stays, inert). Since O7 the backend clears a turn on an explicit `null` for both fields, so VR could send
  `null` for both and drop the axis from the row. Harmless as it is.

**Verification, not code (nothing of O5b or O7 has been tried on a headset or a device):** the laser's reach on a thin axis (0.02 m is a guess), whether a component's Origin
flickers as the laser moves between parts, the assembly's Origin at the world's centre being in the way, the tree rows under the mates tool, the look of the lit axes; the converter
and the backend-setup upgrade steps against the owner's real files and the Pi server; the backend-setup Docker line. No render test draws the Origin in 3D or the sketch's axis lines
(the render tests only guard the bars), and the per-frame hit test over the placed parts is not timed on a Quest.

**Found while building O7:**
- **Pattern's `axis` still reads `null` as "keep"** on `PATCH .../pattern-features/{id}` (the Move Body fields now use `model_fields_set`). Clearing a Pattern's axis is possible only by
  changing it; the same fix and test would do it.
- **Flutter's Circular Pattern edit** reads back an edge, a face and a sketch-line axis (`_patternAxisEntityFor`), but a `fixed_axis` (an Origin axis) is carried through the edit
  and not highlighted, and `_patternAxisSummary` has no text for it (the panel falls back to "Axis selected"). Read from the code; no widget test covers the pick.
- **Flutter's Move Body panel** has no button that clears a turn; deselecting the axis (tapping the pick again) used to leave the stored axis on the server and now clears it
  (`updateMoveBodyFeature(clearRotationAxis: true)`).
- **The converter** (`tools/origin_convert/convert.py`) is a one-off for the owner's version-1 files; once they are converted it can be deleted with its test and the
  `backend/tests/data/origin_convert_v1/` copies.
