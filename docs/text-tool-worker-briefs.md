# Text tool: what is wrong, what is missing, and the worker briefs

Method: `docs/how-we-build.md`. Line numbers are for DIDSA-CAD `eeaad17` and DIDSA-VR `5b7708d`. Replaces `docs/text-tool-3d-viewport-scope.md` as the plan (that one records how the tool was first built).

## Progress

| Session | Work | Model, effort | Why | Repos | Starts when | State |
|---|---|---|---|---|---|---|
| **0** | Misshapen letters, lost holes, the panel losing what was typed | (the planner) | | DIDSA-CAD | | Built, in the PR that brings this document |
| **A** | The server lays out the text itself: real letter height, lines, alignment, spacing, bold and italic, symbols | Strongest, medium | A shared API; the geometry is proven (below) | DIDSA-CAD | 0 merged | Not started |
| **B** | The app's Text panel for all of that, and a live preview | Mid-tier, high | Settled; three files, and two very large ones touched in a few places | DIDSA-CAD | A merged | Not started |
| **C** | The same in VR, and changing a text after it is placed | Mid-tier, high | Follows B's rules | DIDSA-VR | A merged (may run beside B) | Not started |
| **D** | Text along a curve | Strongest, high | Written after A and B, if the owner wants it | DIDSA-CAD | B merged | No brief yet |

Reviews: each session does `/code-review high` on its PR and `/code-review medium` on the fix commit.

## Scope

### What was wrong (fixed in session 0)

Measured against each font's own outlines, before the fix:

| | Volume error before | After |
|---|---|---|
| Letters extruded alone | -28% to +19% | 0.0% |
| Raised on a plate | -37% to +56%, and "M10" in IBM Plex Mono refused | 0.0% |
| Engraved in a plate | -39% to +42% | 0.0% |
| Drawn in the same sketch as a rectangle | -18% to +91%; with a "©", 35 times too much; "M10" refused | 0.0% |

1. **Corners.** Every outline was one B-spline with its corners inside it (`text_to_brep(..., isCompositeCurve=True)`). OCCT samples, integrates and cuts such an edge wrongly.
2. **Roboto** in pieces: a variable font's outlines overlap, and OCCT does not merge them. The font files are now cleaned before they are bundled.
3. **Lost middles:** the c of ©, a dotted zero, the middle of an "o" cut in a rectangle.
4. **The panel:** Done threw away what was typed without Enter; an edit made while another ran was dropped; undoing a delete brought the text back in Open Sans.

Nobody saw these because the tests only asked for "a mesh that is not empty". `backend/tests/test_text_shapes.py` now measures.

Found later (30 Dec 2026), for brief A: letters that overlap each other (Marcellus "&g") give an invalid solid.

Left as they are: Arvo "§" and "Å", Audiowide "³", "¼", "¾" (their licences do not allow an edited copy under the same name).

### What others have, and what we have

From the help pages of SOLIDWORKS, Fusion, Onshape and FreeCAD (Dec 2026); "not looked up" is what those pages did not settle.

| | Others | Us | Plan |
|---|---|---|---|
| Height | Of a capital letter (FreeCAD) or to the top of the ascenders (Onshape) | "Height 10 mm" gives a 7.1 mm capital, and a different one in each font (6.4 to 7.5) | A |
| Several lines | Fusion, Onshape | No (the panel has one line) | A, B, C |
| Alignment | SOLIDWORKS, Fusion, FreeCAD | None: always from the left end of the baseline | A, B, C |
| Letter spacing | SOLIDWORKS, Fusion, FreeCAD | None | A, B, C |
| Kerning ("AV" set closer) | (not looked up) | Not applied in the 12 fonts that keep it in the newer table | A |
| Bold, italic | Onshape, SOLIDWORKS, Fusion | None. Bold sans-serif is what 3D-printing guides ask for | A, B, C |
| Mirrored text (stamps, moulds) | SOLIDWORKS, Fusion | None | A, B, C |
| ⌀ and other symbols | (not looked up) | ⌀ is in none of our fonts. OCCT quietly takes such letters from whatever fonts the server's computer has, so one file can look different on two servers, or be blank | A |
| A letter no font has | (not looked up) | Nothing at all, and no message | A |
| Preview while typing | (not looked up) | Only after Enter | B |
| Box and handles follow the text's turn | (not looked up) | The box stays upright round turned text | A, B |
| Along a curve | SOLIDWORKS, Fusion | None | D |
| Change a text in VR | | Only its Construction setting; and only 10 of the 20 fonts are offered, one tap at a time | C |

**The fonts** are a sound choice (20, all under the Open Font License, sans, serif, mono, slab and display). What is missing is weight, not more families.

### Decisions (the planner's; the owner may change them before A starts)

