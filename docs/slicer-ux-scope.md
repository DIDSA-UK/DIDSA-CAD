# Slicer: the plate and its controls — UX scope

**Status:** built (23 and 24 Dec 2026), except what section 11 lists under "Not built, or built differently". Never tried on a phone. Written 22 Dec 2026. Goes with `docs/slicer-scope.md`, which covers the engines, the main settings, the time slider and the warnings. The
pictures are mock-ups, not screenshots, but the times and weights in them are OrcaSlicer's own for that bracket.

**Owner:** see the plate, in different sizes; add parts, then add more; move, rotate and pattern them on the plate. Let the slicer do as much of the work as it can.

![Phone](slicer-ux/phone.png)

![PC](slicer-ux/desk.png)

## 1. The idea

**One screen, and the plate is the middle of it.** What sits underneath depends on one thing: is a part selected?

| | Nothing selected | A part selected |
|---|---|---|
| Bottom panel (phone) | Print settings, time slider, result | That part's tools |
| Tap | A part, to select it | The empty plate, or Done, to go back |
| Drag | The plate, to look around | The part, to slide it. Drag elsewhere to look around. |

- **Printer and filament stay at the top** in both.
- **On a PC** nothing swaps: parts on the left, plate in the middle, settings on the right, tools along the top.
- **A new user needs none of the tools.** A part arrives in the middle of the plate, sitting on it. Slice works straight away.
- **Everything can be undone.**
- **Owner:** it all happens inside DIDSA Design Tools, in the app's own screens and style. Neither slicer's own screens are ever shown.

## 2. The plate

It is drawn from the printer's profile, so it is always the real size.

- **Drawn:** the outline, a 10 mm grid, which side is the front, and any area the printer cannot use. The height limit appears as a faint box when a part gets near it.
- **Sizes vary a lot.** Orca's 1,160 printer and nozzle entries hold 152 different plate outlines, up to 1,000 x 1,000 mm. 39 entries are round and 119 have an area to
  avoid. All of that comes from the profile, so nothing is drawn by hand.
- **Changing printer keeps the parts** in the same layout around the middle. Any that no longer fit turn red, with **Arrange** offered.
- **A custom printer** asks for width, depth, height and shape, and draws it as they are typed.
- **More than one plate:** if parts do not fit, the app offers a second. Plates are tabs ("Plate 1", "Plate 2"), and each one saves its own file.

## 3. Adding parts

**+ Add part** offers:

- **From this project:** the solids in the open part or assembly (not built: use **Send to slicer...** in 3D modelling)
- **A file:** STL, OBJ, PLY, glTF and GLB; and with a DIDSA server connected, also STEP, IGES and `.didsa` (S1)
- **Recent**

**STEP, IGES and `.didsa` files (S1)** are read by the server, which makes a model of each solid as finely as **Send to slicer** does. They say their size themselves, so nothing is asked about units. No open design is touched.

- One solid goes straight on the plate. Several are listed with names and sizes; those hidden in the design are not ticked.
- With two or more ticked, here and in **Send to slicer**, one choice of three (S2):
  - **Separate parts**, unless another is chosen: each goes where there is room.
  - **Side by side:** separate parts, as far apart as they are now. Each still stands on the plate, so heights are not kept.
  - **One object:** "Printed in one piece, as it is put together. Parts that touch will be joined: hinges, wheels and other moving parts will not move." It is one part on the plate, with the assembly's name.
- An assembly's other files are looked for beside it, in the folders above it, and in the project used last. Those not found are named: choose them, or go on without. Where several differ and nothing says which one is meant, it is asked too, never guessed.
- The part keeps its mesh, so a saved plate opens and slices without a server. There is no **Update** for it; the list says that **Send to slicer** in 3D modelling keeps that link.
- Without a server: "STEP, IGES and DIDSA files need a DIDSA server." An older server is asked to be updated first.

A new part goes into free space without moving the others. If there is none, it waits beside the plate, marked "Not on the plate", until it is arranged or moved.

**Send to slicer...** from 3D modelling, when the plate already has parts on it, asks **Add to this plate**, **Start a new plate** or **Start a new print**.

**When the design changes,** the part shows "Newer version" and **Update** swaps it in place, keeping its position, turn and copies. Being able to do this is the main advantage
of having the slicer inside the CAD app.

**One object (S2)** sent from 3D modelling shows "Newer version" when any of its bodies has changed, or has moved among the others. **Update** joins it again and swaps the whole. A body that is gone from the design is named first, and Update leaves it out. When all are gone the object stays as it is.
The whole assembly moved or turned as one is nothing new. An object that is in pieces that do not touch says so, since each piece has to stand on the plate or on supports.

**The plate saves itself** as you go, with everything on it, and appears under **Recent prints**. The Slicer screen opens with the last one, also when there is no server; slicing waits for the server.

