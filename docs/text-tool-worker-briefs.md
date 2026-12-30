# Text tool: what is wrong, what is missing, and the worker briefs

Method: `docs/how-we-build.md`. Base commits, which the line ranges are for: DIDSA-CAD `85d3cfb`, DIDSA-VR `5b7708d`. Replaces `docs/text-tool-3d-viewport-scope.md` as the plan (that one records how the tool was first built).

## Progress

| Session | Work | Model, effort | Why | Repos | Starts when | State, PR |
|---|---|---|---|---|---|---|
| **0** | Misshapen letters, lost holes, the panel losing what was typed | (the planner) | | DIDSA-CAD | | Built, in the PR that brings this document |
| **A** | The server lays out the text itself: real letter height, lines, alignment, spacing, bold and italic, symbols | Strongest, medium | A shared API; the geometry is proven (below) | DIDSA-CAD | 0 merged | Built, PR #597 |
| **B** | The app's Text panel for all of that, and a live preview | Mid-tier, high | Settled; three files, and two very large ones touched in a few places | DIDSA-CAD | A merged | Built, PR #598 |
| **C** | The same in VR, and changing a text after it is placed | Mid-tier, high | Follows B's rules | Both: the code is in DIDSA-VR; DIDSA-CAD has the brief and the test backend | A merged | Built, PR DIDSA-VR #148 |
| **D** | Text that follows a curve, server and app | Strongest, medium | Asked for by the owner; settled below, but not tried | DIDSA-CAD | B merged, and Wrap's A | Built, PR #601 |

**Order, with Wrap** (`docs/wrap-worker-briefs.md`), so that no two sessions running together change the same large file:

1. Text A.
2. Side by side: Text B, Text C, Wrap A.
3. Side by side: Text D, Wrap B. Each needs both Text B and Wrap A merged.

Text A and Wrap A both change `extrude.py` and `native_format.py`; Text B and Wrap B both change `part_screen.dart`; Text D and Wrap A both change `native_format.py`.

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
| Along a curve | SOLIDWORKS, Fusion | None | D (owner, 30 Dec 2026: wanted) |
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

The rules are in `docs/how-we-build.md`, section 8. For this plan:
- Do not read this document whole. Your start line prints the part you need. Do not read `docs/text-tool-3d-viewport-scope.md`.
- Read only the line ranges your brief gives. They are for DIDSA-CAD `85d3cfb` and DIDSA-VR `5b7708d`. If a line has moved, `grep -n` the symbol and read as many lines from there. After an earlier session has merged, expect that.
- Files too big to read whole, besides those in `CLAUDE.md` (tokens): `backend/app/sketch/` `models.py` (74k), `router.py` (32k), `schemas.py` (16k), `profile.py` (10k); `backend/app/document/` `extrude.py` (53k), `native_format.py` (36k); `client/lib/` `sketch/sketch_canvas.dart` (67k), `sketch/sketch_screen.dart` (50k), `api/sketch_api_client.dart` (45k), `viewport3d/sketch_geometry_3d.dart` (27k); in DIDSA-VR `scripts/design_table/` `sketch_session.gd` (56k), `table_editor.gd` (52k), `design_table.gd` (19k), `docs/backend-api-notes.md` (24k), `tests/helpers/fake_cad.gd` (12k).
- Tests: only your own while working. Once at the end, because they touch shared code: A the backend core suite, B the client suite, C `tests/run_all.sh`, D both of the first two. Leave the gear tests, the Docker image and the render and e2e tests to CI.

## Facts every worker needs

