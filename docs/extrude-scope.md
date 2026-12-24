# Extrude: open sketches, and where it stops

Scoped 24 Dec 2026 on `main` `aea951b` (DIDSA-VR `48753bd`). Everything in section 5 is built (sessions A to G, 24 Dec 2026). **Method:** `docs/how-we-build.md`. **Briefs:** `docs/extrude-worker-briefs.md`.

## 1. What we are adding

1. **Extrude an open sketch** (a line, an L, a U, an arc, a spline) as a wall, boss or cut.
2. **Where it stops:** through all, and up to a face or plane, flat or curved.
3. **Extrude along a direction:** an edge, a sketch line or an axis. The server takes all three. What each app offers: 4.2.
4. **Thin Sweep:** closed profiles (tubes) and open ones (channels, gutters).
5. **Symmetric** in Flutter's Extrude panel. VR has it ("Both sides").
6. **AI modelling** can use thin walls, draft, through all and direction.
7. **VR:** all of the above, and choosing which profiles to extrude (left out of Phase 7).

Small fixes that go with it:
- A failed profile check (a network error) reads as "No sketch with a closed profile" (`_checkExtrudeEligibility`, `_checkRevolveEligibility`).
- Flutter never shows Thicken's "overlaps itself" warning.
- **Found while scoping:** a thin Revolve of an open spline is refused (`invalid_ring`) for Outward and Inward (section 3.1).

## 2. The owner's decisions (24 Dec 2026)

| # | Decision |
|---|---|
| D1 | The package is section 1, direction included. |
| D2 | Up to a **curved** face is in the plan. The session that builds it tests it before implementing (gate in brief B). |
| D3 | An open line's wall is **Side 1 / Side 2 / Both sides**, and the preview shows which is which. |
| D4 | A sketch with a closed shape and an open line uses the closed shape, as Revolve does, and the panel says so. |

**Chosen by the planner; the owner may change any of them:**

| # | Choice | Why |
|---|---|---|
| P1 | Side 1 is the **left** of the line as drawn, seen in the sketch | Something fixed is needed, and it must not change when a bend is added (3.1) |
| P2 | Through all is for cuts only, one way or both ways | A boss has nothing to go through |
| P3 | Draft works only with typed distances and no direction | Draft is worked out from the two distances; mixing them is untested |
| P4 | With a direction, distances are measured **along** it, and it always points to the sketch normal's side | As Extrude Surface; the arrow of a picked edge is not something the user can see |
| P5 | With a direction, wall thickness is measured in the sketch | The wall then keeps the shape that was drawn. Straight extrudes do not change |
| P6 | A face that does not cover the whole profile is refused, never guessed | A solid that silently runs on to the far end is worse than a message |

## 3. What was tried

Trials on real OCCT 8.0.1 in a cloud container, on bare shapes, not through the API. Scripts: `docs/extrude-trials/` (`/opt/tools/cad-env/bin/python <script>.py`, each under a minute).

### 3.1 Open walls: no single method is enough

Two ways to get the wall's flat cross-section, 20 or so shapes each:

| | 2D offset (`thin_profile.py`, what Revolve uses) | Thicken a short wall, take its flat base (`shell_ops.thicken_shell_to_solid`) |
|---|---|---|
| Lines, arcs, sharp corners | Right | Mostly right. **Wrong** for a 15 degree corner (1.4% of the area, called valid) and a tight inward spiral (refused) |
| Splines, line + spline | **Broken** (self-crossing face, or part of the wall) | Right |
| Wall too thick for the bend | Refused | Sometimes returned as a bad solid |

- So: the 2D offset for chains of lines and arcs, the short wall for chains with a spline or an ellipse arc, and **the same checks on both**: one valid face, a sensible area, no overlap.
- **Which side is positive flips.** `BRepOffsetAPI_MakeOffset` puts a positive offset on the **right** of a bent chain; `_straight_offset` puts it on the **left** of a straight one. Used as is, adding a bend
  to a line would move the wall to the other side. Revolve does not notice, because it measures against its axis. The short wall is always left. Side 1 must be **measured**, not assumed.
- `BRepCheck_Analyzer` calls a tight spline's overlapping wall valid. `BRepAlgoAPI_Check(shape, False, True)` sees it: about 20 to 110 ms for lines and arcs, up to 2.1 s for a tight spline.
- Reproduced through the API: thin Revolve of an open spline gives 422 `invalid_ring` for Outward and Inward, and 201 for Symmetric (whose shape was not checked). The new cross-section fixes it.

### 3.2 Up to a face, flat and curved: works

Method: make the prism far too long, cut it with the face (`BRepAlgoAPI_Splitter`), keep the piece that touches the start. If the kept piece still reaches the far end, try again with the face **extended**
(plane, cylinder, cone, sphere, torus); if it still does, the face does not cover the profile: refuse.

