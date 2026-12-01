# Assembly tree overhaul: device-check findings (Dec 2026)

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

## 3. Owed after this

- Headset checks for C7, C8 and C9 (scope 12.8), and a methodical pass of checks 9-11.
- C2's broken-mate check once F10's document exists.
- The root-as-the-way question (check 10; scope 12.8 answer 10).