1. **Height means the height of a capital letter,** the same in every font. The app is not released, so older files need no conversion: their text simply comes out larger.
2. **Bold and italic** for the 12 families that have them: Open Sans, Roboto, Lato, Fira Sans, Barlow, Barlow Condensed, PT Sans, IBM Plex Serif, IBM Plex Mono, Space Mono, Arvo, Zilla Slab. Rajdhani gets bold only.
3. **A letter we cannot draw is refused,** with its name, not skipped.

### Later, not in this plan

Single-line fonts for engraving (we make no toolpaths); turning letters into sketch lines; the user's own font files (licences, and a file opened on another server); pattern and mirror of text inside a sketch (Onshape does not have it either: pattern the feature); picking single letters of a text; right-to-left scripts; a warning when strokes are too thin to print.

### What was tried

- **Laying out the text ourselves works.** A trial with `uharfbuzz` 0.57 (Apache-2.0; ready-made packages for Python 3.11 on both x86-64 and ARM Linux) drew all 1,880 printable characters of the 20 fonts with the same area as OCCT, in 11 ms for 25 letters. It gives letter widths, kerning, the capital height and which characters are missing.
- **The font files can be had:** npm packages `@expo-google-fonts/<family>` hold separate files for each weight (`npm pack`, then `<weight>/*_400Regular.ttf`, `_400Regular_Italic`, `_700Bold`, `_700Bold_Italic`, and the licence in `LICENSE_FONT`). Outlines overlap in Roboto (103 characters below U+0100) and in 1 to 3 characters of Open Sans, Fira Sans italic and Arvo; the other families are clean there. `@expo-google-fonts/noto-sans-symbols` has ⌀.
- **Not tested:** anything on a phone or a headset.

## Reading as little as possible

`docs/how-we-build.md` section 8. For this plan:
- Your start line prints the part of this document you need. Do not read the rest, nor `docs/text-tool-3d-viewport-scope.md`.
- Read only the line ranges your brief gives. If a line has moved, `grep -n` the symbol.
- Too big to read whole, besides those in `CLAUDE.md`: `backend/app/sketch/models.py`, `backend/app/sketch/router.py`, `client/lib/sketch/sketch_screen.dart`; in DIDSA-VR `scripts/design_table/table_editor.gd`, `sketch_session.gd`.

## Facts every worker needs

- **No support for older files or older servers is wanted** (owner, 30 Dec 2026): no migration, no fallback for a missing field in a saved file beyond a plain default, no feature flag.
- A Text is one entity with one real Point, its anchor. Its outlines are never saved: the server works them out, and `GET .../texts/{id}/preview` gives them as polygons, placed in the sketch.
- A font file may be edited only if its licence reserves no name: read the first line of its licence file.
- `backend/app/sketch/text_geometry.py` is the only file in `app/sketch` that may import OCCT.
- No code goes from `backend/` to `client/`.

## Agreed between sessions

**Fields of a Text** (create, update, answer, saved file). Create and update refuse a value outside these with 422.

| Field | Values, default | Meaning |
|---|---|---|
| `content` | 1 to 500 characters, at least one not a space or line break | `\n` starts a new line; other control characters are refused |
| `font` | a name from `GET /sketch/text-fonts`, "Open Sans" | |
| `bold`, `italic` | false | 422 if the font has no such cut |
| `size` | > 0, 10 | mm, **height of a capital letter** |
| `align` | `left`, `center`, `right`; `left` | which end of the box the anchor is at, and how lines line up with each other |
| `vertical_align` | `baseline`, `top`, `middle`, `bottom`; `baseline` | where the anchor is up the box: the first line's baseline, the top of its capitals, half way, or the last line's baseline |
| `letter_spacing` | -50 to 500, 0 | extra room after each letter, in % of `size`; none after the last |
| `line_spacing` | 0.5 to 5, 1 | times the font's own line height |
| `mirrored` | false | the finished block reversed left to right about the anchor, then turned. `align` keeps its meaning before the reversal |
| `rotation_degrees`, `anchor_point_id`, `construction` | as now | |

**`GET /sketch/text-fonts`** answers `[{"name", "group": "simple" | "technical" | "decorative", "bold": bool, "italic": bool}]`, in the order to show them.

**`GET .../texts/{id}/preview`** answers `contours` as now, and `box`: the block's four corners, placed and turned, as `[[x, y], ...]` in the order bottom left, bottom right, top right, top left **as the text reads** (so for a mirrored text "left" is on the right). The box is as wide as the longest line's letter widths, from the last line's baseline to the top of the first line's capitals. Tails ("g") hang below it.

**`POST /sketch/sketches/{id}/texts/preview`** takes the fields of a create and answers as the preview does, saving nothing (`anchor_point_id` must exist).