## 4. Moving and turning

| Tool | By hand | By number or button |
|---|---|---|
| **Move** | Slide the part with a finger or the mouse. It always stays on the plate and never floats. It clicks into line with the middle and with other parts. | X and Y, **Centre** |
| **Turn** | Drag the ring. It clicks every 15 degrees. | Any angle, -90, +90 |
| **Lay flat** | Tap the face that should go on the plate | **Best way up**, which the slicer works out |
| **Tip over** | | Quarter turns forwards or sideways |
| **Size** | | Percent or mm. "Shrink to fit" if it is too big. |
| **More** | | Mirror, keep here, rename, remove |

- **Every gesture has a button or a number too,** for accuracy and for anyone who finds dragging hard.
- **Resizing a CAD part shows a note:** "105% of the design. Holes and fits will change." The design itself is not touched.
- **Keep here** pins a part so Arrange leaves it alone.
- **Which way up matters.** Our bracket takes 1 h 38 min with no supports, but it has an overhanging lip. With supports it takes 2 h 40. Standing it on end, supports included, takes
  2 h 26 for about the same plastic. So the app tries other ways up in the background and says when one is clearly better. It suggests; it never turns the part by itself.

## 5. Copies and patterns

One **Copies** tool, three ways:

| | You give | It does |
|---|---|---|
| **How many** | A number | Adds them and arranges them |
| **Grid** | Across, back, gap | Even rows, exactly as asked |
| **Fill plate** | Nothing | As many as fit, and says how many |

- **Copies show as ghosts** until accepted. Ones that will not fit are red, and the button says how many will be added.
- **Copies stay linked:** resize or tip one and they all follow. **Make separate** breaks the link.
- **No circular pattern.** It is useful in a design, not for filling a rectangle.
- Say plainly what many copies means: "15 h 39 min. If one comes loose it can spoil the others."

## 6. Arrange

One button. It packs everything on the plate, leaves pinned parts where they are, and uses a second plate if needed. If the user has placed parts by hand, it can be undone in one
tap.

## 7. Problems, shown where they are

Uses the warning levels in `docs/slicer-scope.md` section 6.

| Problem | Seen | Fix offered |
|---|---|---|
| Hanging off the plate | Red as you drag | **Fix** slides it back on |
| Two parts overlapping | Both red as you drag | **Fix** separates them |
| Too tall | The part above the limit is red | Tip over, or shrink to fit |
| In an area the printer cannot use | The area and the part are red | **Fix** moves it |
| Overhang with no support | The overhanging area is shaded | Turn supports on, or best way up |

Tapping a warning turns the view to the part it is about. The first four stop slicing until fixed; the overhang can be printed anyway.

## 8. After slicing

The same plate, now showing layers, with a slider down the side to look through them. **Save** or **Share** at the bottom, **Back to plate** at the top. Changing anything marks the
result out of date rather than letting an old file be saved by mistake.

## 9. What the slicer does, and what we build

| Job | Who | Notes |
|---|---|---|
| Arranging, including on to more plates | **Orca, and ours where it cannot** | 60 brackets went on to 4 plates by themselves. Orca cannot keep a part in place, leave another gap than 2 mm, or be trusted on a round plate, so our own packer does those (session D1) |
| Best way up | **Orca** | It chose one way up; we compare the print times ourselves |
| Supports, layers, times | **Orca** | |
| Final check for edges | **Orca** | A safety net |
| Final check for overlaps | **We build it** | Orca misses them the way we send parts (section 10) |
| Everything seen and touched | **We build it** | Plate, dragging, the ring, ghosts, red parts, undo, the parts list |
| Live checks while dragging | **We build it** | Has to be instant, and work with no server |
| Even grids | **We build it** | Simple sums; Orca is told the exact positions |

**Orca is quick enough to feel instant:** arranging 60 parts and returning their positions took 0.1 s here, without slicing. A Raspberry Pi will be slower and adds the trip over the
network.

**With no server,** Kiri's slicing engine takes one part at a time and its arranging belongs to its own app. So offline needs a simple arranger of ours, using each part's rectangular
footprint. It will waste a little more space. The parts then go to Kiri joined as one model. **Built like that (F2),** with the arranger of session D2.

**Reused from the app:** the 3D view and its orbit and zoom, the ray and ring sums in `component_gizmo.dart`, the tap-to-pick code, the mesh file readers, the tool panel and the
phone / PC layout switch. The mesh viewer shows one mesh, so a view holding many movable parts is new.

## 10. What was tested

OrcaSlicer 2.4.2 from the command line with the Ender-3 V2 Neo profile and the 60 mm bracket:

