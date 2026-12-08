# Assembly tree overhaul: device-check findings (Dec 2026)

**Next round (3 Dec):** F1-F16 are fixed in code (scope section 13) but not yet seen on a device. Those checks, and every other one
still owed (Phases C and D), are in the checklist "Assembly tree: outstanding device checks", <https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ> (scope 14.8).

The owner ran the Phase B and Phase C device checks (scope sections 10.8 and 12.8) and recorded the results in a spreadsheet,
`Assembly_Tree_Device_Checks.xlsx` (not in the repo). This file is that spreadsheet's text, so a session can work from it. The
owner's words are kept (spelling tidied). The "First guess" column was added by the session that transcribed it, from the scope
doc and a little code reading. **It is not verified:** checking it is the investigation's job.

Devices: **desktop** is an Android phone driving an external monitor through Samsung DeX (mouse and keyboard, the desktop
layout); **phone** is phone portrait; **headset** is the Quest. Every row's Result cell says "Not tested", but the comments
show what was tested; the result below is read from the comments.

## 1. The checks

| Check | Device | Covers | Result (from the comments) |
|---|---|---|---|
| 1 | Desktop | B2, P2, P3 | Pass, apart from F1-F4 |
| 2 | Desktop | B3 | Pass, apart from F5, F6 |
| 3 | Desktop | C2, C3, C10 | Partial: F7-F10; C2's broken-mate check could not be done (F10) |
| 4 | Desktop | C4, C5 | Partial: F11; the flyout tree (C5) works as expected |
| 5 | Phone | B4, B2 | Pass, apart from F13-F15 |
| 6 | Phone | B5 | Pass, with F16 (a design question) |
| 7 | Phone | C2, C3, C10 | Pass |
| 8 | Tablet or phone landscape | B3, B4 | Pass |
| 9 | Headset | B6, B7, B7.1 | Tried, "generally functional", not methodical or exhaustive |
| 10 | Headset | B8, B8.1 | As 9. The question "do you like the root shown undimmed as the way to the room?" is not answered |
| 11 | Headset | C6 | As 9 |

Not in the spreadsheet: the headset checks for C7, C8 and C9 (12.8), and C4's columns and hover on a large assembly beyond F11.

## 2. Findings

