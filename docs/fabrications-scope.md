# Fabrications: scope

25 Dec 2026, finished 30 Dec 2026 on DIDSA-CAD `main` `5d2d668` and DIDSA-VR `2ed0675`. **Built and reviewed as a whole, 1 Jan 2027,** all but session I (end caps, gussets, base plates; American and aluminium sections): "As built" in section 4. It waited for the 3D sketch. The owner, 30 Dec 2026: "Sketcher is in, csv import should [be] in too. Some bug fixes are just being reviewed so let's finish the fabrications plan."
**Method:** `docs/how-we-build.md`. **Briefs:** `docs/fabrications-worker-briefs.md`. **The evidence** is in `docs/fabrications-investigation.md`: what others do (1.2), the joint trials (3.3), how it works (4.2 to 4.4), AI (5), sections and materials (6).

**What it is:** pick a section, pick lines, get a frame with proper joints, a cut list, masses and the bars to buy. SOLIDWORKS calls it weldments.

## 1. The owner's decisions (24 Dec 2026)

| # | Decision |
|---|---|
| D1 | A default joint for each kind of meeting, changed by tapping the joint |
| D2 | Europe and UK steel in full first, then America and aluminium, the rest later. **The user's own sections must be possible,** perhaps with AI's help |
| D3 | Members are separate bodies in one part. Turning bodies into parts and back comes later (roadmap) |
| D4 | The first release has bent tube, the cut list, CSV and bars to buy. End caps, gussets and base plates straight after |
| D5 | "Fabrication" in the menus; searching "weldment" finds it |
| D6 | Server, then Flutter, then VR, as for the 3D sketch |
| D7 | A plane square to a line, through a point **or at a percentage along the line** (30 Dec 2026: "I would usually create a plane using on point and normal to line"; "nx has a plane normal to line and percentage along same line") |
| D8 | Tables are built from the PDFs the owner supplied (30 Dec 2026: "Yes, build the tables from all these files"). One publisher is enough where there is no second. Aluminium and stainless sizes come in the first release. Tees wait for a proper table; American sections stay later |

**The planner's own choices.** The owner, 30 Dec 2026, on the second and third: "Accept both choices."
- **A plane square to a line is one tool** (session P): through any point, or along the line by percent or by mm from either end. Fabrications does not need it, because it always sets a section square to its line; Sweep does. The plane at a line's own end exists since 29 Dec (#593).
- **Where two lines cross, the bigger section runs through** and the other becomes two pieces (the investigation had: asked once). The dot at the crossing changes it.
- **Only straight lines, and bends between them.** An arc of a 2D sketch is refused with words; rolled members are later.

## 2. How it works for the user

Investigation, 4.2. The clickable model of joints and cut list the owner saw is described there; **its way of drawing is out of date.** In short: section first, then tap lines and see members at once; tap a dot to change a joint, with pictures of that very corner; tap a member to change its size, turn it or shift it; the cut list is always up to date.

## 3. In and out

| First release | Straight after | Later |
|---|---|---|
| Straight lines from 3D sketches, 2D sketches and body edges, mixed | End caps, gussets, base plates | Bodies to parts and back; rolled members along arcs |
| Tubes, angles, channels, beams, bars, flats, tees; typed sizes; the user's own sections | American and aluminium sections | T-slot, timber, Japan, Australia |
| Mitre, one runs through (either), flat to the face, cope, bent, open; three or more at a corner; weld gap | | Weld beads and symbols, wrap-round notch templates |
| Cut list, masses, CSV, bars to buy | | Drawings, stress checks, prices |
| Materials for the sections | | |
| AI plans | | AI choosing sizes for a load |
| A plane square to a line, anywhere along it | | |

## 4. How it is built