- **No support for older files or older servers is wanted** (owner, 30 Dec 2026): no migration, no fallback for a missing field in a saved file beyond a plain default, no feature flag.
- A Text is one entity with one real Point, its anchor. Its outlines are never saved: the server works them out, and `GET .../texts/{id}/preview` gives them as polygons, placed in the sketch.
- A font file may be edited only if its licence reserves no name: read the first lines of its licence file (PT Sans' says so on the second).
- A profile carries `islands`: the pieces of a Text that stand in its holes (the middle of an "o" cut in a plate, the "c" in "©"). Whatever fills a profile goes through `with_islands(profiles)` (`backend/app/sketch/profile.py`), or those pieces are lost; whatever only follows outlines uses `with_outlined_islands`, which leaves the middles out.
- `backend/app/sketch/text_geometry.py` is the only file in `app/sketch` that may import OCCT.
- No code goes from `backend/` to `client/`.

## Agreed between sessions

**Fields of a Text** (create, update, answer, saved file). Create and update refuse a value outside these with 422.

| Field | Values, default | Meaning |
|---|---|---|
| `content` | 1 to 500 characters, at least one not a space or line break | `\n` starts a new line; other control characters are refused |
| `font` | a name from `GET /sketch/text-fonts`, "Open Sans" | |
| `bold`, `italic` | false | 422 if the font has no such cut |
| `size` | 0.001 to 100,000, 10 | mm, **height of a capital letter** |
| `align` | `left`, `center`, `right`; `left` | which end of the box the anchor is at, and how lines line up with each other |
| `vertical_align` | `baseline`, `top`, `middle`, `bottom`; `baseline` | where the anchor is up the box: the first line's baseline, the top of its capitals, half way, or the last line's baseline |
| `letter_spacing` | -50 to 500, 0 | extra room after each letter, in % of `size`; none after the last |
| `line_spacing` | 0.5 to 5, 1 | times the font's own line height |
| `mirrored` | false | the finished block reversed left to right about the anchor, then turned. `align` keeps its meaning before the reversal |
| `rotation_degrees`, `anchor_point_id`, `construction` | as now | |

**`GET /sketch/text-fonts`** answers `[{"name", "group": "simple" | "technical" | "decorative", "bold": bool, "italic": bool}]`, in the order to show them.

**`GET .../texts/{id}/preview`** answers `contours` as now, and `box`: the block's four corners, placed and turned, as `[[x, y], ...]` in the order bottom left, bottom right, top right, top left **as the text reads** (so for a mirrored text "left" is on the right). The box is as wide as the longest line's letter widths, from the last line's baseline to the top of the first line's capitals. Tails ("g") hang below it.

**`POST /sketch/sketches/{id}/texts/preview`** takes the fields of a create and answers as the preview does, saving nothing (`anchor_point_id` must exist).

**A character no bundled font has** (and the create carries no `number`, which an undo sends): 422, `detail` = `{"type": "text_unsupported_characters", "characters": ["日"], "message": "This font has no 日."}`.

## Brief A. The server lays out the text

**Goal.** Replace OCCT's text layout with our own, so that everything in "Agreed between sessions" works in Extrude, Cut, Revolve and Sweep, with no change needed in either app for text to keep working. **Not yours:** the apps, text on a curve.

**Read, in `backend/app/sketch/`:** `text_geometry.py` and `text_fonts.py` whole (4k), and:

| File | Symbol, lines |
|---|---|
| `profile.py` | `_text_profile` 685-740 |
| `models.py` | `TextEntity` 964-1015; `add_text` 2399-2440 |
| `schemas.py` | `TextCreate` to `TextPreviewResponse` 847-937 |
| `router.py` | `_text_response` 503-515; `create_text` to `get_text_preview` 1707-1795; the rescale beside `_reseed_distance_constraint_free_point` 2140-2150 |
| `../document/extrude.py` | `_text_world_transform` 226-261; text in `wire_for_profile` 299-315 |
| `../document/sketch_lines.py` | `_text_edges` 92-108 |
| `../document/native_format.py` | text in `_entity_to_dict` 408-420, in `_entity_from_dict` 548-562 |

And `backend/tests/test_text_shapes.py` whole (2k).

**Build**
1. `uharfbuzz==0.57.*` in the pip part of `backend/environment.yml`. Nothing else in the image changes.
2. **Fonts.** `FONT_ALLOWLIST` becomes a table of families: name, group, and a file for regular, bold, italic, bold italic (or none). Add the files of decision 2 and their licences to `backend/app/sketch/fonts/`; the existing regular files stay. Run `tools/text_fonts/check_font.py` on each, with `--fix` where the licence allows. Add Noto Sans Symbols (regular) as the **symbol font**: not in the list users see, used for any character the chosen font lacks. Do not add the new files to `client/`.
3. **`text_layout.py`** (new, no OCCT). `TextStyle`: a frozen dataclass of the fields above that shape the text (all but anchor, rotation, construction), made by a method of `TextEntity`. `lay_out(style) -> TextLayout`: the outlines as lines and Bézier curves in millimetres round the anchor, the box, and the missing characters. Shape each line with uharfbuzz (kerning on, ligatures off so that letter spacing is even), draw glyphs with `Font.draw_glyph_with_pen`. Scale so that the font's capital height (`hb.OTMetricsTag.CAP_HEIGHT`) is `size`; a symbol from the symbol font is scaled by its own.
4. **`text_geometry.py`** builds the Faces from that: one Edge for each line or curve, never one for a whole outline. An outline's direction says whether it is a hole; which letter part it belongs to is found by containment. Reversing (`mirrored`) turns every direction round: test it. `text_to_shape`, `text_to_polygons` and `text_contour_wire` take a `TextStyle` in place of `content, font, size`. Keep the cache, the fixed order, and the rule that a shared shape is never changed in place. Remove `text_to_brep` and `register_font`.
5. The fields in `TextEntity`, `add_text`, the three schemas, the router, `native_format.py` (both ways). `size *= scale` in the router's rescale (2144) is still right.
6. The two routes and the `box`. A saved text with a character no font has still opens: it draws what it can.
7. **Letters that overlap are joined** (also with `letter_spacing` there: the user should not have to space a text by hand to get a sound solid), while flat (fuse the Faces, then `ShapeUpgrade_UnifySameDomain`), in the solid and in the preview alike. Marcellus "&g" overlaps today and gives an invalid solid; kerning and tight `letter_spacing` will make it common. Test: Marcellus "&g", and "boo" at -40, raised and engraved, valid and with the right volume.
8. Extend `test_text_shapes.py`: every cut of every family in `TRUE_AREA` (the script prints the numbers; they are per em squared, so allow for the new meaning of `size`).

**As built, where it differs:** an outline's direction alone does not say whether it is a hole (Fira Sans Italic's "0" is drawn the other way round to its "o"), so it is the direction against that of the outlines round it. Ω, µ and ∆ are looked for under both of their codes. ⌀ comes out about two thirds as high as a capital: that is how Noto draws it. With tight `letter_spacing`, the box holds every letter's width, so it is never narrower than nothing.