| Case | Result |
|---|---|
| Slanted flat face smaller than the profile | Right with the extended face (3000 mm3, exact) |
| Cylinder from outside; hole wall from inside | Within 0.01 mm3 of the hand calculation |
| Sphere, cone, torus, spline face | Valid, no overlap (no hand calculation) |
| A cylinder face only 3 mm long | Right with the extended face |
| Profile wider than the cylinder, beside the torus, face behind the start, start plane crossing the face | Refused, as it should be |
| Profile wider than a spline face | Refused: a spline face is not extended |
| Slanted direction to a slanted face | Right |
| Boss up to a cylinder, sphere, cone, torus and hole wall, then fused | One solid each time, volumes add up exactly |

**The gate (session B, before building):** passed; no curved kind is left out. `docs/extrude-trials/up_to_face_gate.py` runs the product's own `trim_to_face` on 40 cases and compares each solid with an independent sum over the cross-section.

| Case | Result |
|---|---|
| Start plane lying on the end face | Refused: there is nothing to extrude |
| Start plane touching a slanted face or a cylinder along an edge of the profile | Right |
| Start plane touching a cylinder along a line through the middle of the profile | Refused: it would be two solids that touch in a line |
| Half-cylinder groove; hole wall in two halves, near and far, also with a profile longer than the hole | Right, and it stops at the half that was picked |
| Profile wider than the groove; half beside a rounded top edge | Refused |
| Fillet face; STEP faces, also a cylinder stored as a spline; lofted, swept, extruded and turned splines; an offset surface | Right when the face covers the profile. Splines and offsets are not extended |
| Two profiles, one covered | Each is trimmed on its own; the uncovered one is refused |
| Profile with a hole; open wall; slanted direction, up to a cylinder, sphere or cone | Right |
| A face that folds back over itself | Refused when the fold is in the way |

- Random check: 650 faces (crumpled splines, tori, part cylinders, cones, spheres) at random slants gave no bad solid. Two checks do it: the piece stands on the whole profile and does not reach the far end, and no part of it faces back.
- **A line against a spline face that crosses itself can make the kernel run without end,** so rays are used only on cylinders, cones, spheres and tori.
- **A longer surface that is met before the picked face is not used** (the near side of a hole when its far side was picked): refused.
- One end takes 0.01 to 0.2 s here. The Pi was not measured.

### 3.3 Direction and thin Sweep: work

- A flat cross-section pushed at a slant is valid, with a flat rim. Today's thin method (hollowing) also survives a slant, but measures the wall square to its face, so the two differ (2080 against 2279 mm3 at 45 degrees). Hence P5.
- An open line, an open U and a square tube swept along a square corner and along a bend: exact volumes, one valid solid.
- **Closed** rings: circle and ellipse right. A closed shape mixing lines and splines is refused by `ring_for_closed_wire` (`offset_failed`), so today's thin Revolve refuses it too. A smooth closed spline came out with the right area, but
  the overlap check complained and nobody has looked into why.

### 3.3a What session A found, and built differently

- **The overlap check is our own,** not `BRepAlgoAPI_Check` on a prism: the section's boundary is sampled and tested for crossings, with OCCT's check on the flat face beside it. On the tight spline it finds folds the prism check misses, in
  0.04 s instead of 2 to 5 s.
- **Why the checker complained about a smooth closed spline:** it gave up (`BOPAlgo_OperationAborted`), it found nothing. It does the same on a solid extrude of that spline, and on open spline walls. Fusing and cutting with those is exact.
- **Hollowing a prism does not work for lines mixed with splines:** the case tried came back as the solid block. A closed wall is instead two open walls that meet end to end.
- **Area:** a wall outside a tight bend can be 3.5 times length x thickness and right. The limits come from the bends of the line itself.
- A spline wall's section takes 0.1 to 0.5 s here. The Pi was not measured.
- **The kernel's 2D offset with sharp corners can crash the whole process,** not only fail: on random shapes, about one closed profile with an arc in 55, one open line with an arc in 300, and straight lines that cross themselves
  or have two corners under about 8 degrees in a row. `main` called it for every thin Revolve. It now runs in a helper process (`offset_process.py`), where a crash is a plain `offset_failed`. All other rings came out the same as on `main`
  (3,900 random shapes).
- **The 2D offset can also leave out a stretch of the wall** and still give a valid face with a sensible area, so points beside the whole line are tested.

### 3.4 Not tried at the time of scoping

Since then sessions A and B covered all of these with tests, **except** real STEP files from customers (only ones the kernel wrote itself) and every time on the Pi.

Sketches on the XZ and YZ planes, custom and flipped planes (the side rule must hold on all of them); real sketch splines through the API; faces of imported parts; a start plane lying exactly on the end face; several profiles up to one face;
walls overlapping themselves on purpose; closed sweep paths with an open profile; the time any of this takes on the Pi.

## 4. The API