**A character no bundled font has:** 422, `detail` = `{"type": "text_unsupported_characters", "characters": ["日"], "message": "This font has no 日."}`.

## Brief A. The server lays out the text

**Goal.** Replace OCCT's text layout with our own, so that everything in "Agreed between sessions" works in Extrude, Cut, Revolve and Sweep, with no change needed in either app for text to keep working. **Not yours:** the apps, text on a curve.

**Read, in `backend/app/sketch/`:** `text_geometry.py` and `text_fonts.py` whole (short); `profile.py` 685-740; `models.py` 964-1015, 2399-2440; `schemas.py` 847-937; `router.py` 503-515, 1707-1795, 2140-2150. In `backend/app/document/`: `extrude.py` 226-261, 299-315; `sketch_lines.py` 92-108; `native_format.py` 408-420, 548-562. `backend/tests/test_text_shapes.py` whole.

**Build**
1. `uharfbuzz==0.57.*` in the pip part of `backend/environment.yml`. Nothing else in the image changes.
2. **Fonts.** `FONT_ALLOWLIST` becomes a table of families: name, group, and a file for regular, bold, italic, bold italic (or none). Add the files of decision 2 and their licences to `backend/app/sketch/fonts/`; the existing regular files stay. Run `tools/text_fonts/check_font.py` on each, with `--fix` where the licence allows. Add Noto Sans Symbols (regular) as the **symbol font**: not in the list users see, used for any character the chosen font lacks. Do not add the new files to `client/`.
3. **`text_layout.py`** (new, no OCCT). `TextStyle`: a frozen dataclass of the fields above that shape the text (all but anchor, rotation, construction), made by a method of `TextEntity`. `lay_out(style) -> TextLayout`: the outlines as lines and Bézier curves in millimetres round the anchor, the box, and the missing characters. Shape each line with uharfbuzz (kerning on, ligatures off so that letter spacing is even), draw glyphs with `Font.draw_glyph_with_pen`. Scale so that the font's capital height (`hb.OTMetricsTag.CAP_HEIGHT`) is `size`; a symbol from the symbol font is scaled by its own.
4. **`text_geometry.py`** builds the Faces from that: one Edge for each line or curve, never one for a whole outline. An outline's direction says whether it is a hole; which letter part it belongs to is found by containment. Reversing (`mirrored`) turns every direction round: test it. `text_to_shape`, `text_to_polygons` and `text_contour_wire` take a `TextStyle` in place of `content, font, size`. Keep the cache, the fixed order, and the rule that a shared shape is never changed in place. Remove `text_to_brep` and `register_font`.
5. The fields in `TextEntity`, `add_text`, the three schemas, the router, `native_format.py` (both ways). `size *= scale` in the router's rescale (2144) is still right.
6. The two routes and the `box`. A saved text with a character no font has still opens: it draws what it can.
7. **Letters that overlap are joined**, while flat (fuse the Faces, then `ShapeUpgrade_UnifySameDomain`), in the solid and in the preview alike. Marcellus "&g" overlaps today and gives an invalid solid; kerning and tight `letter_spacing` will make it common. Test: Marcellus "&g", and "boo" at -40, raised and engraved, valid and with the right volume.
8. Extend `test_text_shapes.py`: every cut of every family in `TRUE_AREA` (the script prints the numbers; they are per em squared, so allow for the new meaning of `size`).

**Tests, new `test_text_layout.py`:** a capital H is `size` high in every font; "AV" is narrower than "A" and "V" apart in Lato; two lines; each `align` and `vertical_align` puts the box where the table says; letter spacing adds exactly n-1 gaps; mirrored text has the same volume, and an "F" has its stem on the other side; "M8 ⌀10 ±0.1°" draws in every font; "日" is refused with its name; a bold cut a font does not have is refused; everything survives save and open; the unsaved preview equals the saved one.

**Done when:** those pass, the core suite passes, and `grep -rn "text_to_brep\|Addons" backend/app` finds nothing but comments you meant to keep.

**In the PR, for B and C:** a request and an answer of each route, copied from a real run.

## Brief B. The app's Text panel

**Goal.** The panel offers everything in "Agreed between sessions", shows the result as you type, and the box and handles follow the text. **Not yours:** the server, VR, text on a curve.

**Read, in `client/`:** `lib/sketch/sketch_text_bar.dart` and `test/sketch_text_bar_test.dart` whole; `lib/sketch/sketch_controller.dart` 846-925, 3565-3590, 5755-5820, 8952-9275, 9965-9995, 11765-11792, 12110-12130, 17740-17825, 19205-19360; `lib/api/sketch_api_client.dart` 1010-1070, 2826-2846, 3095-3122, 3225-3252; `lib/sketch/sketch_canvas.dart` 5060-5190; `lib/viewport3d/sketch_geometry_3d.dart` 320-340, 940-1000; `lib/sketch/sketch_screen.dart` 284-330; `lib/viewport3d/part_screen.dart` 15996-16006. `docs/flutter-widget-test-lessons.md`.