**Tests, new `test_text_layout.py`:** a capital H is `size` high in every font; "AV" is narrower than "A" and "V" apart in Lato; two lines; each `align` and `vertical_align` puts the box where the table says; letter spacing adds exactly n-1 gaps; mirrored text has the same volume, and an "F" has its stem on the other side; "M8 ⌀10 ±0.1°" draws in every font; "日" is refused with its name; a bold cut a font does not have is refused; everything survives save and open; the unsaved preview equals the saved one.

**Done when:** those pass, the core suite passes, and `grep -rn "text_to_brep\|Addons" backend/app` finds nothing but comments you meant to keep.

**In the PR, for B and C:** a request and an answer of each route, copied from a real run.

## Brief B. The app's Text panel

**Goal.** The panel offers everything in "Agreed between sessions", shows the result as you type, and the box and handles follow the text. **Not yours:** the server, VR, text on a curve.

**Read, in `client/`:** `lib/sketch/sketch_text_bar.dart` and `test/sketch_text_bar_test.dart` whole (5k together), `docs/flutter-widget-test-lessons.md` (4k), and:

| File, in `lib/` | Symbol, lines |
|---|---|
| `sketch/sketch_controller.dart` | `SketchTextContourOffsets`, `SketchTextView` 846-925; `openTextBar` 3565-3590; `_nearestTextHandleAt`, `_materializeTextHandlePoint` 5755-5820; `textResizeLiveScale` to `beginTextResizeDrag` and the drag's end 8952-9275; `textAbsoluteContours` 9965-9995; texts in `_restoreDeletedEntities` 11765-11792, in `_applyConstruction` 12110-12130, in `_loadExistingContent`, with `_refreshTextPreview` 17740-17825; `_clickTextTool`, `setTextProperties` 19205-19360 |
| `api/sketch_api_client.dart` | `TextDto`, `TextContourDto` 1010-1070; `listTexts`, `getTextPreview` 2826-2846; `createText` 3095-3122; `updateText` 3225-3252 |
| `sketch/sketch_canvas.dart` | text in `paint` 5060-5190 |
| `viewport3d/sketch_geometry_3d.dart` | `textHandleLines`, `textHandleMarkers` 320-340, 940-1000 |
| `sketch/sketch_screen.dart` | `_textDtosFrom` 284-330 |
| `viewport3d/part_screen.dart` | texts in `_refreshSketchGeometries` 15996-16006 |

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

