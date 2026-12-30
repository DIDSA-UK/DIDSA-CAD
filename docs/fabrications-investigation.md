# 3D sketches and Fabrications: investigation

24 Dec 2026, on `main` `75c3859` (DIDSA-VR `6b8808f`). **Nothing here is built.** It gathers what other CAD does, what our code gives us, what was tried, the proposals,
and the owner's decisions (section 7). The two scopes made from it, each with its own briefs: `docs/3d-sketch-scope.md` first, `docs/fabrications-scope.md` second. **Method:** `docs/how-we-build.md`.

**Fabrications:** pick a steel (or other) section, pick lines, get a frame with proper joints, a cut list and masses. SOLIDWORKS calls it weldments. **3D sketch:** lines that are not all on one plane.

## 1. What the others do

Vendor help sites were blocked from the session, so this section rests on search extracts of those pages, not on reading them. Check a point before a decision hangs on it.

### 1.1 3D sketching

| Product | How you draw in 3D | Taken / avoided |
|---|---|---|
| SOLIDWORKS | On one of three planes at a time, Tab changes plane; a "space handle" shows the axes ([help](https://help.solidworks.com/2022/English/SolidWorks/sldworks/c_Space_Handles.htm)) | Avoid: you must keep track of a hidden "current plane" |
| Fusion | A manipulator: move a temporary plane, or pull along its axes ([help](https://help.autodesk.com/cloudhelp/ENU/Fusion-Sketch/files/SKT-3D-SKETCH.htm)) | Avoid: a widget to operate between every two points. Users call it [buggy](https://forums.autodesk.com/t5/fusion-support/3d-sketch-is-incredibly-buggy-and-dumb/td-p/12967469) and dimensions unreliable |
| Solid Edge | Z cycles a lock on the three axes, X on the planes; a Routing Path command joins two points ([blog](https://blogs.sw.siemens.com/solidedge/3d-sketching-the-future-of-sketching-in-cad/)) | Take: axis locks |
| Onshape | No 3D sketch; a Routing curve and separate curve features ([forum](https://forum.onshape.com/discussion/27127/what-is-the-official-3d-sketch-feature-of-onshape)) | A gap in a leading product |
| Shapr3D | 2D sketches only, with off-plane points projected in ([forum request](https://discourse.shapr3d.com/t/cross-plane-sketching/36041)) | A gap in the leading touch product |
| SketchUp | No planes to manage: the line turns red, green or blue when it lines up with an axis; arrow keys lock it ([help](https://help.sketchup.com/en/sketchup/introducing-drawing-basics-and-concepts)). On iPad the locks are tool modes that last one line ([help](https://help.sketchup.com/en/sketchup-ipad/line-tool)) | **Take: the best model for quick frames.** It has no dimensions that stay; we add them |
| VR research | ScaffoldSketch: strokes corrected to axes first, detail second ([paper](https://dl.acm.org/doi/fullHtml/10.1145/3472749.3474756)) | Take: snap to axes, never trust a steady hand |

**The common complaint** is a sketch called over-defined when the user knows it is not ([forum](https://3dswym.3dexperience.3ds.com/question/solidworks-user-forum/what-are-the-3d-sketch-limitations-of-solidworks-i-m-trying-to-create-a-flexible-weldment-and-suddenly-and-unreasonably-it-tells-me-the-sketch-is-overdefined-when-i-know-it-isn-t_FyBg_ov0Tc6Uu14kKnUtWA)).
We reproduced it, and found a way round it (3.1). The second is geometry that flips to a mirror image (Inventor users).

### 1.2 Frames

| | SOLIDWORKS | Onshape | Inventor | Fusion |
|---|---|---|---|---|
| Built in | Weldments, and the newer Structure System | Frames | Frame Generator | None found; add-ins only |
| Joints | Mitre, butt one way, butt the other; groups with a trim order number ([help](https://help.solidworks.com/2019/english/SolidWorks/sldworks/c_Examples_of_Trim_Order.htm)) | Default for all (mitre, butt, coped butt, none) with overrides per corner ([help](https://cad.onshape.com/help/Content/PartStudio/frame.htm)) | Separate mitre, notch, trim and extend commands | Butt, mitre, cope, bend |
| Placing the section | Pick a point of the profile sketch | Pick a point shown on the segment | Nine-point grid | Nine-point grid |
| Extras | Gussets, end caps, weld beads | Gussets, end caps, cut list | Notches | Bend tables |
| Own profiles | A file in a set folder, listed in the options | A tagged sketch | Published to a library; users report failures | Data file |

**What users dislike:** member order hidden in group numbers; changing a custom profile does not change existing members (SOLIDWORKS forum); a cut list that says
"1 to 76" without the section. **What nobody seems to include:** working out how many bars to buy. We found it only as a separate step.

**Onshape's "one default, override any corner" is the best joint model.** Take it, and put the override on the corner itself.

## 2. What we have to build on

| Need | Today | Verdict |
|---|---|---|
| 3D points and lines | `Sketch` is 5,600 lines written around x and y on one plane; so are its 1,570 lines of constraints and the client's solver | **A separate `Sketch3D`,** not a widened `Sketch`. Smaller, and nothing that works today is at risk |
| Solver | py-slvs does 3D points, distances, angles, parallel, midpoint, point on line | Good (3.1) |
| Using a 3D line elsewhere | `SketchOrEdgeRef` (sketch entity, body edge, curve feature) is what Sweep and the surface tools accept | Add a fourth kind. Sweep, Loft guides and planes then get 3D paths **for free** |
| 2D sketch lines as frame lines | The same reference type | A frame can mix 2D sketches, 3D sketches and body edges |
| Many bodies from one feature | Pieces are named `<feature>#0`, `#1` in order (`_register_solids`) | **Not good enough:** adding a line would rename the others, and materials, colours and mates would jump. Name each by its line: `<feature>#<line id>` |
| Materials | A material per body, used for mass and STEP. The library is in the Flutter app only, 22 entries. **No S235, S275, S355, 6082, 6060 or 6063** | Add them (section 6) |
| STEP | One product per body, with name, material and mass | Ready |
| AI | "Weldments" is a block of prompt text that says there is no such feature | Replace (section 5) |
| Old servers and files | An unknown feature type is refused when a file is opened | Fine: an old server says so, it does not lose anything |

## 3. What was tried

Real OCCT 8.0.1 and our patched py-slvs, in a cloud container, on bare shapes, not through the API. Scripts: `docs/fabrications-trials/` (`/opt/tools/cad-env/bin/python <script>.py`). **The Pi was not measured.**

### 3.1 The solver

| Tried | Result |
|---|---|
| A box, all 12 edges marked "along an axis", as ordinary parallel constraints | **Over-defined** (py-slvs result 5). This is the complaint in 1.1 |
| The same box, "along an axis" stored as *two points share a coordinate* | Solves; exactly 3 freedoms left, as it should. The 5 lines whose direction is already implied cost nothing |
| Grids up to 918 lines that way | Under 1 ms |
| Skew trusses held only by lengths | 90 members 3 to 5 ms, 180 about 25 ms, 300 about 100 ms. From badly wrong starting positions 90 or more did not solve |
| Change a width: 1500, 300, 5, 900 mm, with a 30 degree brace | Right each time; the brace follows |
| Flipping: 500 random changes to a skew point held by three lengths | None flipped. An impossible length is refused and nothing moves |
| "Along X" and "along Y" on one line | Collapses it to a point, so this pair must be refused **before** solving |
| Four equal legs, the fourth implied by the others | Still over-defined: the shared-coordinate method covers axes and planes only. The 2D sketcher's rule (an implied constraint is refused politely) is needed for the rest |

**So: "along X / Y / Z" and "in this plane" are never constraints that can fight. They are shared coordinates.** Dragging gets easy too: moving a post moves every point that shares its position, with no solver in the client.

### 3.2 Relations the sketch adds by itself (25 Dec, `solver_inferred.py`)

| Tried | Result |
|---|---|
| A stretcher with both ends on the legs, everything on one plane, written the plain 3D way | **Over-defined** (5), though nothing is wrong. "Point on line", "parallel" and "middle of" are two or three equations in space, and the plane already says one of them |
| The same, written *in the plane* when the points share a coordinate | Solves, 0 freedoms; legs 900 to 1200 and it stays level and on both legs |
| Perpendicular | One equation either way: fine. (Two nearly parallel lines told to be square do not solve: start near the answer) |
| An end in line with a point behind the plane | Takes two coordinates from it, one from the plane; follows when that point moves |
| A pulled copy, sharing two coordinates with its original | A table is 3 sizes and nothing else. Height 750 to 900 moves all four legs |
| A half portal mirrored about its driven middle | Two shared coordinates and one equation; half span 6000 to 7500 puts the far eaves at 15000 |
| **An angle on long members, in mm** | **Right answer, but called over-defined from about 3 m up.** The solver judges by a fixed number, and an angle changes very little per mm on a long line. Solved in units of the frame's own size: right from 10 mm to 40 m |

**The gate of 3D sketch brief A (25 Dec, `backend/app/sketch3d/`): passed.** Every kind of relation and size, in space, on a plane and with a line on an axis, at 10 mm, 1 m, 6 m and 40 m: with the two rules py-slvs says "solved" to all 252. In mm, at 40 m, it calls 11 of the 63 over-defined and does not solve another.
It still says it of a right answer when a relation lies in a *sloping* plane (parallel lines on a sloping face), where no coordinate is shared. **So its code is not used.** The app has its own equations with exact derivatives: an answer counts when all of them hold to 1e-9 of the sketch's size,
no line has lost its length, and no corner has turned over; what is implied and the freedoms are the rank of the same equations. **The other way round happens too:** a line running backwards along its slope is code 0 to py-slvs. The app's equations refuse it. No wrong answer was accepted, in the tests or in several minutes of random sketches and steps checked by formulas of their own.

**The last one is in the app today:** a 2D sketch with two 6 m lines and an angle between them comes back "not converged" (`solve_sketch`, code 5; 3 m is fine). Listed in the roadmap.

### 3.3 The joints

| Tried | Result |
|---|---|
| Areas of 7 hollow sections from our formula against catalogue kg/m | All within 0.2%. The catalogue figures were from memory, so a worker must check against a real table |
| Mitre of equal sections; 50 to 40 mm; a three-way cube corner | Valid, no overlap, and the right length each: 1,000 mm for the two-way ones, 988.3 mm for each member at the three-way corner of 50 mm tube (988.2 by hand). Corrected 25 Dec: the first script cut on the wrong diagonal, which the overlap test could not show. **A 50 to 40 mitre in 3 mm wall does not touch at all:** one wall lies inside the other. So unequal sections must not be mitred by default, and choosing it warns |
| Cope (fish-mouth) of round and square tubes on round and square, equal sizes included, at 45 degrees | 8 of 8 are one valid piece that touches and does not overlap; 140 to 560 ms each |
| One tube bent through a 3D corner, round and square | One valid piece, exact volume; 50 and 640 ms |
| Speed of plain cuts | A square tube with two cut ends takes 33 to 47 ms, round 13 to 15 ms. **200 members took 9.9 s** |

**Speed is the one real risk.** Two answers (tried on 30 Dec, below): build each different piece once (a frame has few), and rebuild only the pieces that changed.

**Tried on 30 Dec 2026** (`fabrications-trials/frame_trial.py`, `server_trial.py`), on this session's machine:

| Tried | Result |
|---|---|
| Every section as corners with a radius each: IPE 200, HEA 200, UPN 200 and a beam with sloping flanges, PFC 200x75x23, L 50x5 | Sound solids; areas within 0.1% of the catalogue figures I remember (a worker checks against real tables) |
| Square and round tube, IPE, channel and angle, each cut to an SHS, CHS, IPE 200, UPN 200 and angle post, at 90 and 45 degrees, with a gap of 0 and of 2 mm: 100 joints | All valid, one piece, no overlap, touching or exactly 2 mm apart; 8 to 94 ms |
| 3, 4, 6 and 8 members at one point in random directions, square, round, IPE and angle: in an order, and all mitred | All valid, no overlap. Mitred, **cutting one plane at a time takes 0.05 to 0.6 s for the whole corner; all planes in one cut took up to 14 times as long.** In an order, 8 members took 1.5 to 6.4 s: to be made faster. In the mitre of 8 angles one member touched no other |
| 200 members of 10 different pieces, each piece built once | 0.1 to 0.5 s. All different: 2 to 8 s |
| **The same 200 through the real server** | **`GET /mesh` takes about 4 s and 22 MB each time, although nothing changed:** every body is meshed again (16 ms each). The 10 pieces alone take 0.09 s |

**So the slow part is not the joints but the picture.** It is the same for any part with many bodies, and it is session M of the plan.

**After session M** (`mesh_cache.py`, `mesh.changed`), the same trial, before and after on one machine (the app asks by `POST .../mesh`):

| Asked | Before | After |
|---|---|---|
| 200 members, everything | 4.5 s, 22 MB | 1 to 2 s, 22 MB (10 shapes meshed instead of 200) |
| Nothing changed | 4.5 s, 22 MB | 0.02 s, 34 KB |
| **One of the 200 changed** (the aim: 0.3 s, 200 KB) | 4.5 s, 22 MB | **0.04 s, 145 KB** |
| A plate with 1600 holes and a small body: the first time | 16 s, 42 MB | 15 s, 42 MB |
| The same, the small one changed | 9 s, 42 MB | 0.03 s, 111 KB |

**What is left is not the picture:** when a feature with 200 bodies is built again, `_unify_same_domain` (`extrude.py`) checks and tidies each of them, about 2 s in all, also those that did not change and copies of one shape.
It is part of the call that changes the feature, not of `/mesh`. With the plate it is 9 s. Not timed: the Pi (`backend/tests/bench_mesh_changed.py`).

Several endless half spaces in one cut leave nothing at all: blocks of a sensible size do not.

**Built on 30 Dec 2026** (session A, `backend/app/fabrication/`). Measured with `fabrications-trials/speed.py`, nothing remembered, on that session's machine:

| | 200 members, 10 different pieces (goal 1 s) | One joint changed (goal 0.2 s) | 8 members at a corner, in an order (goal 1 s) |
|---|---|---|---|
| SHS 50x3 | 0.3 s | 0.08 to 0.10 s | 0.9 to 1.1 s |
| CHS 48.3x3, every rail coped onto round posts at both ends | **1.2 to 1.4 s** | 0.19 s | **1.15 s** |
| IPE 100 | 0.3 s | 0.07 s | 0.7 to 0.8 s |
| L 50x5 | 0.2 s | 0.06 s | 0.5 s |

- **Round onto round is a little over the goal.** One such cope takes the kernel about 50 ms, whatever the size, place or order of the tool; everything around it is a small part. The times vary by a third from run to run.
- **The Pi is not measured.** On the Pi, in the folder of `docker-compose.yml`, once the server is up to date: `docker compose exec -T cad-backend python - < docs/fabrications-trials/speed.py`
- Some 400 random corners of 2 to 5 members at typical angles, and 1,200 crossings of two members at any angle, some with a third ending there, of all eight kinds of section, mixed, in an order, mitred or by themselves: all valid, no overlap. Faults found that way were mended first. The kernel now and then leaves a cope out without a word, so each is checked, and tried again in another order.
- Bent members of open section come out sound, with the exact volume.

Not tried: the feature itself; the Pi.

## 4. How it would work

Two clickable models go with this document (links in the planning session): joints and cut list, and the 3D sketch from a blank screen (also in the repo: `docs/3d-sketch-model/index.html`). The first one's *drawing* is superseded by 4.1.

### 4.1 Drawing in 3D (third version; the owner: "feels quite good", draw / select / orbit works, but slopes needed a plane)

The first version used direct taps, a tile to place loose points on, and Z up. All three were wrong for this app: touch already uses a swiped cursor with a tap anywhere to click
(`SketchController.moveCursorRelative`, `_dispatchTap` in `sketch_canvas.dart`, `_moveSelectionCursor` in `part_viewport.dart`), loose points land at depths nobody meant, and the app is **Y up**.

**Point a direction, type a length, press Line.** One cursor, moved by a swipe or by the mouse. Everything after the cursor (what it sticks to, preview, typed length, commit) is one piece of code, so changing
from finger to mouse half way through a line keeps the line and the digits. Back on a finger, the cursor returns to the end of the line.

From the last point, coloured lines run along X, Y and Z. The cursor goes to the first of: an existing point, the middle of a line, a place on a line (typed number = distance from its nearer end),
else the nearest axis by angle. Along an axis it also stops level with points already drawn, and where it meets a line. Nothing is ever placed at a guessed depth.

**Plane: any angle, with no geometry needed.** The owner's point: axes and snaps alone cannot draw a sloping line freely. The plane is one the user **picks and sees**, never one the app guesses:
- **Plane** turns it on, starting with the one that faces you most; **Front, Right, Top** switch it, **Axes** turns it off. It passes through the last point and stays on from line to line. Edge on, it says so.
- Draw by eye, or type **length and angle**, or **across and up**. Type only one, and the other follows the cursor: at 75 degrees it stops level with the first foot, or where it meets a line. Angles catch every 15 degrees.
- **A line goes to the point it is aimed at, off the plane too, and the plane moves there with it** (the owner, 25 Dec: "It's common to connect up chains"). See "What catches the cursor". Between lines anything can be picked, and the plane moves to it. A first point can go anywhere on it.
- Keys: Tab turns it on and steps through; once a digit is typed Tab goes to the angle. Not `P`: that is perspective / orthographic.
- For the solver: a line drawn on Front keeps "same Z" as a shared coordinate (3.1), so it can never over-define.
- **In the app, not in the model:** pick any plane or flat face of the part as the plane (roof bracing, a sloping plate).

| | Finger | Mouse and keys | VR table |
|---|---|---|---|
| Move, click | Swipe, tap anywhere (as today) | Point, click | Controller tip within reach, laser beyond; trigger |
| Length | Small number pad that never moves | Just type | Number pad on the deck |
| Draw / walk | Line, Walk | Enter, Shift+Enter | Deck buttons |
| Lock | Auto, X, Y, Z buttons | Arrows, only while drawing: right X, up Y, left Z, down clears (X and Z keys are taken, and plain arrows turn the view today) | Right stick steps through, plus deck buttons |
| Slopes | Plane, then Front / Right / Top; tap the box to type | Tab | Deck buttons; the plane drawn as a glass sheet through the last point |
| Turn the view | Turn, then swipe (today's Orbit) | Middle drag | Grip, as now |
| Finish | Tap again on the spot, or Done | Click again, or Esc | B, or Done |

- **Walk** moves without drawing. 6000 across, 1500 up, Line gives a rafter from two plain numbers. Walk then "Start here" starts away from the origin.
- **Pull** copies the selected lines along an axis, with a count, and joins the *corners* (points where two or more selected lines meet), not loose ends such as feet. No line is ever laid over another.
- **Mirror** about a point or the middle of a line. A finished run stays selected, so Pull or Mirror is the next tap.
- **The view says in words what the next tap will do.**

Tried in a clickable model that starts with only the origin (link in the planning session), played by script and driven by simulated mouse, keys and touch at two screen sizes. Not on a real phone:

| Frame | Lines | Actions (swipe, tap, digit and button each count one) |
|---|---|---|
| Trestle, 900 mm legs at 75 degrees, two stretchers (Plane only, no construction) | 7 | 34 |
| Table, 1200 x 600 x 750, low rails at 150 | 12 | 30 |
| Portal frame, 12 m span, 4 m eaves, 5.5 m apex, 5 frames at 5 m | 32 | 31 |
| Support platform, 3000 x 2000 x 2500, 2 joists, 4 knee braces | 14 | 50 |

**Traps found, which the briefs must cover:**
- A blank sketch has no scale: the first typed length sets it and the view zooms to fit. The cursor must move *with* the view while it zooms, or a quick next swipe goes the wrong way (this happened).
- In the true isometric start view the near top corner and the far bottom corner of a cube coincide, and so do whole directions. **A 3D sketch opens turned a little to one side.**
- An axis pointing at the viewer cannot be picked; the view says to turn.
- Mouse back to finger left the cursor at the mouse's place (this happened too).
- With a mouse the view zooms under a still pointer, so "click again to finish" drew a stray line: until the mouse moves, a click means finish.
- After a Pull the plane had moved to the back of the frame and the front could not be picked.

**Also in version 1:** Box frame (width, depth, height), Split a line into bays, a bend radius on a corner, construction lines. **Later:** free arcs and splines, tangency, drawing on curved faces.

#### What catches the cursor

| What | Axes, automatic | Plane picked | Axis locked by hand (one line) |
|---|---|---|---|
| A point, or the middle of a line | The line goes to it | **The line goes to it, on the plane or off it.** "Stay on the plane" (G): stays, in line with it | Stays on the axis, in line with it. G goes to it |
| A line | A place on it; where the axis crosses it wins | In the plane: the same. Not in it: where it passes through the plane | Where the axis meets it |
| Level with a point | Along the axis | Across and up, each by itself, from points anywhere | Along the axis |
| Sloping lines nearby | - | Parallel, square; else every 15 degrees | - |
| The part: corners, middles of edges, hole centres, edges, flat faces | Yes | As points and lines above | The same |

**A Snap switch** (S) turns all of this off; the axes, the plane and typed sizes still hold. **A run carries on through existing points** and ends on its own first point, as in both 2D sketchers (`chain_first` in VR's `sketch_session.gd`, `_chainFirstPointId` in Flutter),
or by tapping again. The model first ended it on any existing point, which broke chains.

#### What is kept

**What caught the cursor is kept. What was typed becomes a size. What merely happens to match is not kept.** The view says it before the tap ("Will keep: along X, level with the point"), and a small mark shows it afterwards; tap the mark to remove it.
One *Infer* switch, beside Snap, turns the keeping off, as in 2D and VR. Differences from the 2D sketcher (`_combinedLineInference`), both because a point in space has three freedoms:
- **More than one may be kept at once,** as long as each fixes a different coordinate. 2D keeps one.
- **Level with is kept.** In 2D the guide line is only a guide. In a frame, feet level with each other must stay level.

#### Relations and sizes

| Kept by sharing a coordinate: can never over-define | Kept by an equation | Sizes |
|---|---|---|
| Joined | On a line; on the middle | Length |
| Along X, Y, Z | Parallel, square | Distance along X, Y or Z (keeps its side) |
| On a plane (Front, Right, Top through a point) | Equal length | Angle between lines |
| Level with (one coordinate), in line with (two) | In a sloping plane or face, or parallel to one | Slope from level, in degrees or 1 in n |
| A pulled copy with its original | Square to a face; in one line; crossing | Point to plane, point to line |
| | Mirrored; pinned | |

**New compared with 2D:** along Z and on a plane, level / in line with, in a sloping plane, square to a face, crossing, distance along an axis, slope, point to plane. **Not needed:** horizontal and vertical (they are "along"); tangent and
concentric (a bend is a radius on a corner). Two rules for the builder: an equation is **written in the plane when its points share a coordinate**, and the solver works **in units of the sketch's own size**. An inferred relation the sketch already implies is dropped silently, one the user adds is refused politely, as in 2D
(`redundancy.py`).

### 4.2 Fabrications

1. **Section first.** One sheet: recent and favourites on top, then family, then size, with a drawing to scale, kg/m and material.
2. **Lines.** Tap lines, a whole sketch, or box select. Members appear at once, joints chosen for you.
3. **Fix what you see.** Every joint has a small dot. **Tap a dot: the choices are pictures of that very corner.** "Same for the others like this" is one tick.
4. **Tap a member** to change it: `<` `>` steps to the next size down or up, turn by 90 degrees or by typing, the nine-point grid for where the line runs in the section, mirror for angles and channels.

| Joint | Choices | Chosen by default |
|---|---|---|
| Two ends (corner) | Mitre, first runs through, second runs through, one bent piece, open | Mitre if the sections are equal; else the bigger runs through |
| An end on a line (T) | Cut flat to the face, cope to the shape, set gap | Cope onto round, flat onto flat |
| Three or more | A short list in order: drag to say who runs through; or mitre all | Upright first, then bigger, then longer |
| Lines crossing | One runs through, the other becomes two pieces | The bigger runs through (changed 30 Dec, was: asked once) |
| Any | Weld gap, 0 unless set for the frame or the joint | |

- **Each member is its own body,** never fused, named by its line. The cut list, materials, colours, mates and STEP all need that. "Join into one body" stays a separate step.
- **Changing the sketch keeps every choice,** because joints and members are kept by line and point, not by number.
- **The size used is copied into the file.** A later change to our tables never changes a saved part.
- **Cut list:** item, quantity, section, material, long length, angle at each end, mass each and total. Identical pieces are grouped by geometry. Shown live, exported as CSV.
- **Bars to buy:** stock length and saw width in, bars and offcuts out. Small to build, and we did not find it built in elsewhere.
- **Later:** end caps, gussets, base plates, weld symbols and beads, notch templates to wrap round a tube, drawings, stress checks.

**VR's own advantage:** the frame at **true size** in the room. Walk round it, check a handrail against your hand, tap a joint with the laser. It is built on the table; the room view comes from what exists.

### 4.3 Where it lives: bodies, and parts when wanted

A fabrication is **a feature in a part**, so everything after it (holes, plates, brackets, mirror, pattern) works. The owner sees value in both bodies and parts; `docs/didsa-longterm-vision-and-model.md` section 7
already settled the shape: one tool that takes bodies out as parts, when the user decides. **Later, on the roadmap, for any bodies, not only fabrications:**

- **Send out as parts:** pick bodies. Each *different* piece becomes one part file, placed as many times as it occurs, in a new assembly.
- **Bring in as a body:** the reverse.
- To decide then: whether a sent-out part stays linked to the frame or stands alone.

**Needed from day one so that this stays possible:** stable member ids, and the grouping of identical pieces that the cut list and the speed fix need anyway.

### 4.4 The user's own sections

A closed 2D sketch, "Use as a section": name, material, insertion point. It joins the list and is copied into the file like any other.
**AI goes in front of that:** describe the section or give a picture, and it draws the 2D sketch for the user to check. That uses what exists (the in-app provider with the user's key, or the hand-off to another assistant), plus a prompt add-on.

## 5. The AI modelling tool

| Today | Proposed |
|---|---|
| Only 2D steps; frames are extruded and fused blocks | `sketch_3d`: named points with coordinates, lines between names, dimensions. A `box_frame` shorthand |
| Told "there is no weldment feature" | `fabrication`: lines, a section **by name** (`SHS 50x50x3`), material, joints by point name (`{"at": "front_left", "type": "mitre"}`) |
| - | The catalogue is given as families and sizes only when the Fabrications context is on |

- **It may not invent a size.** The server's dry run answers an unknown one with the nearest real ones, and the existing automatic retry uses that.
- **Named points are the point:** a model gets corners right by name far better than by index, and the user can read the plan. This is a judgement, not something tested; `tools/ai_eval` can test it.
- The dry run also reports loose ends, members shorter than their section and the total mass, so the assistant can notice a frame that does not hang together.
- The picture check, image input and the external-AI zip then cover frames with no new design.

## 6. Sections and materials

**The catalogue lives on the server** and both apps and the AI read it over the API. A family is a formula plus a table, so **any size can also be typed in.** The user's own drawn sections come second.
We enter dimensions from the standards and stockists' tables, with the source noted per family. We do **not** copy another project's data file.

| Group | Families | Standard |
|---|---|---|
| **Europe and UK, first** | Square, rectangular and round tube | EN 10219 (cold formed), EN 10210 (hot finished) |
| | Equal and unequal angle | EN 10056 |
| | Channels PFC, UPE, UPN; beams IPE, HEA, HEB, UB, UC | EN 10365 |
| | Flat, round and square bar; tee | EN 10058, 10060, 10059; EN 10055 |
| **North America, second** | HSS square, rectangular, round; pipe; L, C, W; flat | ASTM A500 / A1085, A53, A6. Inch names kept as written |
| **Aluminium, second** | Tube, angle, channel, flat | Stockists' sizes |
| **Later** | T-slot 20 / 30 / 40 / 45 (makers differ, there is no one standard), timber, stainless handrail tube, Japan and Australia | |

Outside corner radius of cold formed tube: 2.0 t up to 6 mm, 2.5 t up to 10 mm, 3.0 t above. These are the middles of EN 10219's allowed ranges ([digest](https://newsteelconstruction.com/wp/wp-content/uploads/digi/NSCTechnicalDigest2018/page_7.html)) and give the right masses.
EN 10365 has a 2026 edition; check which sizes it changes.

**Materials to add,** each with density, and strengths checked against a source before they go in:

| | |
|---|---|
| Structural steel, Europe | S235JR, S275JR, S355J2; for tube S235JRH, S275J2H, S355J2H |
| Structural steel, America | A500 Grade B and C, A1085, A992, A53 (A36 is there) |
| Stainless | 304L (1.4307), 316L (1.4404) |
| Aluminium | 6082-T6, 6060-T66, 6063-T6, 5083 (6061-T6 is there) |
| Timber, if wanted | C16, C24 |

Choosing a section offers the materials it is sold in. Names show both systems where one exists (316L / 1.4404); **equivalents are never swapped silently.**

## 7. The owner's decisions (24 Dec 2026)

| # | Question | Decision |
|---|---|---|
| Q1 | How 3D drawing works | One cursor for finger and mouse, starting from only an origin, with axes and a switchable plane: the owner tried both and they work well (25 Dec). Inferred relations, 3D relations and snapping to points off the plane or axis: yes, as in 4.1. A line goes to a point off the plane, and Snap can be switched off |
| Q2 | Which app first | Server, then Flutter, then VR, all inside the 3D sketch plan; fabrications starts after the owner has tried it on devices |
| Q3 | Joints | A default for each kind, changed by tapping the joint |
| Q4 | Sections | Europe and UK steel in full first; America and aluminium next; the rest later. **Custom sections must be possible,** perhaps with AI's help (4.4) |
| Q5 | Members | Bodies in one part. A way to turn bodies into parts and back, later, on the roadmap (4.3) |
| Q6 | In the first fabrications release | Bent tube, cut list, CSV and bars to buy. End caps, gussets, base plates straight after |
| Q7 | The name of the tool | "Fabrication" in the menus, "weldment" found by search |