In the briefs document, "Agreed between sessions". Every new field is optional, so old files load unchanged and `SCHEMA_VERSION` stays 2.

### 4.1 The panels, as built in session C

- A refused Confirm leaves the Extrude and Sweep panels open with the reason on screen. Before, the panel closed and what was typed was lost.
- Back leaves the pick of the end face, then cancels the panel, as Esc does. Before, Back went past an open Extrude panel.
- Symmetric shows with every server: it is only the two distances, set by the app.

### 4.2 What each app offers

| | Phone | VR | AI plan |
|---|---|---|---|
| Direction | X, Y, Z, or a picked straight edge, sketch line or Origin axis (F2). A face's axis made elsewhere is kept | A picked straight edge, sketch line or Origin axis (G). While editing, an edge only if the server can show the part as it was before the Extrude | Axis or sketch line |
| Up to a face or plane | Yes | Yes. While editing, a face can be picked only if the server can show the part as it was before the Extrude; else planes only | No (section 6) |
| Through all, one or both ways | Yes | Yes | Yes |
| Which profiles to extrude | As before | Yes, new, Sweep too | As before |
| An Extrude or Sweep that is left out | Says why in its own panel, and "Left out" on its row in the tree (F1) | Says why on its Build row | - |

- In VR "Both sides" is the wall's word when the sketch is an open line, so the depth's own choice is then called "Symmetric depth".
- An AI plan's thin Revolve or Sweep walls the outer outline only; holes are dropped, as in the panels.
- The server refuses a new or changed end or direction from a feature **later** in the tree (F1). One that a file has already still works.

## 5. Sessions

| | Work | Repos |
|---|---|---|
| **A** | Backend: walls from open sketches, direction, thin Sweep, the Revolve fix | DIDSA-CAD |
| **B** | Backend: through all, up to face | DIDSA-CAD |
| **C** | Flutter: the panels, and the two small fixes | DIDSA-CAD |
| **D** | AI modelling, backend and app | DIDSA-CAD |
| **E** | VR | DIDSA-VR |
| **F** | Fixes from the whole-plan review; the direction pick on the phone | Both |
| **G** | VR: an edge as the direction | DIDSA-VR |

A, then B (both change `extrude.py` and `router.py`). Then C, D and E can run together.

## 6. Left for later

- **Rib:** an open line that grows until it meets the part. Needs B first.
- Draft on a thin wall, with a direction, or with through all / up to face.
- Several open lines in one sketch; lines that branch (a T). Extrude keeps Revolve's rule: exactly one chain.
- Up to next; an offset from the end face; up to a vertex; different end rules on the two sides.
- The same end rules for Extrude Surface, and up to face for Revolve.
- AI modelling choosing a face to stop at (needs a face selector for a face that does not exist yet).

Looked at and left out, because they have nothing to do with Extrude: Circular Pattern's Origin axis on edit, and the bevel-pair cancel test that fails now and then. Both stay in `docs/roadmap.md`.

## 7. Checks the owner is asked for

Nothing of this plan has been tried on a phone, a headset, a Pi or with a real AI.

**Phone**
1. Draw one open line, Extrude it. Is it clear which is Side 1 and which Side 2, and does Both sides sit on the line?
2. Cut a U-channel with an open U. Cut a hole Through all, then make the part thicker: does it still go through?
3. Boss with Ends at: Up to face. Pick a flat face, then a round one. Is it clear when a tap picks the face and when it picks a body? Do Back and Flip do what you expect?
4. Does the panel fit a small phone with everything on (Thin, Up to face, Direction)?
5. Sweep an open U along a path (a gutter), and a closed shape as a tube.
6. Turn the network off and open Extrude: "Could not check the sketches" with Retry.
7. Break an up-to-face Extrude by moving its sketch. Does the tree say so? Then edit it and Cancel: is it as before?
8. Direction, "Pick an edge or line": is it easy to hit the edge you mean, and is it clear which one is lit?

**Headset**
1. The same walls, ends and a direction from the design table. Can you aim at the end face, an edge and a sketch line without the Targets pick getting in the way?
2. Is the options panel too long now?
3. A sketch with two shapes: pick one of them. Edit that Extrude, change the depth, Apply: is it still only that one?
4. Edit on the phone what you made in VR, and the other way round.

**Raspberry Pi**
1. How long does the preview of a wall along a spline take (0.1 to 0.5 s in the cloud)? Up to a round face (0.01 to 0.2 s)?
2. The first wall with sharp corners starts a helper process that stays (about 80 MB, 0.4 s in the cloud). Is there memory for it beside the rest?

**A real AI**
1. "A U-channel, 2 mm wall, 40 long": does it draw one open line with a thickness, not the outline?
2. "A plate with four through holes": does it use Through all?
3. A drafted boss, and something at a slant (a direction). Does the summary say in plain words what will be built?

**A STEP file from a customer:** an Extrude up to one of its faces.