| # | Check | Finding (owner's words) | First guess (unverified) |
|---|---|---|---|
| F1 | 1 | When the top-level document has a name it still reads "Part 1" in the tree. | **Tree.** The root row's label: `part_screen.dart` `_treeRootDisplayName` (`_part?.name ?? tree.partName`), spec 3's display names; the file's name is not used for the root |
| F2 | 1 | Edit in context on a sketch: while editing the sketch, the other assembly bodies are not visible. The benefit of edit in context is seeing the other assembly bodies, including when sketching. | **Probably pre-existing** (the sketcher's screen and Phase 20's in-context editing), made reachable by C3. A feature request as much as a bug |
| F3 | 1 | Dragging a circle: click and hold on its centre; on the first mouse move the circle jumps to a new position, then drags as normal. The jump is disorienting. | **Not the tree.** The sketcher's drag (mouse on DeX) |
| F4 | 1 | When a face is highlighted and the mouse moves over it, the hover highlight and the picked highlight fight and flicker. | **Possibly C4 / C10** (C4 added a light-only hover input to `PartViewport`; C10 changed its enter / exit reporting, C4-5), or pre-existing. Compare with a build before C4 |
| F5 | 2 | A click in empty space does not deselect everything; it should. | **Unknown.** The owner links it to F11 |
| F6 | 2 | Edit Alone on a part placed twice: "Editing <part name>" is cut short too soon while "used 2 x" stays. Give the name more space. | **Tree** (B3's Edit Alone strip) |
| F7 | 3 | The Edit Mate panel covers the viewport, cannot be dragged, and stops pan and orbit. | **Probably pre-existing** (the mate panel in the desktop layout, L3) |
| F8 | 3 | Reference planes sit below everything in the tree; by convention they go at the top (above occurrences, features, etc.). Created planes can stay below, since they may depend on earlier features. | **Tree, contract.** Spec 13 puts the live part's folders (Planes among them) after the child occurrences and before the features. Moving the default planes up changes spec 13 and the vectors (both clients): the owner decides |
| F9 | 3 | A disconnect between the file name and the name in the tree, which seems to cause problems creating mates. Using "create component", then rename, then save (or save all): the files have not taken the new names from rename, and creating mates in sub-assemblies gives "occurrence not found". | **Two things.** (a) Rename sets the placement's `name_override`, not the file's name: whether it should rename the file is a design question. (b) "Occurrence not found" when mating inside a sub-assembly is a bug to reproduce: possibly paths vs ids at a nested level (A4, B3, C2 touched focus and paths), or pre-existing. **Most important to reproduce** |
| F10 | 3 | Could not finish testing: needs a part with broken mates deep in an assembly. | **Test data.** A document with a broken mate three levels down (a demo or test fixture) |
| F11 | 4 | Flaky hover highlight and face selection in the 3D viewport, linked to F5. Sometimes a left click does not select a face, but a right click selects it and opens the context menu. While it happens, a click-drag still orbits, a left click on a tree row, a FAB or a menu works. Only left click and hover on geometry in the viewport fail. | **Possibly C4 / C10** (hover and pointer handling in `part_viewport.dart`), or a gesture arena issue. DeX mouse. **Important** |
| F12 | 4 | The flyout tree works as expected when using tools. | Pass (C5) |
| F13 | 5 | Move the tree FAB into the quick menu (swipe up on Start). | **Request** (phone layout) |
| F14 | 5 | During a double-tap and hold (Select Other) the selection paint flickers; it shouldn't. | **Unknown**: Select Other's highlight override, perhaps meeting C4's hover input |
| F15 | 5 | A part picked in the viewport opens a closed sheet at peek; a swipe up on the handle then gives the small sheet, which is too small and hard to tell from peek. It should be larger: the swipe up feels like it does very little. | **Tree** (B4's sheet heights) |
| F16 | 6 | The pinned chain in deep trees is confusing: looking at features of part5, the header shows part4/3/2 while scrolling. The owner thinks it works as designed, but an occurrence that has both child occurrences and features is a confusing arrangement (NX has it too). Better visual cues: lines like branches from parent to children, or alternating shades? | **Tree, design** (B5). The owner's choice of cue |

The "First guess" column above is the transcriber's; section 4 replaces it with what the investigation found.

## 3. Owed after this

- Headset checks for C7, C8 and C9 (scope 12.8), and a methodical pass of checks 9-11.
- C2's broken-mate check once F10's document exists.
- The root-as-the-way question (check 10; scope 12.8 answer 10): answered 1 Dec, keep it undimmed (scope 13.8 answer 10).

## 4. What the investigation found (1 Dec 2026)

One session located each finding in the code, reproduced what it could here (Flutter widget tests, the backend's tests; nothing
on DeX, a phone, a GPU or the headset), dated it from git history, and wrote the fixes as chunks X1-X11 in
`docs/assembly-tree-overhaul-scope.md` section 13 (the owner's answers: 13.8; the sessions: 13.1). **Origin** says whether the assembly tree overhaul caused it. **Status** is
updated by the chunk that fixes it.

| # | Where | Origin | Cause | Severity | Fix size | Chunk | How it was checked | Status |
|---|---|---|---|---|---|---|---|---|
| F1 | `part_screen.dart` `_treeRootDisplayName`; spec 3 ("The root row's name is `part_name`") | **Overhaul**: A1's spec rule (`98a7fded`), drawn by A4 | The root row shows the root Part's name; the title bar shows the file name (`_displayPartName`). A document started as "Part 1" and saved as `Rover.didsa` keeps "Part 1" on the root row. VR reads `part_name` too | Low | S, plus a spec 3 change (owner, 1 Dec: `Rover <Part 1>`, 13.8 answer 1) | X6, X7, X11 | Read | contract fixed in X6, #426 (spec 3, vectors v4, Flutter model); VR done in X11, DIDSA-VR #110; fixed in X7, #432 (device check owed) |
| F2 | `part_screen.dart` `_openSketch`: `SketchScreen(bodies: _visibleBodies, ...)` | Not the overhaul: always so; C3's Edit in context made it reachable | The sketcher is given the focused Part's own bodies only; the rest of the assembly is never passed | Feature request | M | X8 (answer 7: view only) | Read | fixed in X8, #430; device check owed (DeX: Edit in context on a nested part's sketch shows the rest faded; no test has rendered the fade, and the camera framing with the context is untested on a GPU) |
| F3 | `sketch_screen.dart` `_grabEmbeddedEntityAt`; `sketch_controller.dart` `_beginPointDrag` / `updatePointDrag` | Not the overhaul: mouse drag in the sketchers, `13d417b4` (28 Oct) | A mouse press-drag starts the drag from the controller's cursor model (`cursorX` / `cursorY`), not the press point. With a mouse the cursor model is wherever it last was, so the first move jumps by that gap | Medium | S | X3 | Read (needs a mouse drag) | fixed in X3, #427 (the drag's origin is the press point; the owner's DeX check of a circle's centre and a line's end is still owed) |
| F4 | `part_viewport.dart` `_syncHoverNodeCore` | Not the overhaul: since Jul 2026 (`2cb79636`) | The hover overlay is drawn on a face that is already selected, coplanar with the selected-face overlay, and rebuilt on every move: they flicker. C4's tree-hover light is a separate node and not involved | Low | S | X4 | Read (needs a GPU) | fixed in X4, #431 (the pointer hover is not drawn on a selected entity; `hoverOverlayWanted` is tested, the viewport's own draw only on a GPU; device check owed) |
| F5 | `part_viewport.dart` `_handleTap` (orbit mode) and `part_screen.dart` `_onViewportBackgroundTap`, `_clearSelectedEntities` | Not the overhaul (same cause as F11) | In orbit mode (see F11) an empty click is a background tap, which clears only the plane state. In selection mode an empty click clears the picked entities, and the component only in the Assembly lens, but not a selected mate, plane or tree-only row | Medium | S (in X2) | X2 | Read; the orbit-mode state reproduced (F11) | fixed in X2, #424 (device check owed) |
| F6 | `assembly_context_strip.dart` `EditAloneStrip.build` (the strip form, not the pill) | **Overhaul**: B3 (#406, `29600da7`) | The name is a `Flexible` beside a `Spacer` in the same row: the two split the free width, so the name is cut at half of it while "used 2 ×" keeps its place | Low | S | X5 | Read | fixed in X5, #429 |
| F7 | `part_screen.dart` `_openMateEdit` | Not the overhaul: `09611f63` (Sep 2026) | Edit opens a modal `AlertDialog`: its barrier covers the viewport and stops pan / orbit, and a dialog does not move. New Mate already docks in the desktop pane | Medium | M | X4 | Read | fixed in X4, #431 (docked in the desktop pane; the phone keeps its dialog; device check owed) |
| F8 | Spec 13 (the live part's folders after its children); both clients' models | Design request (spec 13, B1/P1, and C1's order) | Planes (the default planes and the plane features) are listed after the child occurrences and the Mates / Patterns folders | Low (convention) | M, a contract change (answer 2: option A, an Origin folder first) | X6, X7, X11 | Read | contract fixed in X6, #426 (spec 13, vectors v4, Flutter model); VR done in X11, DIDSA-VR #110; fixed in X7, #432 (device check owed) |
| F9 (a) | `part_screen.dart` Rename (`name_override`), `_onCreateNewComponentPressed` | Design question | Rename names the placement, never the Part or its file; Create Component names the Part and its file "Component N" | n/a | M (answer 3: yes for a never-saved component; Rename file... is plan item #20) | X7 | Read | fixed in X7, #432 (device check owed) |
| F9 (b) | `part_screen.dart` `_confirmMate`, `_mateEntityRefFor`, `_drivableOccurrenceId`; `selection_hit_test.dart` | Not the overhaul: Phase 12 (`b2941d51`, 16 Sep 2026) | Under any focus a pick's path is root-based (`asm-1/c1`, from the root's assembly-mesh) but the mate is posted to the focused Part; the backend has no `asm-1` there and answers `422 occurrence_not_found`. Rename and save are not part of it | **High** (no mates inside a sub-assembly) | S-M | X1 | **Reproduced**: a `part_screen_test` probe (focused on `asm-1`: `POST /document/parts/sub/mates?solve=auto&occurrence_id=asm-1`, references `asm-1/c1`, `asm-1/c2`) and a backend test (that body: 422 `occurrence_not_found`; `c1` / `c2`: 201) | fixed in X1, #424 (device check owed) |
| F10 | Test data | n/a | No document with a broken mate deep down | n/a | S | X9 | n/a | fixed in X9, #425: `docs/assembly-tree/test-documents/broken-mate-3-deep/`; the owner's C2 check with it is still owed |
| F11 | `part_screen.dart` `_selectionMode` (starts false; the desktop layout shows no Orbit/Select button; Move/Rotate sets it false); `part_viewport.dart` orbit-mode handlers | Not the overhaul: the button left out of the desktop layout (`26dad216`, 30 Oct) on Stage 23's two modes; Move/Rotate's reset `c28c4f08` (Sep) | In orbit mode a left click is a background tap, a left drag orbits, there is no hover, and a right click still picks through the menu. Opening a picker tool turns selection on, Move/Rotate turns it off, and on desktop nothing else can: hence "sometimes" | **High** (desktop picking) | S-M | X2 | **State reproduced**: a desktop `part_screen_test` probe read `selectionMode=false` at open, after Move/Rotate and after Esc, with no button. The pointer handling is read, not run on DeX | fixed in X2, #424 (device check owed) |
| F12 | C5's flyout | n/a | Works as expected | n/a | n/a | C5-1, C5-2 closed (answer 8) | n/a | pass |
| F13 | `part_screen.dart` `feature-tree-fab` (phone, top left) and the quick column | Request | The tree button is outside the Start button's quick column | Low | S | X5 (answer 4: yes) | Read | fixed in X5, #429 |
| F14 | `part_viewport.dart` `_fireSelectOther` | Not the overhaul: Select Other, `366864a0` (Sep 2026); C4's hover is desktop only and off while the sheet is open | The tap selects, the hold undoes it, then the sheet's highlight paints the candidate: three paints in a few frames | Low | S | X4 | Read (needs touch and a GPU) | fixed in X4, #431 (the undo and the list are one update; no frame is shown between them in a widget test; the look on a touch device is the owner's to check) |
| F15 | `assembly_tree_view.dart` `_sheetFrame` | **Overhaul**: B4 (#408) | Half is 50 % of the space the sheet is given, clamped between peek (172 dp with a row selected) and full. On paper that is about twice peek, so the cause is not confirmed: X5 measures the real heights on the phone layout first | Low | S (answer 5: measure, then two-thirds) | X5 | Read; not confirmed | fixed in X5, #429 |
| F16 | The phone sheet's pinned chain (B5) | **Overhaul**: B5 (#409), as designed | Works as designed; the cue is a design request | Low | S-M (answer 6: thin lines) | X5 | n/a | fixed in X5, #429 |

## 5. Second round (checklist of 3 Dec, investigated 5 Dec)

The owner's results from the checklist <https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ>, 46 checks: 40 pass (P-10 with a request), 5 partial (D-16, P-1, P-6, P-11, R-4: iOS untested), 1 fail (P-2). The rows with a comment are below.
Owner's words kept, tidied. The follow-up briefs are scope section 15 (E1-E4); all built by 8 Dec (DIDSA-CAD #445-#448 merged; DIDSA-VR #113, #114 open). Device checks owed: scope 15.3.

| Id | Result | Owner's comment | Found | Where it goes |
|---|---|---|---|---|
| D-13 | Pass | Should features in parts be draggable? | Not in Phase D (answer 3, 2 Dec) | Roadmap: reorder features by drag (backend move in the history) |
| D-14 | Pass | Should I be able to make folders in parts for features? | Answer 3 (2 Dec): no feature folders | Kept |
| D-16 | Partial | Two copies of one Part in an assembly, one showing the Part's name, the other the file name. Rows should read file name (Part name), as the root. | Spec 3 names a row by `name_override`, then the Part's name, then the file. A placement renamed earlier with plain Rename (X7 keeps that a placement name on a saved Part) leaves the copies disagreeing. | E1 #448, VR E4 #114 (answer 1: file first, `(Part name)` after) |
| P-1 | Partial | File name <part name> would be better in Edit Alone's name. | As D-16 | E1 #448 (the Edit Alone strip reads the file-first label) |
| P-2 | Fail | Sheet heights are off: two small heights look alike, then 2/3, then full. | Snaps are peek (header, plus the selected row and its bar), 2/3 of the space (X5), full; the two small ones were not identified from the code | E2 #446 (answer 4: free height) |
| P-6 | Partial | Edit Mate works, but its dialog hides the viewport and its preview. A drawer like the tools? | The phone keeps the dialog; X4 gave the desktop a docked panel | E3 #447 |
| P-10 | Pass (a request) | The rollback bar cannot be dragged on the phone; press and hold then drag feels like it should work. | `_dragOn` is desktop only (D6 by design) | E2 #446 (long press on the bar) |
| P-11 | Partial | The More menu strays into the notification bar; Rename file... takes a long time to open. | (a) `showModalBottomSheet(isScrollControlled)` without `useSafeArea`: **fixed** for every scroll-controlled sheet shown through `showAdaptiveSheet`, and the Move to... level sheet (the action sheet has a test). (b) The dialog waits for a full export, two listings and a read of every native file: D7-2 | (a) #445; (b) E3 #447 |
| H-5 | Pass | Once moved, the room's tree should detach from the console. | The tree was the console's child | **Fixed** in DIDSA-VR #113 (`tree_c7` 7b) |
| General 1 | | Phone: Select Other opens behind the tree; the tree should shrink and Select Other sit on top. | Select Other's bottom panel is in the viewport's Stack, under the sheet | E2 #446 |
| General 2 | | Phone sheet heights (as P-2). | | E2 #446 |
| General 3 | | DeX: Extrude asked for a sketch in a part with none; no way out (Esc worked later). Suggest Cancel and New sketch. | The picker banner has no button; Esc comes through `HardwareKeyboard` and needs the window's key focus | E3 #447 (Cancel, New sketch; Esc unchanged) |
| General 4 | | DeX: Ctrl + middle drag pans at a different speed from the cursor. | A fixed 0.002 x distance per pixel, whatever the viewport size (about 2x the cursor on a 1080 px view) | **Fixed** #445: mouse pan follows the cursor (part viewport, mesh viewer, Ctrl+arrows; the camera method has a test, the two callers do not); touch unchanged |
| General 5 | | Selecting an assembly in the tree lights only its own bodies, not its components (sometimes it works); the bright green is hard. | `_treeHighlightKeys` lights below a row only in the Assembly lens; lime is one of four contrast colours | E2 #446 (answer 3: drop lime) |
| General 6 | | A new component is not expandable to show its Origin. | Spec 13 lists Origin for the live part only | E1 #448, VR E4 #114 (answer 2) |
| General 7 | | What is the difference between file name and part name? The tree should always show the file name. | As D-16 | E1 #448 (answer 1) |