**Build**
1. DTO, view and API calls carry the new fields. `SketchTextView` is written out field by field in nine places in the controller (`grep -n "SketchTextView("`): replace them with one `fromDto` and one `copyWith`, or a new field will be lost in some of them, as the font was on undo.
2. The font list comes from `GET /sketch/text-fonts`, asked once and kept. Remove `textFontOptions`. The 20 regular fonts stay as app assets for the picker; group it Simple, Technical, Decorative.
3. **Panel:** a text field of 1 to 4 lines where Enter makes a new line; a row of symbol keys that insert at the cursor (⌀ ° ± × µ Ω ²); the font; B and I (disabled where the font has none); Height; three alignment keys and a small choice of the four vertical ones; under "More", Letter spacing (%), Line spacing, Rotation, Mirrored. The panel must fit a phone with the keyboard up (it scrolls: `ResizableToolPanel`).
4. **Live preview:** 250 ms after the last change ask `POST .../texts/preview` and draw the answer in place of the saved outlines. Drop an answer that is older than the latest question. **Done** saves everything as one edit with one undo step; **Cancel** (a new button) and Esc go back to what was saved. A drag of the handle or an undo while the panel is open must still not be put back by Done (there is a test).
5. **Box and handles** from the preview's `box`: turned with the text, in both views. The resize handle is the box's top right corner as the text reads. Resizing keeps the **anchor** where it is, not the middle: the anchor is now something the user chose. Then the "anchor is the sketch's origin" special case goes.
6. `text_unsupported_characters` is shown under the text field, with the characters.

**Tests:** in `sketch_text_bar_test.dart`, each field saved; the preview asked once for quick typing; a late answer ignored; Cancel restores; B disabled for a font without it; the unsupported message; a 360 px wide screen without overflow. In `sketch_controller_test.dart`, delete then undo keeps **every** field; copy too if text can be copied.

**Done when:** those pass, `flutter analyze` is clean and the full suite passes once.

## Brief C. The same in VR

**Goal.** The design table's Text tool offers what the server can do, and a placed text can be changed. **Not yours:** the server, the app.

**Read, in DIDSA-VR `scripts/design_table/`:** `table_editor.gd` 75-82, 3070-3082, 3190-3212, 3815-3826; `sketch_session.gd` 70-80, 474-486, 836-874, 1720-1735, 2470-2485; `design_table.gd` 551-560. `tests/design_table_curves.gd` 55-125. `docs/backend-api-notes.md` where it names texts (`grep -n texts`).

**Build**
1. Fonts from `GET /sketch/text-fonts` in place of `FONTS` (it lists 10 of the 20), asked once for each server; a list to choose from, not one tap for each font.
2. Options: bold and italic (hidden where the font has none), alignment (one row of three), vertical alignment, letter spacing, line spacing, mirrored, beside today's text, height and turn. Follow how other tools group options in `table_editor.gd`. Several lines: check whether the popup keyboard can type a line break; if not, say so in the PR and leave it out.
3. **Change a placed text:** with one text selected in Select, its options show its values and `PATCH .../texts/{id}`, with undo as for other edits.
4. `_fetch_text_outlines` keeps outlines by content, font, size, turn and place: add the new fields to that key, or a change to bold is not drawn.
5. Show the server's `text_unsupported_characters` message.

**Tests:** in `design_table_curves.gd`: the fonts from the fake server, a post with every field, a patch and its undo, the outlines asked for again after a change to bold. Add the routes to `tests/helpers/fake_cad.gd` (199-205).

**Done when:** `tests/run_all.sh` passes and the e2e list has one text made, changed and read back.

## Brief D. Text along a curve

Not written. Wait for the owner's answer and for A and B. For text round a cylinder or a cone use Wrap (`docs/wrap-worker-briefs.md`); this is for a curve in a flat sketch. Known already: `lay_out` gives each letter its own place, which is what a curve needs. To decide: which curves (line, arc, circle, spline), above or below, start, middle or spread along it, and what happens when the curve is deleted.

## The owner's checks

- [ ] Session 0, on the phone: "RAIL 7Z ab&8" in Roboto and in Open Sans, extruded, raised on a plate, engraved.
- [ ] Session 0: "boo" and a rectangle round it in one sketch, extruded: the middles of the letters are there, as separate bodies.
- [ ] Session 0: type a text and press Done without Enter.