| Check | Result |
|---|---|
| Two parts at exact positions, one turned 30 degrees | Placed exactly there |
| A 2 x 3 grid | Exactly right, with the catch below |
| Overlapping parts | Refused, but only after slicing |
| Part half off the plate | Refused |
| 60 copies | 4 plates of 15 |
| Positions only, no slicing | 0.1 s |
| Best way up | Stood the bracket on end |

**A simpler way was then found** (22 Dec 2026): move and turn the mesh ourselves and give Orca the finished plate with arranging off. Parts came out exactly where they were put, turned or
not. We use this, and Orca's placement list only for Arrange. **But overlapping parts sent this way are not refused,** so our own overlap check is a must, not a nicety.

**Two catches with the placement list:**

- In Orca's placement list, the first copy's position is absolute and the rest are **measured from the first**. Sending plain positions puts copies in the wrong place without an
  error.
- The list has no field for turning a part, so we send the part already turned.

One command with a turned part and `--ensure-on-bed` crashed Orca. We do not need that option, but it shows why it must run as a separate program.

### Several solids as one object (S2, 24 Dec 2026)

Tried before anything was built on it: 23 small assemblies, printed solid all through, with the plastic of every layer measured against the true shape. Solids that share a face, an edge or a part of their volume, one inside another, the same one twice, pins in holes with and without room, balls, and all of it tipped.

| What the slicer is given | OrcaSlicer 2.4.2 | Offline slicer (Kiri:Moto) |
|---|---|---|
| The solids' own meshes in one file | Right, all 23 | **Wrong without a word:** a face shared by two left 138 mm² of a layer out, two that overlap were printed twice there, one of two that meet at an edge was lost. Three were refused |
| Joined by the CAD kernel as it comes | Right | Still leaves areas out where faces are up to 0.0001 mm apart, as mates leave them, and a whole piece where two meet only at an edge |
| **Joined as we do it** | Right | Right, all 23: at most 1.4 mm² off in a layer |

So the server joins them, for both slicers, and the part keeps that one mesh:

- Solids up to **0.002 mm** apart touch and are joined. More than that stays apart in the mesh, but a gap below about **0.1 mm** is closed by Orca when it slices (since S3 the user can change that, see below), and one narrower than a line or so fuses in the plastic anyway.
- Two pieces that share only an edge are drawn back from it by 0.002 mm each, or the offline slicer loses one.
- **The result is checked** against the solids it was made of, along thousands of lines: a part left out, or room between a pin and its hole filled in, is refused in words, never sent. A mistake thinner than 0.07 mm would not be seen.
- **What it costs** on a cloud PC: 3 parts 0.1 s, 27 parts 0.4 s, 102 parts 1.5 s; a gear train of 10 solids 6 s, with 51,000 triangles before and 21,000 after. Up to 240 MB of memory. A Pi was not measured. At most 200 parts and 5 minutes.

An object that stands on one corner, with nothing under it, is refused by Orca as any part is.

**A saved print with one object** opens in an older app as a print with an ordinary part: whole, in its place, and it slices. It has no Update there, and if that app saves the print, the link to the design is lost for good. Tried with the app as it was before S2. Prints saved before S2 open as they did.

### Which gaps are closed (S3, 24 Dec 2026)

Orca's `slice_closing_radius`, measured in its G-code on the Ender with 0.2 mm layers: two blocks, a 5 mm pin in a hole (the gap is on each side) and a slot, each with 22 gaps from 0.01 to 0.6 mm. The three agree.

| Orca's radius | Our setting | Closed | Still open |
|---|---|---|---|
| 0 | 0 | None between two bodies, even at 0.01. A slot of 0.01 disappears | All |
| 0.049, what Orca takes when a profile does not say | 0.098 | Up to 0.095 | From 0.1 |
| 0.05 | 0.1 | Up to 0.1 | From 0.105 |
| 0.1 | 0.2 | Up to 0.2 | From 0.21 |
| 0.15 | 0.3 | Up to 0.29 | From 0.31 |
| 0.25 | 0.5 | Up to 0.5 | From 0.51 |
| 0.5 | 1 | All up to 0.6; 0.8 and 1 mm holes too | A 1.5 mm hole |

- **It is twice the radius, sharply.** A gap of exactly the setting may go either way (0.3 at 0.3: the pin closed, the blocks did not), and a round one may fuse at a single spot, so set it clearly below or above.
- **Sound as far as tried, a radius of 5 mm.** The bracket, a ring and an inside corner came out the same at every value up to 1 mm. We stop at 1 mm because more fills things that are meant.
- **What a large one fills:** slots and holes as in the table. Engraved letters 4 mm high (DejaVu Sans) lose detail at 0.3 and are gone at 0.5, 6 mm ones are gone at 1, and 10 mm ones have lost more than half of their outlines at 1.
- **What still joins two bodies at 0:** a larger **Outside size**, which Orca adds after closing gaps (0.3 closed a gap of 0.2), and a rim (**Bed grip** on), which runs across under the first layer. Both of Orca's ways of making walls keep the gap.
- **Sideways only.** A flat gap of 0.05 or 0.1 mm between two layers was gone at any setting, and one of 0.2 left one layer open, with 0.2 mm layers. Across a slope it counts as wide as it is sideways: 0.2 mm at 45 degrees is 0.28.
- **Two parts of the plate are never joined by it,** however close: only what is inside one part.
- **The offline slicer closes none,** not even 0.05, and has no setting for it, so it is not offered there.