**Read, in DIDSA-VR `scripts/design_table/`:**

| File | Symbol, lines |
|---|---|
| `table_editor.gd` | `FONTS` 75-82; text in `_update_option_list` 3070-3082, in `on_option` 3190-3212; `_sync_text_settings` 3815-3826 |
| `sketch_session.gd` | `texts` to `text_rotation` 70-80; text in `_ingest_entities` 474-486; `_make_text`, `_fetch_text_outlines` 836-874; text in `nearest_entity` 1720-1735, in `toggle_construction` 2470-2485 |
| `design_table.gd` | `open_keyboard` 551-560 |
| `tests/design_table_curves.gd` | text in `_initialize` 55-125 |
| `tests/helpers/fake_cad.gd` | texts in `handle` 195-207 |

And `docs/backend-api-notes.md` only where it names texts (`grep -n texts`).

**Build**
1. Fonts from `GET /sketch/text-fonts` in place of `FONTS` (it lists 10 of the 20), asked once for each server; a list to choose from, not one tap for each font.
2. Options: bold and italic (hidden where the font has none), alignment (one row of three), vertical alignment, letter spacing, line spacing, mirrored, beside today's text, height and turn. Follow how other tools group options in `table_editor.gd`. Several lines: check whether the popup keyboard can type a line break; if not, say so in the PR and leave it out.
3. **Change a placed text:** with one text selected in Select, its options show its values and `PATCH .../texts/{id}`, with undo as for other edits.
4. `_fetch_text_outlines` keeps outlines by content, font, size, turn and place: add the new fields to that key, or a change to bold is not drawn.
5. Show the server's `text_unsupported_characters` message.

**Tests:** in `design_table_curves.gd`: the fonts from the fake server, a post with every field, a patch and its undo, the outlines asked for again after a change to bold. Add the routes to `tests/helpers/fake_cad.gd`.

**Done when:** `tests/run_all.sh` passes and the e2e list has one text made, changed and read back.

## Brief D. Text that follows a curve

**Goal.** A text's baseline follows lines and curves of its own sketch, and keeps following when they change. **Not yours:** text round a solid (that is Wrap, `docs/wrap-worker-briefs.md`; a text on a curve must work in it, with no extra code), VR, several lines of text on one curve.

**How it behaves**
- The curve is one or more joined lines, arcs, circles, ellipses, ellipse arcs or splines of the same sketch, construction lines included.
- **The anchor says where along it:** the text sits at the place on the curve nearest to its anchor Point, and `align` says which end of the text (or its middle) is there. So dragging the anchor slides the text, and it can be dimensioned or pinned to the curve like any Point.
- Each letter keeps its shape and stands square to the curve at the middle of its own width. `vertical_align` moves the text across the curve: `baseline` stands on it, `middle` is centred on it, `top` hangs under it. `letter_spacing` works as on a straight line.
- **Reversed** runs the other way along the curve, which also puts the text on its other side (the foot of a round badge).
- **Spread** spaces the letters evenly over the whole curve; round a closed one, all the way round.
- A text longer than an open curve goes on straight past its end. A curve that has been deleted leaves the text straight, at its anchor.

**Added to the fields of a Text**

| Field | Values, default | |
|---|---|---|
| `path_entity_ids` | `[]` | in order, each joined to the next; 422 `text_path_not_joined` if not, or if one is of another kind |
| `path_reversed` | false | |
| `path_spread` | false | |

With a path: `rotation_degrees` is not used, `mirrored` and a line break in `content` are refused (422), and the preview's `box` is null.