- **A feature in the part,** `FabricationFeature`: the sections it uses, its members, its joint choices.
- **Each member is a body named `<feature>#<member id>`.** The member id is worked out from its sketch and line, so adding a line renames nothing, and a whole sketch can be taken: new lines in it become members by themselves. `base_feature_id` already cuts at the first `#`.
- **The sizes used are copied into the feature.** A later change to our tables never changes a saved part.
- **A member remembers which way up it is.** The section's height points up (Y); for an upright member it points along the line that meets it, so that a portal frame's post and beam stand alike, else along Z. That choice is made once and stored: worked out afresh each time, a leg leaned over by a degree would suddenly turn by 90.
- **A joint choice is kept by the member ends that meet,** not by a number. If another member joins that corner later, the choice stays and the newcomer is cut back against the others. If one leaves, the rest keep the choice.
- **Identical pieces are found by shape and built once** (investigation, 3.3: 200 members of 10 different pieces in half a second or less).
- **Only bodies that changed are meshed and sent.** Today every body is, every time: 4 s and 22 MB for 200 members. This helps every part, not only frames (session M).
- **A member's material** is the body's own if it was given one, else its section's, else the part's.
- **The section catalogue is on the server,** with the formulas; both apps and the AI read it over the API.

**As built by session A,** where the briefs left it open:

- **Steel drawn along its top or a corner:** when the line itself misses the face or runs into a corner, the middle of the section decides between flat and cope.
- **A member that passes beside another is not cut.** With an anchor or a shift, two members can meet at a point and never touch.
- **Two members in one line** (within 5 degrees) are kind `mitre`, cut square at the point. Two that leave a point within 5 degrees of each other can only be `open`.
- **A bend with no radius** in the choice or the sketch gets 3 times the depth of the section, less where the lines are short. The radius is that of the middle of the section, wherever the line runs in it.
- **A bend is not made where another member meets the curve** (`bend_too_tight`): the corner goes by its default. A bend without a radius is made smaller first.
- **Mirror** turns over the section with its anchor and shift; `shift` and `anchor` are in the section's own axes.
- **A bottom rail of tees has its flange up,** as every level member does, so it is not mitred to the posts; the eaves and the apex are.
- **`shape_key` is worked out from where the fibres of the piece begin and end,** not from the corners of the solid as the brief had it: the kernel puts corners where the seam of a round face lies.
- **An option that names only some of the ends** (`joint_options`) comes first when it is the one in force. `ends` says which; none means that no single choice gives what the usual rules do.
- **An end on several members** at one place reports the kind of its first cut.

**As built (C),** the feature, its API and its file (`backend/app/fabrication/state.py`, `backend/app/document/fabrication.py`, `fabrication_routes.py`). What differs from "Agreed" in the briefs, or was left open there:

- **What a source names:** `line` is the flat form that a sweep's path has (`sketch_id`, `entity_type`, `entity_id`; `sketch_3d_feature_id`, `sketch_3d_line_id`; `edge_ref`). A copy made by a pattern is written with its row and column (`<pattern>#<i>,<j>#<line>`) in `line` and `except`, too; the plain number is taken as well.
- **`line_ids` are member ids,** the same rule as `id`. `up` of a member is the one in use, `state.members[...].up` the stored one; they differ only for a member that is `turned_over`.
- **More refusals:** `invalid_state` with `reason` (no state at all: a negative gap, two sources with one id), and in `POST` only `fabrication_failed` (the kernel made nothing). `line_missing` and `not_a_straight_line` say which `source_id`. In `PUT`, `not_a_straight_line` is for an edge that is new to the source; one that was straight and is no longer is `line_lost`.
- **`line_lost`** is also for a line that became a construction line, one without length, and a sketch whose plane is gone. `reference_reasons` says which. A line gone from a sketch that is taken whole is no loss: its member is not there, and its choices wait in the state.
- **One more warning: `not_built`,** when the kernel fails on the whole frame. The feature then has no bodies and can still be changed, and the part still opens.
- **A sketch later in the tree may be a source** if that makes no ring. The same body edge in two sources is one member, the later source's.
- **An edge's start and end go by where they are,** not by the kernel's direction, which can turn round when the body is built another way. A source on an edge has one field more, **`way`** (from its start to its end). It is stored when the frame is made or changed, and a source goes on from the one it has (or the one sent, if that lies closer along the edge, for Undo); so an edge that comes to lean the other way keeps its ends. An edge is sent by its number, and a source that had an edge keeps that one, wherever its number has gone; so **a source whose edge is changed needs a new `id`.**
- **`anchor: "origin"`** on a section without one is the middle.
- **"Heavier" in the usual order goes by the section's material,** not by one given to the body or the part.
- **`joint-options` also gives `ends`:** those that a choice for it must name (none if no one choice gives it). The list is empty when the ends sent do not meet any more. A way that the kernel cannot build is left out; the one in use stays, without `bodies` and with the warning `not_built`.
- **Two flat faces in one plane are made one** as for every body, once for each shape that members share.
- **A copy of a member made by a Mirror or Pattern feature** has neither the section's name nor its material; the part's material counts for it.
- **Deleting a sketch (or a body whose edge is used) takes the fabrication with it only when it has no lines of anything else** (`deleted_with`). Otherwise it stays with its other members and all that was chosen, its state as it was, and `line_lost` for what is gone; only what was made on the members that go (a plane on a face, a hole) goes too. This is not as for other features: the app has no Undo for a deleted feature, and a frame's joints would be lost for good. The list shown before a delete says all that goes, but not that a frame loses members. Lines that are lost already count as something else: a frame that loses its sketches one by one stays, empty.
- **A pattern or mirror copy that lies on another line** (a post on the mirror line) is no second member. A source or an `except` that names the copy is stored with that other line.
- **In a STEP file each member is a solid of its own,** with its name and material. Equal ones shared one solid there, which got the materials of all of them.
- **A fillet on a member, or a source on an edge, is found again as on any other body:** a member that moves far at once (more than about 5% of the body's size) loses it, and it is reported.
- `mass_kg` is exact to a millionth; Part Properties measures by itself and is out by up to 0.04% where round tube is coped onto round tube.
- 200 members, one joint changed: 0.1 to 0.2 s for the answer and the changed meshes together, in a cloud session (the aim was 1 s); made and first shown, 1.2 s.

**As built (L),** the cut list (`backend/app/fabrication/cut_list.py`, `backend/app/document/cut_list.py`). What was left open in the briefs, or goes beyond "Agreed" there:

- **The call:** `stock_mm` is 6000 if not sent; `by_section` goes by the section's name; `trim_mm` is cut off **each end** of a bar. A bar is bought at the shortest length that holds what is on it.
- **The answer** has `too_long` besides `items`, `bars`, `totals` and `not_counted`: items that no bar can give. Items and bars have `standard`; `material` is its name; `totals.mass_kg` is null when a piece has no material. `not_counted` is `[{feature_id, count}]`, by the feature that made the copies.
- **`handed`** is any piece whose mirror image is another piece, whether that other one is in the list or not.
- **A copy of a member** has its name and material: its own if given one, else the member's body's, the section's, the part's.
- **Copies that are not counted** also are those inside a body that was copied after others had been merged into it.
- **A member that Delete Body took away, or a Subtract used up,** is not sawn, and has no `item`.
- **`ends` are as cut on the bar that is bought:** a mirrored copy has the ends of its member the other way round, and the member's `mirror` choice is undone.
- **Fused copies that do not touch** stay bodies of their own and are counted.
- **A part that cannot be built** has no cut list (422), and its members no `item`.
- **While the part is rolled back** (an earlier feature is being edited) members and their copies have the section's name without a number: the numbers would cost a build of all that comes later, at each change.
- **In a `dry_run`** the numbers are worked out with the copies the part has now.

**As built (D),** the app (`client/lib/fabrication/`, `client/lib/api/fabrication_api.dart`, "Fabrication" in `part_screen.dart`). Pictures: `docs/fabrications-screenshots/`. What the brief left open, or is not as in it:

- **State outside `part_screen.dart`:** `fabrication_tool.dart` holds the frame as the user wants it, its Undo, and the one call that is on its way. What is tapped meanwhile goes in the next call. A line the server refuses goes out again with the reason, and out of Undo; without an answer the taps stay and the panel has "Try again". A frame whose making was never answered is looked for by its source ids, so it is not made twice or left behind.
- **`fabrication_state.dart` keeps the JSON it read,** so fields it does not know go back as they came. Section `s1`, `s2`... are reused when equal and dropped when no line has them.
- **While the tool is open the part's mesh leaves the frame out** and its members are drawn over it, as Wrap does; so a tap goes through a member to its line, and edges of the frame itself cannot be lines of it.
- **Done on a frame without lines** deletes it. What is built on it goes with it, and another frame may lose members: that is asked first.
- **A sketch that its Extrude hid** shows while a frame takes lines of it.
- **Whole sketch** takes the only sketch in view at once, and is then "Take sketch out". With several, the next line tapped says which. A line taken out of a whole sketch goes in `except`; lines of it that already have another section keep it.
- **A box takes the sketch lines in it,** and edges only when there is no such line: round a sketch on a body it would take both.
- **Why a tap did nothing is said in the panel,** not in a bar at the bottom: that covered Done.
- **The panel counts what the server built** (members and kg; "mass not known" when one has no material). Its other remarks (a loose end, a sharp corner) are "2 notes", to open.
- **A typed square or rectangular tube** gets the corner of EN 10219-2 (2, 2.5 or 3 times the wall) until a radius is typed.
- **Names** are the server's, with L's item number in front: "1 SHS 50x50x3 (2)" for the second body of item 1. (The pictures are from before L.) Named bodies are not counted, so "Body 2" stays the second other body. Part Properties lists no bodies, so there was nothing to name there.
- **Before a delete:** "Fabrication 1 stays, but loses 2 of its 3 members", for a sketch or body that is deleted by itself or with others.
- **D5, a search for "weldment", waits for E:** Add has no search yet.
- **A ribbon button of one long word** is made a little smaller: "Fabrication" broke in the middle.
- **200 members** (cloud session, no graphics card, so drawing is slow with or without them): a frame of the view takes 0.10 s with the lines alone, 0.12 s with the members shown while picking, 0.10 s after Done; the app's own share is about 20 ms in all three. A tap: 0.1 s for the answer, 0.2 s for the changed meshes. All 200 for the first time: 0.2 and 0.9 s.
- **The app has no dark theme.** The dark pictures are of the same screens in a dark Material theme.

**As built (E),** joints, members, lists and the search (`joint_card.dart`, `member_card.dart`, `cut_list_panel.dart`, `corner_picture.dart` in `client/lib/fabrication/`; `viewport_dots.dart`, `find_field.dart` in `client/lib/viewport3d/`). Pictures: `docs/fabrications-screenshots/e-*.png`. What the brief left open, or is not as in it:

- **A tap on a line that is a member opens its card.** With D it took the line out; that is "Take out" in the card now. Ctrl and click, or a box round members only, takes several. A box with any new line in it adds lines, as before.
- **Turning and placing** (the owner could not find them): "Change Member" is the first thing offered for a member tapped in the part, also from its menu in the view and in the tree. It opens the frame with the member's card.
- **The card's drawing is as seen from the end the line runs to.** Its points are the nine of the box, the centroid and the corners of the outline; the nine and the centroid are stored as `anchor`, a corner as `anchor` 5 with a `shift`.
- **What a card or a row of the cut list is about is blue,** the rest of the frame stays gold.
- **The pictures of a corner** have a colour for each member; the rows that are dragged for "who runs through first" show the same ones. They turn with the view, a moment after it rests.
- **"Same for the others like this"** makes them as this one at once, and every later change in the open card too. A corner that is a mirror image counts as like it.
- **Dots** keep 30 px apart; the open one and those with a warning stay longest. A warning's is a triangle.
- **"The usual way"** takes the choice for a joint away again. The gap of the whole frame is in the fabrication's panel.
- **The cut list of the part** is under Evaluate. A row there selects its bodies. The bars' settings are the app's, not the file's: another device has its own.
- **While a card is open, numbers of the cut list are not asked for:** `PUT .../state` takes `"numbered": false`, and the answer has no `item`. They cost a build of all that comes later.
- **The search** is in the Features tab of the phone's Start menu and in Add / "All features". Enter takes the first that can run. The words of other programs stand next to each entry in `kFeatureGroups` (`also`).

**As built (H1),** VR, the design table (DIDSA-VR #150, `scripts/design_table/fabrication/`): section window, lines and edges by laser, dots and small models of each corner, member changes, cut list window, and Create Plane "Square to line". Not there: typed sizes, making own sections, a search, saving the cut list as a file; a patterned copy of a line comes in only with its whole sketch. For a plane, a curve feature can't be picked as the line. Nothing was seen in a headset.

**As built (H2),** VR, the room and guests (DIDSA-VR #151). While a frame is open on the table it also stands in the world where its part is, at the model's scale there (true size at 1:1). It follows each change, and a pull on a joint or member opens the same choices. "Show in the world" turns it off; lines to put in are at the table only.

- **Guests see the open frame** (told when the presenter rests 2 s, or every 15 s at most), not the dots or small models, and see parts made with New part since they joined. A guest's token makes no frame.
- **The open frame in the room takes and throws no shadow** (157 ms against about 250 ms for 204 members, software GL).
- Not seen in a headset. Quest timing, guests on a phone, in a browser or over a slow line, and the load on a Pi are untested.

**Changed by the whole-plan review:** in VR, Delete in the Build tree is refused while a frame is open. A frame that was deleted on another device while it is open stays deleted: the next change says so, and Done and Cancel both close it (both apps).

**As built (D2),** the menus (`kFeatureGroups`): Start, Create, Modify, Copy and combine, Curves, Surfaces, with a "Recently used" row of four. A tap on a 3D sketch selects it and offers its actions; Edit, the tree or a double tap opens it. The owner asked in that session for the selection drawer's X to get a row of its own.

**As built (G),** the AI plan's `fabrication` step (`backend/app/document/ai_plan_fabrication.py`). What was left open in the brief, or goes beyond it:

- **A member may give a `family`** ("shs_hot"), where one size is sold hot and cold formed. Without it, the cold formed one is taken and the answer says so.
- **One joint for each point;** a second is refused, as only one would be made.
- **A joint's `order` with two or more lines** also narrows the joint to those lines, except for `through`.
- **A member as a body** is `<local_id>/<a>-<b>`, the two names either way round, and `/2` for the second piece of a line that is cut, counted from the line's first point as the sketch has it. A fabrication already in the Part has no members a plan can name.
- **The step's route** is `POST /parts/{id}/ai-fabrication-features`; its `sketch` is the real 3D sketch there, and the answer adds `member_bodies`.
- **The prompt** has the step and the sizes for any backend with `ai_plan.fabrication`, unless the Fabrications or 3D Sketch tool group is off: tool groups are on by default.

**As built (F),** the user's own sections (`backend/app/sections/`, `client/lib/fabrication/own_sections.dart`, `keep_section.dart`, `describe_section.dart`). What the brief left open, or is not as in it:

- **Server:** besides `from-sketch`, `POST /document/sections/from-plan {version, steps}` answers the same for the one sketch of an AI's plan, without touching the part; `/sections/outline` takes `shape: "own"` with `outline`. The feature name is `sections.own`.
- **A sketch must be one shape:** one outline with holes. Construction and stray lines are left out. A spline or ellipse becomes arcs within 0.01 mm.
- **"Use as a section"** is in the long-press (right-click) menu of a 2D sketch. **"My sections"** is at the top of the section sheet, with Name and material, Export and Delete for each, and Import, Export all, and "Describe or show a section". The library is this device's; a file carries it to another.
- **The "drawn by AI" mark is the library's only:** it shows in the section sheet, not on a member's card, in the part file or in the cut list.
- **The AI** gets its own short prompt, not the AI screen's. A PDF goes to Anthropic or OpenAI as it is; a local provider is asked for a picture instead. By hand, the request is copied or shared and the answer pasted or opened.
- **An AI plan's `fabrication` step can not name an own section:** the server does not have the library.
- **The origin of the sketch** is one more point on a member's card (`anchor: "origin"`).

## 5. What could go wrong

| Risk | Answer |
|---|---|
| **Speed,** above all on the Pi | Building is fast enough (investigation, 3.3). Meshing and sending is not: session M, before the app is built. The owner times the Pi with one command |
| A joint that cannot be made | Every kind tried on 30 Dec worked. One that fails falls back to a flat cut with a warning; the frame still builds |
| Bodies made from members by later tools | After a hole or a fillet the body keeps its id and material; the cut list gives the piece as it is sawn. A copy made by Mirror or Pattern is a new body: session L gives it its member's material and counts it |
| Wrong table values | Two sources for each family, and a check of area against the published kg/m |
| Users with the app already installed do not get new materials: the starter list is only written on first use (`client/lib/materials/material_seed_data.dart`) | Session B adds missing built-in ones once, without touching what the user changed or deleted |

## 6. Not tested

The investigation's 3.3 ("Not tried"), a phone, a real graphics card, a headset, the Pi, a spreadsheet program opening the CSV, and an AI model (drawing a section, writing the steps). The owner's list of checks is in the briefs, "Hand-over".
