# 3D sketch: scope

25 Dec 2026, on DIDSA-CAD `main` `75c3859` and DIDSA-VR `6b8808f`. **All of it is built and merged** (29 Dec 2026); what was built differently is under "As built" in sections 4 and 5, and the check of the whole plan in the briefs, "Whole-plan review". **Method:** `docs/how-we-build.md`. **Briefs:** `docs/3d-sketch-worker-briefs.md`.
**The evidence, the drawing rules and the solver trials are in `docs/fabrications-investigation.md`** (this scope's parts of it: sections 3.1, 3.2 and 4.1). This document says what is decided, what is in and what is out.

**What it is:** a new item in the feature tree, "3D Sketch": points and straight lines anywhere in space, with relations and sizes, drawn on the part. It is for frames, handrails and paths. A Sweep can follow it, a plane or an axis can use it, and
**Fabrications** (`docs/fabrications-scope.md`) will build on it. Fabrications does not start until the owner has tried this on their own devices and said it works.

## 1. The owner's decisions

| # | Decision | Said |
|---|---|---|
| D1 | One cursor for finger and mouse, starting from only an origin. **Draw, Select and Turn** are a switch | "actually feels quite good. The toggle between draw, select and orbit work" |
| D2 | Two ways to draw: along the **axes**, or on a **plane** the user picks and sees | "works well with the switch between plane and axis mode" |
| D3 | Relations are added by themselves, there are relations only 3D needs, and the cursor catches points off the plane or axis | "my feeling is yes" |
| D6 | **Snap goes to points off the plane,** and a **Snap switch** turns catching on and off | "toggle to turn snap on/off. Do snap to points off plane. It's common to connect up chains" |
| D4 | Server first, then Flutter, then VR, all in this plan | Accepted |
| D5 | The user must be able to go from finger to mouse without thinking about it | "The move from touch to m&k should feel smooth" |

**Assumed, and easy to change:**
- "Stay on the plane" (key G) makes this one line stay on the plane, in line with the point, instead of going to it.
- An axis the user has **locked** by hand lasts one line, so it wins: the line stays on the axis, in line with the point, and G goes to the point.
- A run ends only when it closes on its own first point, as in both 2D sketchers, or by tapping again. It carries on through other existing points, so zigzag bracing is one chain.
- An angle that only *caught* at 15 degrees is not kept; a typed one is.
- The name in the menus is "3D Sketch".

## 2. How it works for the user

The full rules, with the table of keys and buttons, are in the investigation, 4.1. In short:

1. **3D Sketch** in the Add menu opens on the part, with the origin as the only point. The view turns a little to one side.
2. Point, type a length, press **Line**; the tick ends the run, as in the 2D line tool. The small **plus** beside a typed number adds another distance before drawing: 6000, plus, 1500, Line. **Plane** turns a visible plane on; then type a length and an angle, or across and up.
3. A line goes to the point it is aimed at, on the plane or off it, and the plane moves there too. **Snap** and **Infer** are two switches, as on the VR table: Snap is what catches the cursor, Infer is what is kept.
4. The view always says what the next tap does, and what will be kept.
5. A finished run stays selected: **Pull** and **Mirror** copy it.
6. In **Select**, tap a line to see and change its sizes and relations.

**The clickable model is the reference for feel:** `docs/3d-sketch-model/index.html`. Open it in a browser. Its script is a worked example of the rules, not code to copy line by line: it has no server and enforces no relations.

## 3. In and out

| In this plan | Later |
|---|---|
| Points, straight lines, construction lines | Free arcs, circles, splines; tangency |
| A bend radius on a corner | A different radius each side |
| Axes; Front, Right, Top; any plane or flat face of the part | Drawing on curved faces |
| The relations and sizes in section 4 | Distance between two skew lines; sizes driven by formulas |
| Catching the part's corners, middles of edges, hole centres, straight edges, flat faces | Curved edges |
| Pull with copies, Mirror, Box frame, Split a line into bays | Patterns inside a sketch |
| Use in Sweep and the surface tools' paths, planes, axes | Lines of a 3D sketch as Extrude profiles |
| AI plans can make one | AI editing an existing one |
| Flutter and VR | Other apps |

## 4. Relations and sizes

**The rule: what caught the cursor is kept, what was typed becomes a size, what merely happens to match is not kept.**

| Relation | Kind in the file | How it is held |
|---|---|---|
| Joined; along X, Y or Z; on Front, Right or Top; level with; in line with; a pulled copy with its original | `same`: two points share some of x, y, z | Shared coordinates. Cannot over-define |
| On a line; on the middle | `on_line`, `middle` | Equation |
| Parallel, square, equal length, in one line | `parallel`, `square`, `equal`, `in_line` | Equation |
| In a plane or flat face; parallel to one; square to one; on a straight edge | `in_plane`, `beside`, `square_to`, `on_edge` | Equation, against the part |
| On a corner, a hole's centre, the middle of an edge | `follow` | The point takes that position |
| Pinned | `pinned` | The point does not move |
| Mirrored | `mirror` | Two shared coordinates and one equation |

"Where a line passes through the plane" needs no kind of its own: it is `on_line` plus `same`.

**As built (brief A), where it says more than the agreed text or departs from it:**
- **`middle` also takes three points** (the middle one first, no line). `split` needs it: nothing else keeps points evenly spaced on a sloping line. An app only has to show it.
- **`split` does not cut the line.** The points lie on it, and it keeps its sizes and relations, so a chord stays one member.
- **The user's own come before what the cursor added.** A size that an inferred relation already gives is accepted, and that relation goes (`dropped`) or loses the axes that are said twice (warning `relation_narrowed`). `already_implied` is for what the user's own things say.
- **`pull`'s later copies are held by `mirror`,** so one size spaces them all. What `pull`, `mirror`, `split` and `box` add is not `inferred`.
- **An angle** is measured from the corner two lines share, or else each from its `a` to its `b`.
- **Deleting a line leaves no stray points (brief S).**
  - An end that no other line uses goes, with every relation and size on it, and so does a point without a line that loses a relation or size with what goes.
  - Such a point stays only when it is `pinned`; when it has a `follow`; when the user put it on a line that is still there (Split, or an `on_line` or `middle` that is not `inferred`), until that line goes; or when a size measures from it to a line, or to a point that a line uses, **and that size holds something**: without the point, something that stays could move more. So the corner that carries a box frame's width stays while other corners take the width from there. The end of a typed sloping line goes, and so does the far end of a Pull, with the Pull's own size. One that is on a line only by an `inferred` relation goes.
  - What such a point passed on is kept. Points that were level only by way of it get an `inferred` `same`, and lines that were `parallel`, `in_line` or `equal` only by way of the deleted one an `inferred` relation of that kind; the ids are in `made`. A relation it had with the part or with a line moves to a point that was level with it, under the same id (the first corner drawn on a face has the `in_plane`; the next corner takes it over); a `square`, `beside` or `square_to` of a deleted line moves to a line parallel to it. Nothing moves.
  - Not kept, because no relation can say it: a point above the middle of a line when that middle goes; the spacing of the later copies of a Pull when a whole copy between them goes; that two halves mirror each other, when the point they are mirrored about goes (the end of a centre line, say); that points are on a face that cannot be found at that moment.
  - Deleting only a size or a relation takes a point only when nothing at all is left on it.
- **A copy that lands on a point that is there** (`pull`, `mirror`) uses that point and, unless something else holds it, ties it to its original, so it also loses that freedom.
- **Lines that start exactly in a row or square,** given an angle or a relation that turns them, could go either way: they always go the same one, upwards if they can.
- **`to_plane` and a face that moves past the point:** the state cannot say which side it was on. Whoever solves after a change of the part gives the old plane too (`steps.solve`, `before`).

| Size | Kind | |
|---|---|---|
| Length of a line | `length` | |
| Distance along X, Y or Z between two points | `along` | Keeps its side |
| Slope of a line in Front, Right or Top | `slope` | From level (on Top, from X). Keeps its quarter. Shown in degrees or as 1 in n |
| Angle between two lines | `angle` | |
| Point to a line, point to a plane | `to_line`, `to_plane` | |

**Points or lines from a CSV file** (29 Dec 2026, asked for by the owner; the app only). In the menu at the end of the bar, and "CSV" on the ribbon. X, Y and Z in mm, or a heading line that names the columns and their units; at most 1,000 points. Then: join them with lines
in the order of the file or not, and "Z is up in the file". With the heading `x1,y1,z1,x2,y2,z2` each row is a line instead, in any order, for frames that branch (at most 1,000). Lines join where their ends are at one place; one that ends partway along another does not. The points are free to move, as any other. Where there is a point already, that one is used. A line that can not be read refuses the whole file and is named. One Undo takes it all away. The code: `client/lib/sketch3d/points_csv.dart`. The AI is told of it, in the app and in the hand-off to another AI (`sketch3DDrawingText`): when to write such a file, and how the user brings it in.

## 5. How it is built

- **A separate model, `Sketch3D`,** in `backend/app/sketch3d/`. The 2D `Sketch` is not widened (investigation, section 2).
- **The sketch lives inside its feature** (`Sketch3DFeature`), not in a store of its own as 2D sketches do. The body cache, copying a part, and following faces and edges all work by walking a feature's fields, so they should need little new code. Undo and loops do need some: brief B.
- **One call per action.** `POST .../edit` takes a list of steps and answers with the whole solved sketch. A Line is one round trip, which matters on the Pi.
- **The client makes the ids** of new points, lines, relations and sizes, so that one call can add a point and a line that uses it.
- **Pull, Mirror, Split and Box frame run on the server,** so Flutter, VR and AI cannot differ.
- **What catches the cursor is worked out in the client,** because it must follow the finger. The rules are written twice (Dart and GDScript) and held together by one file of cases, `docs/3d-sketch-cases.json`, as label placement is (`docs/sketch-label-placement-cases.json`).
- **Dragging uses no solver in the client:** the server says which coordinates are shared, so the client moves those together, and the server solves on release.

**As built (brief B), where it says more than the agreed text or departs from it:**
- **What it follows is the part as it was before the sketch.** What a later feature made is refused (`invalid_step`, `reference_not_upstream`), and so is a corner it only changed (`lost_reference`), so an app shows the part at that point of the history while the sketch is open. A thing of the wrong kind is `not_flat`, `not_round`, `not_straight` or `wrong_part`.
- **A bend is made in a path only when both its lines are in it.** Otherwise the line runs on to the sharp corner. A bend that no longer fits is left out, with the sketch's warning. As a boundary of Fill Surface, lines are always sharp.
- **A profile does not twist:** at each corner and arc it turns by the smallest rotation. So round a closed path that is **not flat** it can come back at another angle than it left; that is refused (`sweep_failed`). Flat closed frames work, also with bends.
- **Undo goes by the id of the relation or size, not by the index in the old state** (as `remember_replaced_refs` does): an index may have moved on since, and an id is used once. What a sketch had is remembered until the server lets go of the part.
- **The plane of each `to_plane` size is saved beside the state** (`planes` in the native file, in no answer), or the side would be lost when a face moves past the point. `steps.edit` takes `before` too, for a sketch that could not be solved.
- **An edit starts from the sketch where the part has taken it,** and saves that. A read or a rebuild saves nothing.
- **Loops:** `depends_on_this_feature` with `index` from `edit`, with `feature_id` from `PUT state` and from the update of another feature. Sweep, and an Extrude with an end or a direction, keep their own errors, with that as `reason`.
- **A deleted line or point** is in the later feature's `reference_reasons` as `line_missing` or `point_missing`; the feature is left out. A `PointRef` takes any point and `origin`; an `AxisRef` a line. The X axis of a 2D sketch does not take one. A plane square to a line at one of its ends is `normal_to_line_at_point` with `sketch_3d_line_ref` and `sketch_3d_point_ref` (bug report of 29 Dec; `plane.sketch_3d_line`). Square to a line through any point, or anywhere along it, is `square_to_line` (30 Dec; `plane.square_to_line`), which the app makes when the server lists it. A 2D sketch takes its points and lines as references that follow it (`convert.sketch_3d`; no dependency on the 3D sketch, as between 2D sketches).

**As built (brief D), where it says more than the brief or departs from it:**
- **The space cursor's place is kept by `DrawingPointer`,** not by the viewport: the viewport hands out swipes, mouse places and its camera. Its view is without perspective while a 3D sketch is open.
- **The sketch is painted over the 3D scene,** so a line behind a body is still seen.
- **A new sketch is on the server from the start.** Cancel, or closing with nothing drawn, deletes it.
- **Fit and Reset in the part view count 3D sketches** (not 2D ones), and the view is fitted after closing when some of the sketch is out of sight.
- **Undo goes to the server as `PUT state`,** and Redo waits until the server has answered. When a call got lost, the whole sketch is sent before the next edit; closing says so if that fails too.
- **Select is only a start:** a line shows its length and can be deleted. The words leave out Pull and Mirror until E turns `Drawing.offersCopies` on.
- **Not done, now in brief E:** the drawing plane on any plane or flat face, and catching the part's corners and edges. A bend made elsewhere is drawn as a sharp corner. No tool takes a 3D line from the view yet: it says so. The filter `:sketches` still means 2D sketches in both apps (`docs/assembly-tree/spec.md`).

**As built (brief E1), where it says more than the brief or departs from it:**
- **The planes are XY, YZ and XZ for the user;** the tables above and the server still say Front, Right and Top (`front`, `right`, `top`). Only the view cube shows those.
- **A tap in Select is for what is under the finger,** unless the finger has moved the cursor since the last tap: then it is for what the cursor is on. In Draw nothing changed.
- **Lines and points add up; a relation or a size is selected alone.** A size opens for typing at once. Delete takes the size that is open before it takes the selection.
- **The sketch is kept clear of the bar** of what is selected when Select is opened, so the view does not move when the bar comes. Going from Draw to Select starts with nothing selected.
- **Cancel ("put the sketch back") is in the menu at the end of the app bar:** the 2D sketcher has no such button to follow. Snap has no icon in the app yet, so it is a grid from Material's set.
- **A dragged point moves in one plane:** of those it is free in, the one that faces the user most. Turn the view for the others.
- **What was typed or dragged is a guess until the server answers.** Undo of it is sent, but it is not offered for Redo before that: `PUT state` does not solve.
- **Not done, for E2:** making relations and `to_plane` sizes to the part. The app shows and deletes those that are there, and changes the sizes. No arc shows an angle between lines that do not meet: a thread joins them.

**As built (brief E2), where it says more than the brief or departs from it:**
- **Each tool is a mode of its own** (`DrawTool`, `sketch_3d_tools.dart`) with its boxes on the pad, a dashed preview, "Will make n lines", and Cancel. Afterwards the app is back in the mode the tool was started from. Turn keeps the tool open.
- **Pull has two boxes, Apart and Copies.** Joined corners get a third line, so a bend there is taken off, and the app says so.
- **A mirror goes through the point under the cursor,** and the view does not follow the preview while you aim: the far side can be out of sight until it is made.
- **Box frame starts from the picked point,** or from the origin in an empty sketch. Its three directions are X, Y and −Z at first; the axis keys turn them round. They show no plus sign: that is for adding a distance (brief E4).
- **Split leaves the line whole** and puts points on it, as the server does. The app offers 200 bays at most.
- **Bend shows the largest radius that fits.** The faint sharp corner stays, because it is the point the sizes hold.
- **What a step made is selected,** unless you selected something else before the answer came.
- **A step that would pass 1,000 lines,** the most the server takes, or that would make nothing, is not sent: the app says why.
- **In the part view** `lineSegments` still run from corner to corner, for picking and references; `lineCurves` is what is drawn.

**As built (brief E3, steps 1 to 5: the part in the sketch), where it says more than the brief or departs from it:**
- **What is near** is what is near the cursor, and what is near where the line would end without the part: the rules are asked twice. So a line along X still meets a face that the cursor is only beside.
- **Centres of round edges are read from the mesh** and agree with the server to 1e-13 mm. An arc under about 30 degrees can have too few points, and then has no centre (60 with an older server).
- **On a part, an empty sketch does not start at the origin by itself:** the first tap says where, and that can be the origin.
- **Numbers on a picked face go from its corner nearest to the tap.** On a plane feature they go from its origin.
- **To put a relation or size to the part on something else,** select it, tap the other thing and take what is offered. One Undo brings the old one back.
- **Hidden things are not caught,** and nothing is while the part is hidden with its button. Edges of imported meshes are left out: the server has no name for them.
- **Not done: step 6,** 3D lines and points in other tools. It is a PR of its own.
- **By itself the view goes no closer than it was** on a part, and the origin only counts for it once a line uses it. Zoom to fit shows the sketch.
- **The numbers of the edges** (found by E3, put right afterwards): an edge's number in the mesh is not its number in the body after an edge without length, which the mesh leaves out: the tip of a cone, the pole of a ball, a corner where three rounded edges meet. The JSON of `/mesh` now has `edge_ref_indices` and `edge_kinds` ("line", "circle", "ellipse", "other"), and `MeshDto.fromJson` turns every edge id into the body's number, for all tools. The sketch then catches every straight edge and every round one's centre. From an older server, without the lists, it leaves out what it cannot be sure of, as before.

**As built (brief E4), where it says more than the brief or departs from it:**
- **The word "Walk" is only in the code now** (`walk`, `walked`), and in the names and notes of `docs/3d-sketch-cases.json`, which no user sees. Those are unchanged, so VR's reading of them is too.
- **The plus has a place of its own that is kept free while a line is under way,** so nothing moves when it comes. On a plane it is the place of the button that changes between length and angle, and across and up: that button is there until something is typed. It would have wiped the number anyway.
- **By touch there is no moving by eye any more:** the plus needs a number. Shift+Enter still does both.
- **The tick stands on the pad all the time,** grey when no line is under way. In 2D it comes and goes.

**As built (brief F), AI plans:**
- **The server turns a plan's `sketch_3d` step into the sketch** (`ai_plan_sketch_3d.py`), for the dry run and for `POST .../ai-sketch-3d-features`, so the two cannot differ. A line's id is its two point names, sorted and joined by `-`.
- **A size that only says what the coordinates and axes already give is left out.** One that disagrees moves points, and the dry run says so.
- **A plan cannot use a 3D sketch already in the part.**

**As built (brief E3, step 6: 3D lines and points in other tools):**
- **A line is taken** as the path of a Sweep or Swept Surface, a guide of a Loft or Loft Surface, the axis of a Revolve, Revolve Surface, circular Pattern or Move Body, the direction of an Extrude, a Pattern or Move Face, and a boundary of a Fill Surface. **A point** as one of the three points of a Plane, and as the origin of a 2D sketch. Each was tried on a real server.
- **Not taken, because the server does not:** a line as the X axis of a 2D sketch, the profile and the alignment points of a loft, the tool of a Split. The app says so by the tool's name. Mirror, Measure, mates and component patterns take no line of a 2D sketch either.
- **A Revolve's axis has to lie in the plane of its sketch,** as before; the app now says so in words.
- **Plane and Fill Surface work on what is selected,** so after one of them is chosen from the menu a tap selects a 3D point (or line) and does not open the sketch. A tap on nothing ends that. With a mouse, Ctrl and a click select one at any time.

**As built (brief G4, the server), what it sends:**
- **`GET .../assembly-mesh.glb?include_sketches=true`** (`glb.sketches` in `api_features`). The file's own `extras.sketches` is `{part_id: [{feature_id, is_3d, hidden, lines}]}`, once for a part however often it is placed. `lines` are polylines, each `[x1, y1, z1, x2, y2, z2, ...]`, in the part's own frame and in mm. The nodes of such a part have `extras.part_id`.
- **Every placed part already had a node,** without a `mesh` when it has no body. The brief said it had none; it was the VR app that left those out. So that is unchanged.
- **`hidden`** is saved hidden, or used up: as a profile, a section, a path, a guide or a boundary of a body or surface. A line that only gives an axis or a direction is not used up, nor is a sketch of which nothing came (an open profile, say). **An observer of a live session gets the rest, not the hidden ones** (`docs/live-sessions-scope.md`, section 7).
- **Left out:** construction lines, loose points, and a sketch with nothing else in it. Text comes as its outlines.
- **A sketch that no longer solves** keeps the shape it had. One whose plane is lost is left out: nothing says where it is.

**As built (VR, briefs G1 to G5), where it says more than the briefs or departs from them.** The details are in the bodies of DIDSA-VR PRs #140 to #145.
- **The same 75 cases** hold VR's rules to the app's. The aim is the tip of the controller near the sketch, else the laser.
- **VR can not yet,** where the app can: take a 3D point as the origin of a 2D sketch; change the points of a plane or the axis of a Revolve afterwards; use 3D lines in the surface tools, which the table does not have.
- **"Show sketches" for one part** lasts until another document is opened. It is not saved and has no Undo.
- **A part with only points or construction lines** is kept, but nothing of it shows in the world.

**As built (whole-plan review), where it changes the above:**
- **A bend that was left out already stands in the way of nothing.** An edit is refused only for a bend that it sets itself, or that fitted before it. It comes back when there is room beside the bends that are made. `warnings` names every bend that is left out, not just the first.
- **A corner with a construction line stays sharp everywhere,** also when the other line is not one. The app drew half an arc there.
- **A `dry_run` of `edit` is no change** to a live session: `X-Document-Revision` stays.
- **An app from before this plan** can not list the features of a part in which a Loft is guided by a 3D line: it takes every guide for a line of a 2D sketch. Nor can it show the warning of a 3D sketch. The server can not tell which app asks. So the apps have to be updated with the server.

## 6. What could go wrong

| Risk | Answer |
|---|---|
| "Over-defined" when the user knows it is not: the common complaint about every rival | Shared coordinates, and the two rules in the investigation, 3.2. Brief A tries them first, through its own code |
| The solver is wrong or slow on large skew frames | 90 to 300 members were tried, 5 to 100 ms (3.1). **From badly wrong starting positions 90 or more failed;** 30 solved. So a big change of size goes in stages, from the last good positions |
| The cursor feels wrong on a real phone | Only simulated touch was tried. **The owner tries brief D before E starts** |
| `part_viewport.dart` and `part_screen.dart` are huge | The editor is a new screen that uses the viewport through one small new interface |

## 7. Not tested

A real phone, a headset, the Pi, and a real mouse and keyboard in the app. The full list is in the briefs, "R1. DIDSA-CAD".