**Added while building it:**
- The preview also answers `path_place` `{"entity_id", "x", "y"}`: the place on the curve nearest to the anchor, so that a client can put and pin the anchor there without working curves out itself. Null for a straight text.
- **Which way a curve runs:** lines and splines from their start to their end; circles, arcs and ellipses clockwise, so that text stands on the outside. Several curves run in the order they are given.
- An anchor at the centre of a circle or an ellipse has two or more places as near: the text then sits where it stands upright, at the top, or at the foot if reversed.
- A text on an axis of the part is not spread, whatever `path_spread` says: an axis has no length to share out.

**Read, in `backend/app/sketch/`:** `text_layout.py` and `text_geometry.py` whole (made by A); `models.py`: `TextEntity`, `add_text`, and how Arc, Ellipse, EllipseArc and Spline give their shape (`grep -n "def "` inside each class); `profile.py`: `_arc_interior_points` 447-468, `_text_profile` 690-731, `_ellipse_boundary_points` 733-754; the Text parts of `router.py`, `schemas.py`, `native_format.py` (`grep -n Text`). In `client/lib/sketch/`: `sketch_text_bar.dart` whole, and what B changed in `sketch_controller.dart` (`git log -p` of B's PR for that file only).

**Build**
1. `text_path.py`, no OCCT: from the entities and the solved Points to `length`, `at(distance) -> (x, y, direction)` and `nearest(x, y) -> distance`. Exact for lines, arcs and circles; for ellipses and splines by a table fine enough for 0.001 mm.
2. `lay_out` takes an optional place for each letter. The cache key must hold the path as it is now, not its ids, or a changed curve shows old text.
3. Letters that touch on the inside of a tight curve are joined, as A does for all text.
4. **App:** "Follow a curve" in the panel: then tap curves in the sketch, tap again to remove, Done. With one: Reversed and Spread are shown, Rotation and Mirrored are hidden. Choosing a curve moves the anchor onto it and pins it there with the point-on-curve constraint where there is one (line, circle, arc, ellipse). The preview is asked for again after every solve that moves a curve or the anchor. Keep out of `part_screen.dart` as far as you can: Wrap's B is changing it at the same time.

**Tests:** on a circle of radius 50 each letter's middle is on the circle and stands along the radius; reversed, it reads from below; the total area is that of the straight text (0.01%); spread over a closed circle leaves equal gaps, first and last included; a line, an arc and a spline joined; the arc's radius changed; the curve deleted; the text too long; extruded, engraved, saved and opened. In the app: choosing, sliding, removing, undo.

**Done when:** those pass, both core suites pass, and the PR shows a picture of text over and under a circle.

## Not yet briefed

Nothing. What was left out is under "Later, not in this plan".

## Hand-over

30 Dec 2026: the planner's work is done. Next: the owner merges the PR that brings this document, then starts Text A.

## Whole-plan review

Together with Wrap's, from DIDSA-CAD `85d3cfb` and DIDSA-VR `5b7708d` to `main` (`587f9f7`, `878404e`).

**A. The code as one change: done 30 Dec 2026** (`/code-review high`, and `medium` on the fixes). Five found, all fixed:
- A trimmed curve (circle, ellipse, a line cut in two) left the text that followed it straight: only the app moved the text to the new curve, so not in VR. Now the server does (`text_path.follow_trimmed`).
- VR did not draw a text again when its curve changed, nor a straight one after its anchor was dragged.
- A Cut or a join took a Wrap made as a surface, and the surface was gone. It is refused, and so is making a wrapped body a surface while something cuts, joins or splits it (`wrap_solid_in_use`).
- A text moved onto a plate that was picked with it made the feature fail. It is now part of the plate. A text picked alone is still refused there: the plate was not picked.
- Done in the Text panel did nothing when the Rotation field was left empty and the text then put on a curve.

**B. Against what the owner decided, and what was never tried on a device: not done.**

## The owner's checks

- [ ] Session 0, on the phone: "RAIL 7Z ab&8" in Roboto and in Open Sans, extruded, raised on a plate, engraved.
- [ ] Session 0: "boo" and a rectangle round it in one sketch, extruded: the middles of the letters are there, as separate bodies.
- [ ] Session 0: type a text and press Done without Enter.
