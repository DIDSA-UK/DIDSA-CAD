# 3D sketches and Fabrications: investigation

24 Dec 2026, on `main` `75c3859` (DIDSA-VR `6b8808f`). **Nothing here is decided or built.** It gathers what other CAD does, what our code gives us, what was tried, and proposals for
the owner to choose from (section 7). After that come two scopes, each with its own briefs: `3d-sketch` first, `fabrications` second. **Method:** `docs/how-we-build.md`.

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

### 3.2 The joints

| Tried | Result |
|---|---|
| Areas of 7 hollow sections from our formula against catalogue kg/m | All within 0.2%. The catalogue figures were from memory, so a worker must check against a real table |
| Mitre of equal sections; 50 to 40 mm; a three-way cube corner | Valid, no overlap. A 50 to 40 mitre leaves a step |
| Cope (fish-mouth) of round and square tubes on round and square, equal sizes included, at 45 degrees | 8 of 8 are one valid piece that touches and does not overlap; 140 to 560 ms each |
| One tube bent through a 3D corner, round and square | One valid piece, exact volume; 50 and 640 ms |
| Speed of plain cuts | A square tube with two cut ends takes 33 to 47 ms, round 13 to 15 ms. **200 members took 9.9 s** |

**Speed is the one real risk.** Two answers, to be tried first in the fabrications plan: build each different piece once (a frame has few), and rebuild only the pieces that changed.

Not tried: a joint with four or more skew members; copes on open sections (angle, channel, I); a weld gap at a cope; tapered flanges; anything through the API; the Pi.

## 4. How it would work

A clickable model of these ideas goes with this document (link in the planning session).

### 4.1 Drawing in 3D: "the line knows which way it is going"

One rule in both apps, no planes to manage. From the last point, three coloured rails run out along X, Y and Z. The next point goes to the first of:

1. an existing point, midpoint, line, corner or edge of the part, or the origin;
2. the nearest **rail**, when the pointer is close to it. The line is then "along X" and stays so;
3. otherwise a faint **working tile** through the last point, facing the way you look most.

Lengths run in round steps while you point, and **typing a number at any time sets the length.** A rail that points almost straight at you is switched off, with "turn the view to draw along Z".

| | Phone | Desktop | VR table |
|---|---|---|---|
| Place | Tap; correct the length on the number pad that is already open | Click, or type and Enter | Trigger. Within reach the controller's tip draws; further off, the laser |
| Look around | Drag | Middle mouse, as now | Grip, as now |
| Lock | Chips under the thumb: Auto, X, Y, Z, Tile, Free | Arrow keys as in SketchUp: right X, left Y, up Z, down clears. X and Z are taken (construction, zoom) and the arrows turn the view today, so only while a line is being drawn | Right stick left / right steps through the same list while a line is being drawn, plus deck buttons |
| End the run | Double tap, or Done | Esc or double click | B, or Done |

**Faster than drawing line by line:**
- **Pull a copy:** pick lines, pull along an axis: copies at the far end, with posts between. A base rectangle becomes a box in one move.
- **Box frame:** width, depth, height, done.
- **Split** a line into equal bays; **Mirror** and **Pattern** as in 2D.
- **Bend:** a radius on a corner, for bent tube and handrails. It belongs to the corner, not to an arc the solver must hold.

**Version 1 has** points, lines, bends, construction lines; along X / Y / Z, in plane, length, distance along an axis, angle, parallel, perpendicular, equal, midpoint, point on line, joined; live references to 2D sketches and the part.
**Later:** free arcs and splines, tangency, drawing on curved faces.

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
| Lines crossing | One runs through, the other becomes two pieces | Asked once |
| Any | Weld gap, 0 unless set for the frame or the joint | |

- **Each member is its own body,** never fused, named by its line. The cut list, materials, colours, mates and STEP all need that. "Join into one body" stays a separate step.
- **Changing the sketch keeps every choice,** because joints and members are kept by line and point, not by number.
- **The size used is copied into the file.** A later change to our tables never changes a saved part.
- **Cut list:** item, quantity, section, material, long length, angle at each end, mass each and total. Identical pieces are grouped by geometry. Shown live, exported as CSV.
- **Bars to buy:** stock length and saw width in, bars and offcuts out. Small to build, and we did not find it built in elsewhere.
- **Later:** end caps, gussets, base plates, weld symbols and beads, notch templates to wrap round a tube, drawings, stress checks.

**VR's own advantage:** the frame at **true size** in the room. Walk round it, check a handrail against your hand, tap a joint with the laser. It is built on the table; the room view comes from what exists.

### 4.3 Where it lives

A fabrication is **a feature in a part**, so everything after it (holes, plates, brackets, mirror, pattern) works. "Send members out as part files" can come later for those who want an assembly.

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

## 7. For the owner to decide

| # | Question | Recommended |
|---|---|---|
| Q1 | How 3D drawing works | 4.1: rails and typed lengths, no plane to manage; the tile only when nothing else fits |
| Q2 | Which app first | Server, then Flutter, then VR, all inside the 3D sketch plan; fabrications starts after you have tried it on your devices |
| Q3 | Joints | A default for each kind, changed by tapping the joint |
| Q4 | First sections | Europe and UK steel in full; America and aluminium in the next session; the rest later |
| Q5 | Members | Separate bodies in one part, not an assembly of files |
| Q6 | In the first fabrications release | Bent tube, cut list, CSV and bars to buy: yes. End caps, gussets, base plates: straight after |
| Q7 | The name of the tool | "Fabrication" in the menus, "weldment" found by search |