**Not tested:** anything on a phone or a Pi, offline arranging, or this layout with a real user. The
settings are tight on a small phone, so try that early.

## 11. Decisions

| # | Question | Recommendation |
|---|---|---|
| UX-1 | Swap the bottom panel when a part is selected? | **Agreed by the owner, 22 Dec 2026.** A phone cannot show both and still leave room for the plate. |
| UX-2 | Can the app turn a part by itself for a better print? | No, only suggest |
| UX-3 | Do copies stay linked? | Yes, with Make separate |
| UX-4 | Different settings for each part on one plate? | **Agreed by the owner, 22 Dec 2026:** one set for the plate at first |
| UX-5 | Several plates in the first version? | No. Offer it with Arrange in stage 3. |
| UX-6 | A part overlaps another or is not on the plate: slice the rest? | **Owner, 23 Dec 2026:** no, the whole plate waits |
| UX-7 | Arrange with several plates | **Owner, 23 Dec 2026:** ask, this plate or all of them |
| UX-8 | ABS, ASA, nylon and PC on a printer with no box round it | **Owner, 23 Dec 2026:** allow it, and recommend an enclosed printer; small prints should not suffer too much. None of the owner's printers is enclosed |
| UX-9 | Bodies hidden in 3D modelling, when sending to the slicer | **Owner, 23 Dec 2026** (passed on by the manager)**:** not ticked by default is right |
| UX-10 | How many recent prints are kept on the device | **Owner, 23 Dec 2026** (passed on by the manager)**:** 30 prints and 500 MB is enough |
| UX-11 | Parts up to 20 MB are sent and sliced as soon as they are on the plate: also on mobile data? | **Owner, 23 Dec 2026** (passed on by the manager)**:** yes, no need to wait for Wi-Fi |
| UX-12 | From what size is the warping warning orange? | **Owner, 23 Dec 2026:** over 100 mm is fine |
| UX-13 | Update knows a reopened design by its ID and where it is saved, so a changed copy saved over the original would be taken for it | **Owner, 23 Dec 2026:** leave it like that; Update is only offered, and can be undone |

**Built by D2, 23 Dec 2026,** and different from the above:

- **Add part** opens a file. A part from a file says "105% of the original", one from 3D modelling "of the design".
- **More plates** come with copies, Arrange, "Move to a new plate" or "Add a plate". They are tabs over the top of the picture, so that they take no height from a phone's settings. An empty plate goes when you leave it.
- **Parts that no longer fit after a change of printer** have **Fix** or **Shrink to fit,** besides Arrange.
- **On a phone the Copies tool** has its Add button beside the part's name, where it is always in sight.
- **On a phone with little room** the tools are one row to slide along.

**Not built, or built differently** (found by the review of A to D3, R2, 23 Dec 2026):

- **An overhang is not shaded,** and **tapping a warning does not turn the view** to its part (section 7). The warning names the part instead. Shading needs the overhanging triangles, which nothing works out yet.
- **Other ways up are tried when asked,** not in the background (section 4): each is a whole slice. Where supports are needed, the warning offers **Try other ways up**.
- **After slicing,** Save and Share are under the layers, and **Back to plate** at the top, as in section 8. The slider has up and down buttons too.
- **Add part has no list of recent files** (section 3). Recent prints opens whole plates.
- **Update after a design was closed** works again once it is opened from the same file or project folder. Not on a phone for a file opened by itself, whose place the system does not tell us, nor for a part sent before the design was first saved: send
  it again. A copy of the file somewhere else is another design; one saved over the same file counts as that design.

## 12. Where it fits in the stages

The stages in `docs/slicer-scope.md` section 12 stay as they are. This adds:

| Stage | Plate work |
|---|---|
| **1. The simple screen** | The plate at its real size, one part: move, turn, lay flat, tip over, undo, off-the-plate and too-tall checks |
| **2. Time slider and warnings** | Problems shown on the part, better ways up suggested |
| **3. Send to slicer** | More parts, copies and grids, Arrange, size, several plates, update from the design, saved plates |
| **4. Offline** | Our own simple arranger. No best way up |
| **5. AI profiles and all settings** | Layer preview, custom plate sizes and shapes |
| **6. Later** | Settings for each part, VR (moving parts on a life-size plate by hand suits it well) |
