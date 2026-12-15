# Assembly tree overhaul: scope (20 Nov 2026)

The owner asked for a scoping review of the build / assembly / feature tree in the Flutter client and the Godot VR client.
The prompt was that sub-assemblies and parts don't expand: you cannot see the children of children. This doc covers what the
leading CAD products do, what ours do today, a ranked list of what's missing and how to add it, and how the tree should treat
the upstream assembly in Make Focus and Edit Alone, on desktop and on a phone.

**Status:** Phase A built and closed 21 Nov (section 9). Phase B complete 25 Nov (section 10), with the build tree (P1-P3) folded in. Phase C built and merged 1 Dec (section 12); its device-check findings are in `docs/assembly-tree/device-check-findings-2026-12.md`, investigated 1 Dec; the fixes are section 13, merged 2 Dec. Phase D complete 3 Dec (section 14; every chunk merged, the owner's answers in 14.8). Every device check still owed, from all four phases, is one checklist, "Assembly tree: outstanding device checks", <https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ> (private to the owner; ids D-, P-, H-, R-), whose results a new session turned into the follow-up of section 15 (second device checks, 3 Dec): E1-E3 merged 8 Dec (#446-#448, with #445), the VR side (DIDSA-VR #113, #114) green and waiting to merge; device checks owed in 15.3. How every phase is run: section 11.

**Visual concepts** (desktop, Focus, Edit Alone, phone sheet, deep nesting on a phone, VR room tree) are in the published page
<https://claude.ai/artifact/9bvc9fbpAnC2uhoq5vxpBW> (private to the owner until shared). This file is the text of record.

Code read: `client/lib/viewport3d/assembly_tree_panel.dart`, `feature_tree_panel.dart`, `edit_alone_row.dart`,
`component_context_menu.dart`, `client/lib/assembly/focus_stack.dart`, `occurrence_visibility.dart`, the focus / Edit Alone /
layout parts of `part_screen.dart`, `docs/view-override-edit-alone-sketch-origin-plan.md`, `docs/desktop-layout-scope.md`;
DIDSA-VR `scripts/assembly_tree_window.gd`, `scripts/tree/occurrence_tree_model.gd`, `docs/feature-tree-review-2026-11-11.md`.
Nothing was built or run.

## 1. Where we are

| Capability | Flutter phone | Flutter desktop | VR world tree | Notes |
|---|---|---|---|---|
| Expand sub-assemblies (children of children) | No | No | Yes, lazy | Flutter lists one level; Make Focus swaps the tree rather than expanding it |
| Expand a part to its features inside an assembly | No | No | No | Flutter swaps to the Feature tree with the lens; VR only at the design table (BUILD tab) |
| Tree -> viewport selection | Top level | Top level | Any depth, by path | VR fixed "the second placement selects the first" (its B1); Flutter will meet it as soon as it nests |
| Viewport -> tree (expand, mark, scroll) | Mark only | Mark only | Yes | No row exists for a nested pick in Flutter |
| Constraint state per row | Yes | Yes | Yes | Pin / lock / open lock + DOF / warning |
| Rigid-set brackets | Yes | Yes | Yes | Ours; not seen elsewhere |
| Mates and Patterns sections | Focused level only | Focused level only | No | Nothing per sub-assembly |
| Problems shown on collapsed parents | No | No | No | Essential once rows collapse |
| Search / filter | No | No | No | |
| Focus breadcrumb | One level back | One level back | n/a | `AssemblyFocusStack` keeps the whole label path; the tree shows only the last label |
| Edit Alone in the tree | "Editing X [Done]" row | same | n/a | No upstream context, no "edits every placement" warning |
| Actions | Inline buttons + long-press menu | Right-click menu | Bottom bar | Phone inline buttons are 32 dp (below 48 dp) and squeezed by a `FittedBox` |
| Instance names | `bolt:2` | `bolt:2` | `Bolt <2>` | The clients disagree |
| Large assemblies | Builds every row (nested `ExpansionTile`s) | same | One request per expand | |

The data for nesting already exists in Flutter: `assembly-mesh` instances carry the full `occurrencePath`, and
`occurrence_visibility.dart` already resolves hide / isolate by path.

## 2. What the leading products do

- **SOLIDWORKS (FeatureManager):** one tree from assembly to sketch; state prefixes ((f) fixed, (-) under-defined); warnings on
  the parent of a broken item; options to expand the tree to the selection and scroll it into view; a flyout tree over the
  viewport while the PropertyManager has the pane; an optional Display Pane (visibility, appearance, transparency columns);
  breadcrumbs in the viewport. 2026: a Tree Display option to hide configuration / display-state clutter, and an option that
  stops lightweight parts resolving just because a row was expanded. Instance names `Bolt<2>`.
- **Fusion (Browser + Timeline):** component hierarchy with Bodies / Sketches / Origin / Joints folders per component, history
  on a horizontal timeline. **Activating** a component keeps the rest of the browser in place but greyed: the model for our Focus.
- **NX (Assembly Navigator):** distinguishes the **work part** (edit in context, the rest greyed) from the **displayed part**
  (the part on its own; the navigator re-roots on it). Our Focus is the work part and our Edit Alone is the displayed part.
- **Inventor / Solid Edge:** end-of-part marker, Relationships folders; Solid Edge's PathFinder has a lower pane listing the
  selected component's relationships, so mates aren't repeated under every row.
- **Onshape (Instances list):** sub-assemblies expand in place; mates in a folder; user folders; a filter with tokens
  (`:part`, `:assembly`, `:mate`, `:errors`, `:warnings`, `:suppressed`; filtering by warnings added 18 Sep 2026); eyes on hover.
- **Shapr3D (touch first):** Items Manager (tree view on iPad since late 2024) and a separate History panel; users report that
  both open at once leave too little room even on a 12.9" iPad, and ask for resizing and collapse-all.

Fusion, NX, Inventor and Solid Edge are from product knowledge, not checked against their 2026 releases.

**Conventions users will expect:** assembly at the root with indented children and a type icon; the tree and viewport select
each other (a 3D pick opens the ancestors, marks the row and scrolls to it); hidden / suppressed stay in the tree, dimmed;
missing files in red; problems on collapsed parents; instance numbers; mates in a folder per assembly level; right-click /
long-press menu; collapse all and a filter once trees get long.

**Ours to keep:** rigid-set brackets; mate health on rows (broken / near / held / followed, the pulse after a pattern edit);
`SelectionBreadcrumbBar` tiers; unsaved dots; VR's bottom action bar, world pulse and the planned leader line; Make Focus and
Edit Alone as two clear modes.

## 3. Rules for keeping it uncluttered

1. A healthy row is one line: chevron, type icon, name, instance number. A badge or second line only when something needs attention.
2. One state slot per row, most severe wins: missing > broken > over-constrained > unsaved > under-constrained > fixed.
3. No buttons in phone rows. Select the row, act from a bar. Only exception: the eye-off icon on a hidden row (it is state).
4. Desktop gets hover affordances and optional columns; touch gets neither.
5. Nothing twice: mates once per assembly level (the selection's own mates go in the selection panel); the focus breadcrumb
   and the root row are the same row.
6. Collapsed below the first level by default; expansion remembered per document.

## 4. Focus and Edit Alone: the upstream tree

- **Make Focus (edit in context):** keep the whole tree, **dim the rows outside the focus** (the viewport already fades them to
  0.25) and mark the focused branch with a rail in the assembly-lens colour. A breadcrumb strip at the top names every level
  (`AssemblyFocusStack`'s label path) and each crumb jumps there (pop to that depth). Make Focus straight from a nested row
  (push each level). Tapping a dimmed row offers to move the focus there. **On a phone** the dimmed rows are not shown: the
  rows outside the focus reduce to the pinned ancestor chain (section 5).
- **Edit Alone (the target on its own):** **re-root the tree on the target.** Nothing upstream is drawn in the viewport, so
  nothing upstream gets a row. Above the tree: "Editing <name> [Done]" and one read-only line "in Rover > Mast", each crumb
  leaving Edit Alone to that level, plus **"used N x"** when the target's Part is placed more than once (an edit changes every
  placement; VR's B3). This one strip replaces today's Edit Alone row and the separate root row.
- **VR:** a room is the Edit Alone analogue and the design table is the single-part analogue. The room's docked tree (VR T2)
  gets the same context strip and "used N x"; the world tree, while a room is open, dims the rows outside it.

## 5. Desktop and phone

- **Desktop (docked pane):** one tree, any depth, 28-30 px rows; header with collapse all, a filter box and a Columns menu (off by
  default: eye, colour disc, transparency, DOF); hover shows the eye and lights the part; right-click menu as today; a flyout tree
  over the viewport while a tool panel holds the pane.
- **Phone portrait: the tree as a sheet** with three heights (peek: the header and the selected row; half; full) instead of a
  side panel at 66% width. In portrait the phone is short of width, not height, and indentation uses width. The root row becomes
  the sheet title (one level of indent saved). Rows 44-48 dp, no buttons. A bar for the selected row: Hide, Isolate, Focus,
  Alone, More (Fix / Float, Colour, Rename, Mate, Pattern, Delete). Feature rows get Edit, Roll back, Hide. The sheet drops to
  peek when a tool panel opens.
- **Phone, deep trees:** ancestors pin to the top while scrolling (like section headers in a contacts list); tapping one
  collapses back to it. Indent capped at about 4 levels (12 dp each); deeper rows stop moving right.
- **Phone landscape / tablet:** keep the side panel.

## 6. Missing features, ranked

Tier 1 is the foundation and the headline gap, tier 2 is what CAD users expect, tier 3 is power and polish.
Size: S under 2 days, M up to a week, L more.

| # | Feature | Tier | How | Client | Size |
|---|---|---|---|---|---|
| 1 | **Expand sub-assemblies and parts to any depth** | 1 | Pure `AssemblyTreeModel` (nodes keyed by **full occurrence path**, expanded set, lazy children), mirroring VR's `occurrence_tree_model.gd`; children from #2; a part's features from `GET /parts/{id}` on first open | Flutter | M |
| 2 | **Whole hierarchy in one call; virtualised rows** | 1 | Backend `GET /parts/{id}/assembly-tree`: nested occurrences with names, part ids, fixed / hidden / suppressed / missing, instance counts and rolled-up problem counts, no geometry. Client flattens visible rows into one `ListView.builder` (fixed extent, cheap scroll-to-row) replacing nested `ExpansionTile`s | Backend, both | M |
| 3 | **Two-way selection at any depth** | 1 | Widen `_selectedOccurrenceId` to a path; a viewport pick opens ancestors, marks and scrolls; a row selects by path. Reuse VR's B1 test (two placements of one sub-assembly) | Flutter | M |
| 4 | **Problems bubble up to collapsed parents** | 1 | Subtree counts from #2 (missing, broken / over-constrained, near, unsaved); one red or amber bubble; tap opens the first problem | Both | S |
| 5 | **Focus and Edit Alone context** | 1 | Section 4 | Flutter; VR rooms | M |
| 6 | **Declutter phone rows; selection bar** | 1 | Section 3 rules 1-3, the bar in section 5; desktop keeps right-click, adds hover eye | Flutter | S-M |
| 7 | Mates folder per assembly level; the selection's mates in the selection panel | 2 | Collapsed "Mates (n)" under each assembly row with a health bubble; the component drawer / desktop selection section lists the selected component's mates | Both | M |
| 8 | Search and filter | 2 | Name filter keeping ancestors of matches; tokens `:missing :errors :hidden :fixed :unsaved :mates` | Both | S-M |
| 9 | Phone portrait sheet | 2 | Section 5 (decided, section 8) | Flutter | M |
| 10 | Collapse all, expand to selection, remembered state | 2 | Header buttons; expanded paths per document in view preferences | Both | S |
| 11 | One instance-name format in both clients; fold repeats | 2 | `Bolt <2>` (section 8). Fold (on by default, can be switched off) more than 3 identical siblings into "Bolt M4 x4", expanding to the instances. A shared spec with golden JSON vectors (names, state icon, bubbles, actions per row kind) both clients test against, as the solver vectors are shared | Both | S |
| 12 | Hover linking | 2 | Row hover lights the part (existing highlight override); part hover lights the row. Desktop and VR laser | Flutter desktop, VR | S |
| 13 | Edit a feature in context from the tree | 2 | Double-click a feature under a nested part: focus its path, Part lens, open the feature panel (builds on assembly-scope section 5 item 10) | Flutter | M |
| 14 | Flyout tree over the viewport | 3 | While a docked tool panel holds the pane, a translucent pick-only tree top-left (SOLIDWORKS) | Flutter desktop | S-M |
| 15 | Optional columns | 3 | Columns menu: eye, colour, transparency, DOF; the colour disc moves here from the row | Flutter desktop | S |
| 16 | Drag to reorder / restructure | 3 | Desktop drag; phone More > Move to...; backend moves that carry mates | Backend, Flutter | L |
| 17 | Rollback bar | 3 | Desktop draggable bar; phone "Roll back to here" | Flutter | M |
| 18 | User folders | 3 | Display-only grouping on the Part | Backend, both | M |
| 19 | VR T2 / T3 (`feature-tree-review-2026-11-11.md`) | 2 | As planned there, plus the context strip and "used N x" and parts opening to features with a "Table" action | VR | M-L |
| 20 | Rename file... | 3 | A row's More (and the desktop menu) renames the placed Part and its file: the Part's name, its file on the next Save, and every `external_ref` that points at it, in every file that places it. Added from the device checks (owner, 1 Dec: 13.8 answer 3); a component never saved is renamed by Rename itself (X7) | Flutter; VR to follow | M |

**Left out on purpose:** buttons in phone rows (colour disc, always-on eye); mates repeated under every component; subtitles on
healthy rows ("Moves with ..." only on the selected row or its tooltip; the bracket is enough otherwise); hidden context rows in
Edit Alone; two trees side by side on a phone.

## 7. Phasing

| Phase | Contents | Notes |
|---|---|---|
| A, foundation | #2, #1, #3, #4, #6, the shared spec and vectors (#11) | The headline fix. VR can adopt the endpoint and bubbles at the same time |
| B, context | #5, #9, #10, #8; the build tree (P1-P3) | Q2 and Q3 answered (section 8). Briefs: section 10 |
| C, depth | #7, #13, #12, #14, #15; VR T2 | Run as section 11 says. Briefs: section 12. The VR parts of #7 and #12 move to Phase D with T3 (12.8, answer 8) |
| D, power | #16, #17, #18, #20; VR T3 | Backend work. Run as section 11 says. #20 added 1 Dec (13.8 answer 3). Briefs: section 14. Complete 3 Dec; device checks owed (14.8) |

**Tests:** pure model tests against the shared vectors in both clients (paths, merge on refresh, bubbles, names, actions per
row kind); a widget test that a viewport pick under the second placement of a sub-assembly opens the second branch; a scroll
test at 2,000 rows. Not testable headless: feel, the sheet's heights, readability on a device.

## 8. Owner's answers (20 Nov 2026)

1. **One tree**, with features under parts. The Part / Assembly lens still switches the toolbars; a part opened on its own shows
   the same tree with the part at the root.
2. **Phone portrait: a bottom sheet** with three heights; phone landscape and tablets keep the side panel.
3. **Focus upstream rows differ by layout:** dimmed in place on desktop (and tablet / landscape side panel); reduced to the
   pinned ancestor chain on a phone in portrait.
4. **Instance names `Bolt <2>`** in both clients (Flutter changes from `bolt:2`; VR already uses it).
5. **Yes, add `GET /parts/{id}/assembly-tree`** (the whole hierarchy in one call, with rolled-up problem counts).
6. **Repeated parts are grouped by default** ("Bolt M4 x4", more than 3 identical siblings), with a switch to turn grouping off
   (a header / Columns-menu toggle, remembered in view preferences).

## 9. Phase A: implementation briefs

Phase A is built by a chain of sessions: a **manager** session that hands out these briefs, checks the results and keeps the
progress table (9.7) current, and **worker** sessions that each build one chunk. This section is the single source of truth.
A worker prompt only needs to name its chunk; everything else is here.

### 9.1 Order and gates

```
A1 contract (DIDSA-CAD: backend + spec + vectors)
 ├── A2 Flutter tree logic (DIDSA-CAD client, pure)      ──> A3 Flutter tree widget ──> A4 Flutter integration
 └── A5 VR adoption (DIDSA-VR)                            (A5 can run alongside A2-A4)
```

- A chunk starts only after the chunk it depends on is **merged to `main`**, and starts from `main`.
- Owner device checks: after A4 (the Flutter tree on a phone and on desktop) and after A5 (the headset).
- Phase B to D get briefs of their own after Phase A has been used.

### 9.2 The contract (fixed once A1 merges)

A1 produces these. After A1 merges, nobody else changes them. A worker that needs a change says so in its report, and the
manager changes the contract in both repos at once.

1. **`GET /parts/{part_id}/assembly-tree`** (backend), with its response schema documented in `docs/assembly-tree/spec.md`.
2. **`docs/assembly-tree/spec.md`**: the rules both clients follow:
   - display names (name override, then the Part's name, then the file name if a person chose it, then "Component N"),
     with `<n>` instance suffixes, written `Bolt <2>`;
   - grouping repeats (on by default, can be switched off);
   - the single state slot and its severity order: missing > broken > over-constrained > unsaved > under-constrained > fixed;
   - problem counts on collapsed rows;
   - how the visible rows are listed for a given set of open rows (order, depth, group rows);
   - row keys (the full occurrence path; how a group row and a feature row are keyed).
3. **`docs/assembly-tree/vectors.json`**: input trees and expected outputs for every rule in the spec, produced by a small
   reference implementation in `tools/assembly_tree_vectors/` (with its own test), not typed by hand. Flutter tests read it
   from `../docs/assembly-tree/vectors.json`. VR copies it to `tests/fixtures/assembly_tree_vectors.json` and registers it in
   `tests/fixtures/README.md`, as it does the other vector files.

"Unsaved" is client-side state: the vectors take it as an input; the backend never reports it.

### 9.3 Every worker

- **Read first:** the repo's `CLAUDE.md` (DIDSA-VR has one; DIDSA-CAD has none), `docs/status.md`, sections 1 to 8 of this doc,
  your brief, and the contract (9.2) if your chunk comes after A1. Read only the files your brief names, plus what they lead
  you to.
- **Stay in your chunk.** Don't change files another chunk owns, and don't change the contract.
- **Branch:** the branch your session is given. When done, push and open a PR into `main` titled `Tree A<n>: <summary>`, with a
  body in the format of 9.4.
- **Tests:** the commands CI runs for the parts you touched, all passing before you report. DIDSA-CAD backend:
  `python -m pytest tests/ -m "not gears" -n auto` in `backend/` (or the files you touched plus the assembly files, if the whole
  suite is too slow here; say which). Client: `flutter analyze` and `flutter test` in `client/`. DIDSA-VR: `tests/ci.sh`
  (see its `CLAUDE.md` for adding test files).
- **Docs:** add an entry to that repo's `docs/status.md` (what was built, the tests, what is not verified). Don't edit 9.7:
  the manager owns it.
- **Say what you could not verify.** Never write that something works on a device.

### 9.4 Report format (the PR body and the reply to the manager)

```
Chunk: A<n>   PR: <link>   Branch: <name>
Built: <bullets>
Differs from the brief: <bullets, or "nothing">
Contract change needed: <none, or what and why>
Tests: <files added/changed>; <command> -> <pass/fail counts>
Not verified: <bullets>
Owner should try: <bullets, or "nothing yet">
```

### 9.5 Manager checks before merging

1. CI is green on the PR.
2. The report matches the brief: every "Done when" point is covered, and differences are explained.
3. The diff stays inside the chunk; the contract is untouched (after A1).
4. Run `/code-review` on the PR and act on what it finds.
5. Anything bigger than a one-line fix goes back to the worker with a short list; the manager doesn't implement it.
6. After merging: update 9.7 (the manager owns it: commit it on the manager's own branch and bring it to `main` in a small docs
   PR now and then) and give the owner the next worker prompt (and the device check, where 9.1 says so).

### 9.6 The briefs

#### A1. Contract: hierarchy endpoint, spec and vectors (DIDSA-CAD)

**Suggested model:** strongest. **Size:** M. **Depends on:** nothing.

**Build:**
- `GET /parts/{part_id}/assembly-tree` in `backend/app/document/router.py` (next to `list_occurrences` and
  `get_constraint_status`), with its schemas in `schemas.py`. One nested response from the root Part down. Each occurrence node
  has:
  - `occurrence_id` and `path` (occurrence ids from the root);
  - `external_ref`, `ref_part_id` and `resolved_part_id`;
  - `part_name` (the resolved Part's own name, so clients don't need a fetch per Part), `name_override`;
  - `kind` (`assembly` / `part` / `missing`), `fixed`, `hidden`, `suppressed`, `color`;
  - `constraint` (status, dof, rigid set: what `constraint-status` reports for it within its parent);
  - `feature_count` (so a part row knows whether to show a chevron);
  - `children`.

  Each assembly node (the root included) also has `mates` and `patterns` summaries (count; broken, near, held / lost counts)
  and a rolled-up `problems` count for its subtree (missing, broken or over-constrained, near).
- **Guards:** a reference cycle or a Part placed inside itself must not recurse; mark the node and stop. Cap the depth (say
  32) and the node count, and report when a cap was hit. Pattern copies are not nodes.
- **Cost:** time it on the VR gear-train demo (`DIDSA-VR/demo/assemblies/gear_train/`, if reachable, or an equivalent fixture)
  and on a synthetic tree of about 2,000 occurrences. If the constraint status makes it slow, put it behind `?status=true`
  (default to whatever keeps a typical tree under about 300 ms) and say so in the spec.
- `docs/assembly-tree/spec.md`, `docs/assembly-tree/vectors.json` and `tools/assembly_tree_vectors/` as in 9.2. Write the
  rules from today's behaviour where it already agrees: Flutter's `occurrenceDisplayName`, `looksGeneratedName` and
  `_withInstanceOrdinal` (`client/lib/viewport3d/assembly_tree_panel.dart`) and VR's `occurrence_tree_model.gd`
  (`apply_instance_names`, `state_icon`). The owner's answers in section 8 settle where they differ.

**Done when:**
- `backend/tests/test_assembly_tree.py` covers:
  - two levels;
  - one sub-assembly placed twice (distinct paths, same child ids);
  - a missing file, and hidden / suppressed / fixed;
  - the problem roll-up;
  - the cycle guard and the caps;
  - agreement with `/occurrences` and `/constraint-status` level by level.
- The reference implementation's test passes, and the vectors cover every rule in the spec, including grouping on and off and
  a tree with more than 3 identical siblings.
- The spec names every field and rule a client needs, so the A2 and A5 workers don't have to read the backend.

**Don't touch:** client code, DIDSA-VR.

#### A2. Flutter tree logic (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** A1.

**Build:**
- The DTOs and `getAssemblyTree(partId)` in `client/lib/api/document_api_client.dart`, matching the spec.
- `client/lib/assembly/assembly_tree_model.dart`, pure Dart with no widgets:
  - nodes keyed by full path, a set of open rows, and the grouping switch;
  - `visibleRows()`, a flat list of rows for a given set of open rows. Each row has its depth, kind, label, state slot,
    problem count, group count and key;
  - lazy feature rows under a part (`setFeatures(path, features)`), named with the existing `featureDisplayName`;
  - the root Mates and Patterns folders as rows (per-level mates is Phase C);
  - `reveal(path)`, which returns the rows to open so a path is visible, and `indexOf(key)`;
  - `merge(newTree)`, which keeps the open rows and the selection after a refresh (VR's `merge_children` is the precedent).

**Done when:** `client/test/assembly_tree_model_test.dart` passes every vector in `../docs/assembly-tree/vectors.json`, plus
these cases:
- two placements of one sub-assembly give distinct keys;
- `reveal` on a 4-deep path;
- `merge` keeps what was open;
- feature rows appear under an open part.

`flutter analyze` is clean.

**Don't touch:** `part_screen.dart`, `assembly_tree_panel.dart` and any widget.

#### A3. Flutter tree widget (DIDSA-CAD `client/`)

**Suggested model:** mid-tier, or the strongest if A2's report flags trouble. **Size:** M. **Depends on:** A2.

**Build:** a new widget, `client/lib/viewport3d/assembly_tree_view.dart`. It doesn't replace anything yet; A4 swaps it in.
- It draws `AssemblyTreeModel.visibleRows()` in one `ListView.builder` with a fixed row height: 30 px on desktop, 48 dp on a
  phone (use `LayoutModeScope`).
- Rows follow the rules in section 3:
  - one state slot, problem counts on collapsed rows, and the unsaved dot;
  - the rigid-set bracket is kept;
  - an eye-off icon only on hidden rows;
  - no buttons in phone rows; a hover eye on desktop.
- Interaction:
  - tap to select, long-press for the menu or multi-select, right-click for the context menu (keep today's callbacks and
    multi-select behaviour);
  - a selection bar for phone (Hide, Isolate, Focus, Alone, More), passed in as callbacks.
- Header: title, collapse all, and the grouping switch (the widget only reports the change; A4 saves it).
- It keeps today's `visible` / `docked` / Edit Alone / focus-label inputs, so it can sit where the old panel sits.
- An `AssemblyTreeController` with `reveal(path)` that scrolls the row into view.

**Done when:** `client/test/assembly_tree_view_test.dart` covers:
- a nested row opens and closes;
- `reveal` scrolls to a row 4 deep among 2,000 rows (it builds only what is on screen);
- a problem count shows on a collapsed parent;
- a phone row has no buttons, and a hidden row shows the eye-off;
- the selection bar's callbacks fire;
- the grouping switch reports its change;
- the desktop hover eye appears.

`flutter analyze` is clean.

**Don't touch:** `part_screen.dart`, the old `assembly_tree_panel.dart`, the model (raise a problem with it in the report).

#### A4. Flutter integration (DIDSA-CAD `client/`)

**Suggested model:** strongest (`part_screen.dart` is about 30,000 lines). **Size:** M-L. **Depends on:** A3.

**Build:**
- In `part_screen.dart`, the Assembly tree uses `AssemblyTreeView`, fed by `getAssemblyTree` wherever the tree's
  occurrences and constraint status are fetched today. Keep the existing `/occurrences` fetches the rest of the screen relies on.
- **Selection by path:** `_selectedOccurrenceId` becomes a path. A viewport pick calls `reveal` (expand, mark, scroll). A row
  selects by path. Use VR's B1 test as the model: a pick under the second placement of a sub-assembly must reveal the second
  branch.
- **Nested rows' actions act on the right thing:**
  - Hide / Isolate are per path, so hiding a child under one placement does not hide it under the other. Check
    `occurrence_visibility.dart`, which matches bare ids today.
  - Fix / Float, Rename and Delete go to the occurrence on its parent Part. Delete warns "changes every placement (used N×)".
  - Make Focus from a nested row pushes each level onto `AssemblyFocusStack`.
- **Names** become `Bolt <2>` everywhere, through the spec's rules (about 7 files use `occurrenceDisplayName` /
  `occurrencePathDisplayName`).
- The grouping switch is saved in view preferences, on by default.
- Remove the old `AssemblyTreePanel`. Move its pure helpers that other files import (`mateDisplayName`, rigid-set helpers,
  `componentPatternDisplayName`, …) to a file of their own, so imports stay simple.

**Done when:** `part_screen_test.dart` has an "Assembly tree" group covering:
- a pick under the second placement reveals the right row;
- a row tap selects by path;
- hiding a nested row hides only that placement;
- Fix on a nested row PATCHes its parent Part;
- Make Focus from a nested row, then the breadcrumb back;
- the grouping switch is saved.

Also: the old panel's tests are moved or retired (say which), `flutter analyze` is clean, and the whole `flutter test` passes.

**Don't touch:** the backend and the contract; Phase B items (the phone sheet, the full breadcrumb strip, search).

#### A5. VR adoption (DIDSA-VR)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** A1 (can run alongside A2 to A4).

**Build:**
- `scripts/assembly_tree_window.gd` reads `GET /parts/{id}/assembly-tree` once instead of one request per level, and falls
  back to the per-level fetch on a 404 (an older backend).
- `scripts/tree/occurrence_tree_model.gd` follows the spec for names, grouping (on by default; a switch in the window header,
  saved with the other user settings), the state slot and problem counts on collapsed rows.
- Copy the vectors into `tests/fixtures/assembly_tree_vectors.json` and register them in `tests/fixtures/README.md`.
- Keep everything T1 does: selection by path, the pulse, the bottom bar, refresh in place.

**Done when:**
- `tests/occurrence_tree_model.gd` passes every vector;
- `tests/occurrence_tree_actions.gd` passes with a fake backend that serves the new call, and with one that 404s;
- `tests/e2e_assembly_tree.gd` (named in the 11 Nov review, never written) runs against a live backend from `main`: it opens a
  two-level assembly, fixes a nested part from the tree, and checks that a grip on that part is refused. It is added to
  `tests/e2e_ci_list.txt`.
- `tests/ci.sh` is clean, and the test files are registered as the repo's `CLAUDE.md` says.

**Don't touch:** rooms, the design table, T2 / T3 work, DIDSA-CAD.

### 9.7 Progress

| Chunk | Status | PR | Model used | Notes |
|---|---|---|---|---|
| A1 contract | merged 20 Nov | #388 | strongest | One send-back (suppressed mates counted, one failing level failed the call, GET wrote mate refs); all fixed. Added states `cycle`, `near`; `status` off by default; `status_failed` / `status_incomplete`. |
| A2 Flutter logic | merged 20 Nov | #389 | mid-tier | One send-back (refresh lost open groups while grouping was off; small API/model nits); all fixed. 36/36 vectors. |
| A3 Flutter widget | merged 20 Nov | #390 | mid-tier | One send-back (late tree / hidden pane lost reveals and root features; eye rules; repeat feature requests); all fixed. A4 must call `forgetFeaturesRequest` on a failed fetch. |
| A4 Flutter integration | merged 20 Nov | #391 | strongest | One send-back (raw ids at root, session-hidden after focus, status fallback, Edit Alone depth, error handling). Owner device check: row select doesn't highlight in the viewport, Hide / Isolate on a sub-assembly don't reach its children, grouping switch too big, wants zoom to selection: follow-up A4.1 (#392, merged 21 Nov). Owner re-checked on phone and desktop. |
| A5 VR adoption | merged 20 Nov | VR #96 | mid-tier | One send-back (a Part-not-found 404 forced the old per-level reads for good; Fix/Float icon stale; null children crashed); all fixed. 36/36 vectors. Render check (Xvfb/Mesa, 8 scenarios) as expected; found an intermittent stale tree after Float and clipped state hints: follow-up A5.1 (VR #98, merged 20 Nov after one send-back), render check script in VR `tools/assembly_tree_render_check/` (VR #97). Owner headset check done. |

**Phase A closed 21 Nov 2026.** Every chunk needed one send-back; the owner's device checks found what review could not
(row → viewport highlight, Hide / Isolate reaching a sub-assembly's children, the grouping switch's size, zoom to selection).

## 10. Phase B: implementation briefs

Phase B is #5 (Focus and Edit Alone context), #9 (phone portrait sheet), #10 (collapse all, expand to selection, remembered
state), #8 (search and filter) and, added by the owner on 21 Nov, the build tree on the one tree (P1-P3, 10.6). It runs as Phase A did (section 9): a manager hands out these briefs, checks results and
keeps 10.7; workers build one chunk each. This section is the source of truth for Phase B; where it says "as 9.x", that
subsection applies with `A` read as `B`.

**VR is in Phase B**, in three small chunks: a faster row build (B6), search and remembered state (B7), and the world tree's
room context plus the row-hint order (B8). The room's own docked tree, with its context strip, stays with VR T2 in Phase C
(section 7). The room console already says "Placed N times: editing it here changes all of them", so VR's "used N x" exists.

### 10.1 Order and gates

```
B1 contract additions (DIDSA-CAD: spec 11-13 + reference + vectors v2)
 ├── B2 Flutter #10 + #8 ──> P1 live part (model, view) ──> P2 Part lens ──> P3 sketcher, old panel gone
 │     ──> B3 Flutter #5 ──> B4 Flutter phone sheet ──> B5 Flutter phone deep trees
 └── B7 VR #10 + #8 (also after B6)
B6 VR row build (no dependency; can start now) ──> B7 ──> B8 VR room context and row hints
```

- A chunk starts only after the chunks it depends on are **merged to `main`**, and starts from `main`.
- The Flutter chunks run one at a time (all of them touch `part_screen.dart`); the VR chain runs alongside.
- VR #97, the A5 render check, merged 21 Nov as `tools/assembly_tree_render_check/assembly_tree_render_check.gd` (its PR
  first had it as `tests/e2e_assembly_tree_render.gd`); VR workers run it from there.
- **Owner device checks** after every user-facing chunk: B2 (phone and desktop), P2 (the Part lens on desktop and
  phone: a part opened alone, and a part focused inside an assembly), P3 (the sketcher's tree, convert pick), B3 (desktop, and a tablet or a phone in
  landscape), B4 and B5 (phone portrait), B6, B7 and B8 (headset). B1 has none.

### 10.2 Contract additions (B1; fixed once B1 merges)

B1 adds three sections to `docs/assembly-tree/spec.md` and new case kinds to the vectors, so Flutter and VR filter, restore
and draw the live part the same way. In sections 1-10 only additions: the new row kinds in section 7's list and the new keys in
section 8's table. The endpoint does not change, and the 36 existing cases stay as they are. After B1 merges, changes go through the manager, as 9.2 says.

**Spec section 11, Filter (#8).** Input: a query string, plus everything section 7 takes. Output: rows and `unknown`.

- **Parsing:** split on whitespace. A word starting with `:` is a token; any other word is a name term. Case does not matter.
  An empty query (or only spaces) means no filter: section 7's rows.
- **Tokens:** `:missing` (state `missing`); `:errors` (state `missing`, `cycle`, `broken` or `over_constrained`: the bubble's
  `error` set); `:warnings` (state `near`); `:unsaved` (state `unsaved`); `:fixed` (the `fixed` flag, whatever the state);
  `:hidden`; `:suppressed`; `:parts` (kind `part`); `:assemblies` (kind `assembly`). `:mates` waits for Phase C (mates are not
  rows yet). An unknown token is left out of the matching and listed in `unknown` (in query order,
  lower case), so a client can say "unknown filter :foo".
- **Which rows can match:** every occurrence row at any depth, whatever the open keys; feature rows only where features were
  fetched (a client cannot find features it has not read; it says so in the filter's hint). Group rows, folders and the root
  never match themselves.
- **A row matches** when its `label` contains every name term (substring, so `<2>` finds instance 2) and it meets every known
  token (AND).
- **Listed:** the root; every match; every ancestor of a match: occurrence rows and, with grouping on, the group row a match
  or an ancestor sits in. Order and depth as section 7. Folders are not listed while a filter is on. Each row gains
  `match` (true / false; the root false). A listed row is `open` when something below it is listed; a match with nothing
  listed below is `open: false` (its `expandable` as usual). Bubbles follow section 6 with these `open` values.
- **The filter does not change the open keys.** Clearing it gives section 7's rows for the same open keys. Opening or closing
  a row while a filter is on is not offered (the chevron is inert). Selecting a row and then clearing the filter reveals it
  (section 8).
- **Without `status`,** `:errors` and `:warnings` can only find what section 5 lists for that case; a client says the status
  is still loading.

**Spec section 12, Remembered open rows (#10).**

- **What is stored:** the open keys (section 8) of one document's tree, per document, in the client's own storage. Which
  document key a client uses (file path, cloud project and path) is the client's choice; the stored keys are the spec's.
  At most 2,000 keys; beyond that, keys are kept in visible-row order (everything open) and the rest dropped.
- **Restore** (opening a document, and the existing refresh rule of section 8): keep a stored key when it names a row of the
  new tree that can open, under **either** grouping setting (so switching grouping off and on loses nothing); drop the rest.
  Feature keys are never open keys. Output in visible-row order with everything open, so it is deterministic.
- **Collapse all** empties the open keys (the root stays open). **Expand to selection** adds section 8's reveal keys for the
  selected path. Both are stored.
- Restoring does not move the camera or change the selection. Edit Alone's re-rooted tree (B3) is not stored: it starts with
  its root open and reveals the selection.

**Spec section 13, the live part (the build tree).** One row at a time is the live part (10.6, "The build tree").

- **Inputs** (besides section 7's): the live row's key (`""` for a part opened alone); its features in build order, each with
  `id`, `label`, `type` and the state flags `lost_reference` (with a reason), `moved_reference`, `pending_detail`,
  `rolled_back`, `hidden`; its bodies, surfaces and curves (`id`, `label`, `hidden`); its default planes' hidden flags.
- **Rows under the live row**, after anything section 7 already lists under it (its child occurrences; at the root, also the
  Mates and Patterns folders): the folders, then its features in build order (replacing the Phase A feature rows of that
  row). Folders in order `bodies_folder`, `planes_folder`, `surfaces_folder`, `curves_folder`; each shown only when it has
  something in it, `planes_folder` always; all collapsed by default; `count` = items. Inside: `body` / `surface` / `curve`
  rows; in Planes the three `default_plane` rows (XY, XZ, YZ) then the plane features (`type` `create_plane`), which also stay
  in the build order.
- **Keys** (all under the live row's key `K`, as section 8 writes them): folders `K#bodies`, `K#planes`, `K#surfaces`,
  `K#curves`; `K#body:<id>`, `K#surface:<id>`, `K#curve:<id>`; default planes `K#plane:xy` / `xz` / `yz`; a plane feature in
  the Planes folder `K#plane:<feature id>` (its build-order row keeps `K#feature:<id>`). B1 confirms that a feature id can
  never be `xy`, `xz` or `yz`.
- **When a row becomes live** its key is added to the open keys (it shows open); the user can close it.
- **The feature state slot,** one per row, most severe first: `lost_reference` (red), `moved_reference` (amber),
  `pending_detail`, `rolled_back` (dimmed), `hidden` (eye-off), else `none`. Body / surface / curve rows: `hidden` or `none`.
  Folders never carry a state or bubble.
- **Filter (section 11) on these rows:** feature, body, surface, curve and plane rows can match (by label); `:errors` also
  matches `lost_reference`, `:warnings` matches `moved_reference`; `:hidden` matches hidden features, bodies, surfaces,
  curves and planes; new tokens `:features` (any feature row) and `:sketches` (`type` `sketch`). Folders never match, but a
  match inside one lists the folder (open), as a group is listed.
- **Remembered rows (section 12):** folder keys can be open keys; feature, body, surface, curve and plane keys never are.

**Vectors, version 2** (B1 has not started, so everything is one version): new case kinds `filter` (section 7's inputs plus
`query`; `expected`: `{rows, unknown}`), `restore` (inputs `stored`, `grouping`; `expected`: the kept keys), and, with the
live-part inputs added, `live_part` (`expected`: rows), `live_part_filter` and `live_part_restore`. All generated by
`tools/assembly_tree_vectors/`, never by hand. A client's vector test runs every kind it implements and **fails on a kind it
does not know**, except where its chunk says to skip one by name until a later chunk. B1 updates
`client/test/assembly_tree_model_test.dart` only to skip the five new kinds by name; B2 removes the skip of `filter` and
`restore`, P1 of the three `live_part` kinds. VR keeps its v1 copy until B7 copies v2; B7 implements `filter` and `restore`
and skips the `live_part` kinds by name (VR's BUILD tab adopts section 13 in Phase C, with T2).

### 10.3 Every worker

As 9.3, plus what Phase A taught (and section 11, which applies to every phase):

- **PR title** `Tree B<n>: <summary>`; body as 10.4.
- **Background answers:** any request whose answer can land after a newer edit, a newer request or a different document
  (tree, status, features, a restore on open) must drop stale answers with a token or sequence number, and a test must
  deliver a late answer and show it dropped. (A4, A5 and A5.1 each found one.)
- **Keep the contract's behaviour:** status is off by default; structure first, status in the background; the states as
  given, `cycle`, `near`, `fully_constrained` and `status_failed` included.
- **Screenshots where a render is possible:** Flutter through `tools/gui_harness/` (Linux release build under Xvfb; see its
  README), VR through `tools/assembly_tree_render_check/` (Xvfb + Mesa against a live backend). Put them in the PR. A Mesa or
  Xvfb render is not a phone or the headset; say which you have.
- **Repo rules that tripped Phase A:** DIDSA-VR test registration (`tests/run_all.sh`, a row in `tests/README.md`,
  `tests/e2e_ci_list.txt` for live-backend tests); generated vectors are never edited by hand.

### 10.4 Report format

As 9.4 with `Chunk: B<n>`, plus one line before "Not verified":
`Screenshots: <files or links, what renderer, or "none possible: why">`.

### 10.5 Manager checks before merging

As 9.5, plus: run `/code-review` on the PR **and again on every fix round** before saying merge (A4's unchecked fix round
needed a follow-up); after a user-facing chunk merges, give the owner the device check from 10.1 with what to try.

### 10.6 The briefs

#### B1. Contract additions: filter, restore, the live part (DIDSA-CAD)

**Suggested model:** strongest. **Size:** S-M. **Depends on:** nothing (Phase A merged).

**Build:** spec sections 11, 12 and 13 as 10.2 sets them, plus the additions to sections 7 and 8, (worded for a client author who never reads the backend); the filter
restore and live-part functions in `tools/assembly_tree_vectors/reference.py`, their tests in `test_reference.py`, the generator
writing `version: 2` with the new cases; `vectors.json` regenerated. Cases at least: a name term deep in a collapsed branch
(ancestors listed open); a match inside a group (group row listed); two name terms (AND); `<2>`; each token; a token plus a
name; an unknown token; `:errors` with and without status; a fetched and an unfetched feature; an empty query equal to
section 7; restore with a deleted row, a group key with grouping off, a key of a row that can no longer open, a feature key.
Live part: a part opened alone (empty folders hidden, Planes always); the live part three levels down in an assembly; every
feature state, and two states on one feature (the most severe wins); a filter on a lost reference inside a collapsed live
part; a filter match inside Bodies; `:sketches` and `:features`; restore with a folder key and with a feature key.
The skip in `client/test/assembly_tree_model_test.dart`.

**Done when:** `test_reference.py` passes and fails when `vectors.json` differs from the generator; the 36 v1 cases are
byte-for-byte as before apart from `version`; `flutter test test/assembly_tree_model_test.dart` passes; the vectors workflow
is green.

**Don't touch:** the endpoint, spec sections 1-10 beyond the additions to 7 and 8, client code (other than the skip),
DIDSA-VR.

#### B2. Flutter: remembered state, expand to selection, search (#10, #8) (DIDSA-CAD `client/`)

**Suggested model:** strongest (it reaches `part_screen.dart`). **Size:** M. **Depends on:** B1.

**Build:**
- `AssemblyTreeModel`: `filteredRows(query)` (spec 11) and `restoreOpenKeys(stored)` (spec 12), passing the new vectors;
  remove B1's skip of `filter` and `restore` (the `live_part` kinds stay skipped until P1).
- `AssemblyTreeView` header: a filter field (an icon that opens it on a phone, a box on desktop; Esc / clear closes it) with
  the hint "Name, or :errors :missing :hidden ..."; an `unknown` note; matches marked, ancestors plain; "Expand to selection"
  next to collapse all (and in the row menu). Keep the header one line on a phone (the A4.1 lesson: no oversized controls).
- `part_screen.dart`: store open keys per document (`ViewPreferences` or a small store beside it, keyed by the document's
  file / project identity), restored when the tree first arrives; collapse all and expand to selection stored. A tree
  answer for an earlier document, or one landing after the user already opened or closed rows, must not overwrite them.

**Done when:** model tests pass every v2 vector; view tests: the filter lists a deep match with its ancestors and clearing
it restores the rows, an unknown token shows its note, expand to selection opens a 4-deep path and scrolls; `part_screen_test`
"Assembly tree" adds: open keys survive a reopen, a stale tree answer for the previous document is dropped, a user
collapse before the tree arrives is kept, collapse all is stored. `flutter analyze` clean, whole `flutter test` passes.

**Don't touch:** the contract, Focus / Edit Alone (B3), the phone sheet (B4), the Part lens / `FeatureTreePanel` (P1-P3).

#### The build tree (P1-P3): the owner's decisions and the target

Added 21 Nov 2026 from `docs/assembly-tree/build-tree-briefs.md` (now a pointer to here). The owner's answer 1 (section 8) is
**one tree**, but no phase owned the build tree: the Part lens and the sketcher still draw the old `FeatureTreePanel`
(`client/lib/viewport3d/feature_tree_panel.dart`, about 1,370 lines). P1-P3 go after B2 and before B3, so that B3-B5 are
built once, for one tree.

**Owner's decisions (21 Nov 2026):**

1. **The Part lens inside an assembly shows the whole tree.** The assembly tree stays, dimmed outside the focus as B3 builds it,
   with the focused part's row open to its folders and features. The lens switches the toolbars, not the tree. A part file
   opened on its own shows the same widget with the part as the root.
2. **Tapping a feature row selects it**, the same as an assembly row: it highlights what the feature made in the viewport and
   shows the bar. **Edit** is in the bar, on a double-tap (touch) and on a double-click (desktop); the right-click /
   long-press menu still has it. This replaces today's tap, which opens the edit panel and rolls back.

**Target behaviour:**

- **One widget everywhere.** `AssemblyTreeView` draws the Assembly lens, the Part lens and the sketcher's read-mostly tree.
  `FeatureTreePanel` goes in P3; `EditAloneRow` goes in B3 (after P3 it is used only by `AssemblyTreeView`).
- **The live part** (spec 13): the root when a part is opened on its own, or the focused part's row in the Part lens inside an
  assembly. Only its rows are editable, pickable and carry the full feature state. Feature rows under other parts stay as
  Phase A made them: read-only names (editing them in context is #13, Phase C).
- **Under the live part, in today's order:** the folders **Bodies**, **Planes** (the three default planes, then the plane
  features), **Surfaces** and **Curves**, collapsed, each shown only when it has something in it (Planes always); then its
  **features in build order** (plane features included, as the old panel lists them in both places). Bodies, surfaces and
  curves come from `GET /mesh`, as today.
- **Feature row:** the type icon (the existing SVGs, `feature_tree_panel.dart`'s icon map), the name (`featureDisplayName`),
  one state slot: lost reference (red; the reason in the tooltip and the bar) > moved or held reference (amber) > waiting for
  detail (the LOD pending marker) > after the rollback point (dimmed) > hidden (eye-off). The LOD "pin to coarse" control
  leaves the row (see P1).
- **The bar** (phone; desktop keeps the right-click menu and the double-click): feature rows **Edit**, **Roll back to here**,
  **Hide / Show**, **More** (Delete with today's cascade confirmation, Pin to coarse where it applies, anything else the old
  row menu had). Body / surface / curve rows: **Hide / Show**, **Zoom**, More. Default planes: **Show / Hide**; their tap opens
  the plane sheet, as today.
- **Picker modes are rules in the model**, not separate widgets: each row is *pickable / picked / locked (with a reason)*;
  while a picker is open its banner replaces the bar. Modes: the sketch picker for a pending Extrude; the Mirror / Pattern
  source multi-picker; convert pick in the sketcher (`TreeConvertPick`: earlier sketches pickable, later ones locked with the
  reason); the sketcher's read-mostly lock (`lockedReason`). Multi-select (long-press) keeps its header.
- **Search and remembered rows** (B2) work on the live part too; all its features are fetched, so all can match.

#### P1. Live part in the model and the widget (DIDSA-CAD `client/`)

**Suggested model:** mid-tier; the strongest if B2's report flags trouble in the model or the view. **Size:** M.
**Depends on:** B2.

**Build:**
- **`AssemblyTreeModel`** (`client/lib/assembly/assembly_tree_model.dart`):
  - the live-part inputs (`setLivePart(key, ...)` with features and their state flags, bodies, surfaces, curves, plane
    features) and spec 13's rows, kinds, keys and state slot, passing the `live_part`, `live_part_filter` and
    `live_part_restore` vectors (remove B1's skip of them). The live part's features replace what `setFeatures` gave that row;
    other rows keep `setFeatures`.
  - picker rules: `setPicker(...)` giving each row a pickable / picked / locked-with-reason flag on `AssemblyTreeRow`.
  - multi-select: the view's `selectedKeys` / `onMultiSelectToggle(row)` work on **row keys** (spec 8 and 13). Part screen's
    multi-select state uses `TreeMultiSelectKeys` (`tree_multi_select_controller.dart`: `feature:<id>`, `body:<id>`, ...),
    which are not row keys; add a pure mapping both ways (on the model or in that file) for P2 to use. Don't change
    `TreeMultiSelectKeys`' format.
- **`AssemblyTreeView`** (`client/lib/viewport3d/assembly_tree_view.dart`):
  - folder, feature, body / surface / curve and plane rows, icons from the existing feature SVGs, one state slot;
  - the feature, body and plane bars, as callbacks in the view's existing style: reuse `onHideSelected`, `onZoomSelected`,
    `onMoreSelected`; add `onEditSelected` and `onRollbackSelected`;
  - `onRowEdit(row)`, raised by a double-tap and a double-click (there is no `onEdit` today); `onRowTap` stays select-only;
  - the picker banner in place of the bar while a picker is open; the multi-select header (`multiSelectHeader`) for feature
    rows;
  - the coarse pin: a More action everywhere and, on desktop, a pin column that is off by default. There is no Columns menu
    yet (#15, Phase C); its switch is an icon toggle in the desktop header like the grouping toggle, saved in
    `ViewPreferences`, and moves into the Columns menu in Phase C.

**Done when:** model tests pass every `live_part*` vector; view tests: a part opened alone draws its folders and features in
order; a tap selects and does not edit, a double-tap edits; a lost reference shows red with its reason in the bar; Roll back
to here fires; in sketch-picker mode ineligible rows are locked and the banner shows; the source multi-picker ticks rows; the
sketcher lock shows its reason; long-press multi-select; the desktop pin column and its toggle; the multi-select key mapping
round-trips. `flutter analyze` clean.

**Don't touch:** `part_screen.dart`, `feature_tree_panel.dart`, the contract.

#### P2. The Part lens on the one tree (DIDSA-CAD `client/`)

**Suggested model:** strongest (`part_screen.dart` is about 30,000 lines; the riskiest chunk of the overhaul). **Size:** L.
**Depends on:** P1.

**Build:**
- **`part_screen.dart`:** `_buildFeatureTreePanel` (docked pane and phone panel) draws `AssemblyTreeView`:
  - a part opened alone: the root is the part, live;
  - inside an assembly: the whole tree, the focused part live and open;
  - switching lens changes the toolbars and which row is live, and keeps the tree, its open rows, the scroll position and the
    selection.
- **Wiring:** every `FeatureTreePanel` input moves to the new tree or is listed as dropped, with the reason:
  - `onFeatureTap` / `onFeatureLongPress` / `onFeatureContextMenu`, and the body, surface and curve tap / long-press /
    context-menu callbacks;
  - `onReferencePlaneTap` (opens the plane sheet) and `onReferencePlaneVisibility`;
  - the hidden sets and lost / moved references; pending detail and `onToggleCoarsePin`;
  - `onSketchPicked` (Extrude's sketch picker), `onFeaturePickerToggle` (Mirror / Pattern source), `onMultiSelectToggle`
    and the multi-select header (through P1's key mapping);
  - `editAloneLabel` / `onEditAloneDone` (to the view's own inputs of the same names; B3 replaces them with the strip);
  - the resize handle and the docked / overlay layouts.
- **Tap now selects.** `_onFeatureTap`'s edit-and-rollback flow moves to the bar's Edit, the double-tap and the menu. A tap
  selects the feature and highlights what it made through the existing highlight path. A body or face picked in the viewport
  reveals and marks its feature row (the producing feature, through `baseFeatureId`).
- Background answers (mesh, features, the tree) follow 10.3's stale-answer rule across lens switches and focus changes.

**Done when:**
- The PR has a table of every `FeatureTreePanel` input: where it went, or why it was dropped. Reordering features by drag:
  if a reorder exists anywhere, it is listed there.
- `part_screen_test` gets a "Build tree" group: a part opened alone shows the folders and features; a tap selects and
  highlights and opens no panel; Edit from the bar opens the panel at the rollback point; double-tap edits; Hide on a feature
  and on a body; a default plane's tap opens the plane sheet; Extrude's sketch picker and Mirror's source picker through the
  tree; multi-select delete; lens switching keeps the open rows and selection; inside an assembly the Part lens shows the
  whole tree with the focused part live; a late features answer after a focus change is dropped.
- `feature_tree_panel_test.dart` and `feature_tree_reference_planes_test.dart` cases moved to the new tests or retired with a
  reason; `tree_context_menu_test.dart` and `tree_multi_select_controller_test.dart` still pass (they import the old panel).
- `tools/gui_harness/` screenshots on desktop and at phone size. `flutter analyze` clean, whole `flutter test` passes.

**Don't touch:** the sketcher's tree (P3), the contract, B3 to B5 work (focus dimming, the strip, the phone sheet).

#### P3. The sketcher's tree, and retiring the old panel (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** P2.

**Build:**
- `_buildSketchTreePanel` (`part_screen.dart`; the sketcher gets it through `TreeConvertPickScope`) draws `AssemblyTreeView`
  in its read-mostly lock (`lockedReason`), with convert pick (`TreeConvertPick`: earlier sketches pickable, later ones
  locked with the reason, the picked ones ticked) and its visibility toggles (`onToggleVisibility`).
- Delete `feature_tree_panel.dart`. Move what other files still import to `client/lib/viewport3d/feature_tree_helpers.dart`:
  `featureDisplayName` (imported by `assembly_tree_model.dart`), the feature icon map, `TreeConvertPick` and
  `TreeConvertPickScope` (imported by `sketch/sketch_screen.dart`), and whatever `part_screen.dart` and the tests still use.
  Today's importers: `assembly_tree_model.dart`, `part_screen.dart`, `sketch/sketch_screen.dart`; tests
  `feature_tree_panel_test`, `feature_tree_reference_planes_test`, `part_screen_test`, `sketch_convert_picks_test`,
  `tree_context_menu_test`, `tree_multi_select_controller_test`.
- `edit_alone_row.dart` stays: `AssemblyTreeView` still uses it until B3.

**Done when:** tests for the sketcher's tree (rows locked with the reason, convert pick ticks an earlier sketch and refuses a
later one, visibility toggles) replace what `sketch_screen_feature_tree_test.dart` and `sketch_convert_picks_test.dart`
cover for the old panel; no file imports `feature_tree_panel.dart`; screenshots of the sketcher's tree; `flutter analyze`
clean, whole `flutter test` passes.

**Don't touch:** the contract, VR, B3 to B5 work.

#### B3. Flutter: Focus and Edit Alone context (#5) (DIDSA-CAD `client/`)

**Suggested model:** strongest. **Size:** M. **Depends on:** P3.

After P2, Edit Alone on a part lands in the Part lens, which is the same tree, so the strip and the re-rooting below hold in
both lenses (a part's Edit Alone: the part at the root, live). B3 deletes `edit_alone_row.dart` (P3 left
`AssemblyTreeView` its only user).

**Build** (section 4; desktop and side-panel layouts; phone portrait gets its form in B5):
- **Make Focus keeps the whole tree** from the root (it swaps the tree to the focused Part today): rows outside the focused
  branch dimmed (as the viewport fades them), a rail in the assembly-lens colour beside the focused branch, the focused row
  revealed. Tapping a dimmed row selects it and offers "Focus here" (pops or pushes `AssemblyFocusStack` to that path).
- **Breadcrumb strip** above the tree: every level of `AssemblyFocusStack`'s label path; a crumb pops to that depth. It
  replaces the one-level "back" label; the root crumb is the root row (rule 5: not drawn twice).
- **Edit Alone re-roots the tree on the target**: one strip "Editing <name> [Done]", a read-only line "in Rover > Mast"
  (each crumb leaves Edit Alone at that level) and "used N x" when the target's Part is placed more than once. It replaces
  `EditAloneRow` and the separate root row, in the Assembly and the Part lens. Not stored (spec 12).
- Focus changes while a tree or status answer is in flight: the late answer is dropped or applied to the right root.

**Done when:** `part_screen_test` covers: Focus on a nested row keeps the root's rows, dims the outside, rails the branch;
a crumb pops two levels; "Focus here" from a dimmed row; Edit Alone shows only the target's subtree with "in ..." and
"used 2 x"; a crumb in the Edit Alone line leaves Edit Alone at that level; Edit Alone on a part shows the strip in the Part lens; a late answer from before a focus change is
dropped. Desktop screenshots of Focus and Edit Alone from `tools/gui_harness/`. Analyze and the whole suite pass.

**Don't touch:** the contract, the phone portrait layout (B4, B5), VR.

#### B4. Flutter: phone portrait sheet (#9) (DIDSA-CAD `client/`)

**Suggested model:** strongest. **Size:** M. **Depends on:** B3.

**Build** (sections 5 and 8.2; phone portrait only, landscape and tablets keep the side panel):
- The tree as a bottom sheet with three heights: **peek** (the header and the selected row with its bar), **half**, **full**;
  the root row becomes the sheet title. Rows 48 dp, no buttons. It drops to peek when a tool panel opens and comes back after.
- **One selection surface per layout.** Today a selected top-level row on a phone shows both the old
  `AssemblyComponentSelectionDrawer` and the new selection bar. In portrait the sheet's peek with its bar is the only one:
  the drawer does not open, for tree selections or viewport picks. Every drawer action must land in the bar or More
  (Hide, Isolate, Focus, Zoom, Alone; More: Fix / Float, Move / Rotate, Colour, Rename, Mate, Pattern, Delete; feature rows:
  Edit, Roll back, Hide). The PR lists each drawer action and where it went. In landscape / tablet the drawer stays and
  gains what only the bar had (Zoom, Alone), and the tree there shows no bar.
- The filter field (B2) sits in the sheet header; opening it goes to full.
- The sheet is the one tree, so it holds the Part lens's tree too (P2): feature, body and plane rows get their bars in the
  peek like any row.

**Done when:** widget tests: the three heights and the drag between them; a viewport pick shows the peek, not the drawer; a
tool panel drops it to peek; every listed drawer action reachable from the bar or More; landscape shows the drawer and no
bar. Screenshots at a phone portrait size (gui_harness window sized, e.g., 390 x 844) of peek, half, full. Analyze and suite.

**Don't touch:** the contract, deep-tree behaviour and Focus in portrait (B5), the desktop tree.

#### B5. Flutter: phone deep trees and Focus in portrait (#9, #5) (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** S-M. **Depends on:** B4.

**Build:** in the portrait sheet: ancestors pin to the top while scrolling (like contact-list headers) and tapping one
collapses back to it; indent capped at 4 levels (12 dp each), deeper rows stop moving right (the pinned chain shows where
you are); under Focus, rows outside the focused branch are not shown: they reduce to the pinned ancestor chain (8.3).

**Done when:** widget tests: a row 7 deep has the indent of depth 4; scrolling a long branch keeps its ancestors pinned and
a tap on one collapses to it; under Focus the outside rows are absent and the chain is shown; `reveal` still scrolls to
the right row with pinned headers in the way. Screenshots of a 7-deep tree. Analyze and suite.

**Don't touch:** the contract, the desktop / side-panel tree.

#### B6. VR: build only the rows on screen (DIDSA-VR)

**Suggested model:** mid-tier. **Size:** S-M. **Depends on:** VR #97 merged.

**Why:** the window builds every row of an open level (about 0.4 s for 2,000 rows on a CPU renderer), a frame hitch in a
headset; B7 makes big lists more frequent (a restored open set, a filter listing many matches).

**Build:** in `scripts/assembly_tree_window.gd`, a fixed row height and a pool of row controls reused as the list scrolls
(only the visible rows plus a margin exist); selection, the pulse, reveal (scroll to the row), the bottom bar and refresh in
place behave as before. Measure before and after: building and scrolling 2,000 rows, headless and on Mesa.

**Done when:** a new headless test shows a 2,000-row open level creates no more than the pool's controls and that reveal
of a row 4 deep scrolls it into view; the render check's eight scenarios still pass; the timing before / after is in the PR.
`tests/ci.sh` clean; tests registered.

**Don't touch:** the model's rules, rooms, the design table's PARTS tab, DIDSA-CAD.

#### B7. VR: remembered state, expand to selection, search (#10, #8) (DIDSA-VR)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** B1, B6.

**Build:** copy vectors v2 into `tests/fixtures/assembly_tree_vectors.json` (source commit in `tests/fixtures/README.md`);
`occurrence_tree_model.gd` gets `filtered_rows` (spec 11) and `restore_open_keys` (spec 12). The window header gets a search
button that opens the popup keyboard (`main.open_keyboard_for`), the query shown under the title with a clear button;
"Collapse" and "To selection" buttons; open keys stored per document in user settings (`app_settings.gd`, its own section),
restored when the tree first arrives, with the stale-answer rule (`_refresh_token` / `_mutation_seq` are the precedent).

**Done when:** `tests/occurrence_tree_model.gd` passes every v2 `rows`, `reveal`, `filter` and `restore` case and skips the
`live_part` kinds by name (10.2); `tests/occurrence_tree_actions.gd` adds a filter,
clearing it, collapse, to selection, and a restore after reopening (with a late answer for the old document dropped);
`tests/e2e_assembly_tree.gd` restores open rows across a reopen against a live backend; render-check screenshots of a
filtered tree. `tests/ci.sh` clean; tests registered.

**Don't touch:** the contract, rooms, DIDSA-CAD.

#### B8. VR: room context in the world tree; row-hint order (#5) (DIDSA-VR)

**Suggested model:** mid-tier. **Size:** S. **Depends on:** B7.

**Build:**
- While a room is open, the world tree dims every row outside it: rows that are a placement of the room's Part (rooms are per
  Part, `room_manager.is_open_for`) and the rows below them stay full, the rest dimmed; the room's rows get the rail. The
  bottom bar for a room row keeps "Placed N times" from the console.
- **Row-hint order** (the owner's question from A5.1). Proposed: a problem state's word (`missing`, `cycle`, `broken`,
  `over`, `near`) stays first; otherwise `suppressed` comes before the state word (a suppressed part is not solved, so its
  state means little), and the rigid-set note before `under n` / `full` / `fixed`; `hidden` last. The bottom bar keeps the
  full reasons. *Confirmed by the owner, 21 Nov.*

**Done when:** headless tests for the dimming (two placements of the room's Part both full; a sibling dimmed; closing the room
undims) and the hint order on a narrow row; render-check screenshots. `tests/ci.sh` clean; tests registered.

**Don't touch:** the contract, the room's own tree (Phase C, T2), DIDSA-CAD.

**Left for later:** the room's docked tree and its context strip (Phase C with T2); `:mates` (Phase C, when mates are rows);
storing Edit Alone's open rows.

### 10.7 Progress

| Chunk | Status | PR | Model used | Notes |
|---|---|---|---|---|
| B1 contract additions | merged 21 Nov | #397 | mid-tier | Two send-backs. The `#` occurrence-id guard the manager asked for was removed (it broke Undo for a hand-edited id); spec 8 says such ids give undefined results. Planes-folder keys always `K#plane:feature:<id>`. 102 cases, the 36 v1 cases unchanged. |
| B2 Flutter #10 + #8 | merged 21 Nov | #398 | strongest | Four rounds (the per-document key). Left for B2.1: rows opened before the first answer on a never-stored document are not stored; a rename during the first load can store rows not shown. Owner device check pending. |
| P1 live part (model, view) | merged 21 Nov | #400 | strongest | Fix round merged before the manager's check; a post-merge review found model issues (auto-open key, restore, stale live selection, folders closed on clear): fixed in P2's round. |
| P2 Part lens on the one tree | merged 24 Nov | #401 | strongest | Three rounds. Round 1 fixed the send-back (live folders, previous Part's features, surface picks, ticks, superseded refresh, P1's model items) but brought in three regressions (a failed mesh hid the features, a moved live row kept its selection, a superseded call swallowed the newer error); round 2 fixed them. Round 2's review found only rarer cases: carried into P3 (10.8). "Roll back to here" left out until the rollback bar (#17, Phase D): owner, 24 Nov. |
| P3 sketcher's tree, old panel gone | merged 24 Nov | #404 | strongest | Two rounds (squash-merged). Manager send-back: the sketcher's fallback tree took another root's features; a mesh error that was not an `ApiException` escaped the banner. The fix brought one unreadable-answer rule to both API clients (`decodeOrUnreadable`). Owner, 24 Nov: a mate-drag commit whose 200 answer cannot be read is not retried (option A). Leftovers carried into B3 (10.8). |
| B3 Flutter #5 | merged 25 Nov | #406 | mid-tier (brief said strongest) | Two rounds. Manager send-back: with a deeper focus, a tree built from the lists (or truncated, or without the focus node) lost the focused level and its selection; the focused Part's list under the root; "used N ×" counted from a one-level tree; `<n>` lost while focused; Show outside the focus did nothing. A fallback tree rooted at the focused Part (as before B3) covers those cases. P3's four carried items done. Nits carried into B4 (10.8). |
| B4 Flutter phone sheet | merged 25 Nov | #408 | strongest | Owner-run (section 11). Self-review: `/code-review high` on the PR (7 important: a pick's peek overwrote the person's height and left an empty sheet; landscape lost the bar for nested and live rows; Pattern's source pick at peek; the filter under a held sheet; picks during a reload; the bottom inset), then `medium` on the fix commit (6 important: an open filter under a held sheet, the drag with an inset, the pick's peek across a tool and a turn, two surfaces for a Part-lens pick in landscape, a focus-level id during a reload). All fixed with a test each. P2's drawer behind the bar: fixed. B3's and P3's carried items done. Nits carried into B5 (10.8). |
| B5 Flutter phone deep trees | merged 25 Nov | #409 | mid-tier | Owner-run (section 11). Self-review: `/code-review high` on the PR (3 important: a drag on the pinned chain did not scroll the list; the chain kept a stale offset after a layout clamped it; under Focus a filter's matches outside it were dropped), then `medium` on the fix commit (2 important: the drag handler covered the whole list, a post-frame `setState` on every scroll). All fixed with a test each. B4's items 1-4 done (item 4 in part: see 10.8). Nits carried (10.8). |
| B6 VR row build | merged 21 Nov | VR #99 | mid-tier | Two send-backs (PARTS-tab scroll box, folder bubble, press guard). 2,002 rows, Mesa 943+337 ms -> 67+112 ms; PARTS tab scroll ~12 ms/frame slower (Table / Bring rebuilt per bind). Owner headset check pending. |
| B7 VR #10 + #8 | merged 22 Nov | VR #100 | mid-tier | Fix round merged before the manager's check; post-merge review found five issues: follow-up B7.1. |
| B7.1 VR follow-up | merged 24 Nov | VR #101 | mid-tier | Three rounds (squash-merged: two commit trailers named a model). Round 2's review found rarer orders of the same status-hint race and an older observer bug: carried into B8 (10.8). |
| B8 VR room context, hints | merged 24 Nov | VR #102 | mid-tier | Two rounds (squash-merged). Manager send-back: a level read in flight across a same-document re-read landed on the rebuilt row; a failed placement count read as 0 ("Not placed"). The count is now -1 when unknown, kept per row and re-read only after a change. Leftovers carried into the next VR chunk (10.8). |
| B8.1 VR follow-up | merged 25 Nov | VR #104 | mid-tier | Owner-run (section 11). B8's items 1-7 done (a test each where a bug). Item 6 decided: an unreadable count is asked again once per tree answer. New: a fainter rail (40 %) on the way to a room, and the root counts as the way (10.6 said dimmed: owner to confirm). Self-review high (1 important: no retry in the fallback) then medium (one finding acted on). |
| B2.1 Flutter follow-up | folded into C0 | | | B2's two leftovers plus whatever the owner's B2 device check finds: now Phase C's C0 (12.6) |

### 10.8 Hand-off (25 Nov): Phase B complete

From B4 on there is no standing manager session (section 11, "Owner-run chunks"). Each worker reviews its own PR, updates
its 10.7 row and this section's lists in its PR, and the owner checks CI and merges.

**In flight:** nothing. Every Phase B chunk is merged (B5 #409, B8.1 VR #104 on 25 Nov). What is left is the owner's
device checks below; what they find, B2's leftovers and the nits below go to Phase C's C0 (12.6), which replaces B2.1.

**Next:** Phase C (section 12). Nits carried from B5's reviews (now in C0):
  1. The sheet's strips and banners get what is left after a hard-coded 48 dp header and 100 dp for the bar (`_sheetFrame` / body); the phone filter header or the multi-select header can differ, and an overfull set of strips is clipped (Done, Focus here can be cut off at half on a small phone). Measure instead.
  2. `_peekPixels` does not count the Focus here bar that peek now shows for a selected row outside the focus: the drag's peek snap is one row short then.
  3. With more ancestors than `maxPinned` the deepest are kept and drawn at shallower slots than they were tested for, so a kept ancestor's own row can show twice (and `_flushScroll` assumes slot `min(level, maxPinned)`).
  4. `_appliedFocusPath` is read when the load lands, not captured before the awaits; two placements of one Part focused in turn during a load can pair a tree with the other's path.
  5. A pinned row has the same inner keys (`tree-chevron:`, ...) and semantics as the list row it repeats: two rows announced.
  6. `_dropOutside` is off while filtering; clearing the filter drops them again without resetting the cached pin index (it is keyed on list identity only), and a selected match outside the focus then relies on the `selectedRow` fallback.
  7. B4 item 4 is done for the helpers (`_focusRelPath`, `_treeNamesByFullPath`, `_ownerPartIdOf`, Hide's owner); Fix, Rename, Delete and Isolate still read `_focusStack.current` as the owner and `_TreeTarget`'s fallback does too, in the window while a root change is loading.
  8. The pinned chain has no push-out animation (a row leaves when its branch has nothing left under the chain) and a flick from the chain does not fling.
  9. For the owner's device check (not bugs): a tap on a pinned ancestor on the way to the focus only selects it (closing it would hide the focus); the chain takes at most half the list; B4's open questions of the Start button, the close at peek, the peek under a tool panel and the sketcher's floating tree stay open.

**VR leftovers** from B8.1's reviews, for whichever VR chunk next touches the tree:
  1. The per-level fallback shows no way to a room below a closed row whose children are not fetched (it cannot tell a
     leaf from an assembly).
  2. `apply_theme` re-binds every pooled row (cosmetic).
  3. `session_observer._queue_doc` compares against `loaded_rev` before a model change resets it (low risk: events are
     held until the model is shown).
  4. For the owner: B8.1 shows the root row as the way to a room (not dimmed) when a room's Part is anywhere below it;
     10.6 said the root is dimmed. Kept (owner, 25 Nov: 12.8, answer 10); headset use may settle a preference.

**Owner decisions:** row-hint order as proposed (21 Nov); "Roll back to here" waits for the rollback bar (#17, Phase D;
24 Nov); a mate-drag commit whose 200 answer cannot be read is not retried (option A, 24 Nov).

**Now in the checklist (3 Dec):** what is still owed here is gathered, with ids, in <https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ> (14.8). The list is kept as the record.

**Owner device checks:** all once Phase B is complete, not after each chunk. Owed so far:
B2 (phone and desktop: remembered rows, Save As, Expand to selection, filter tokens, phone header); P2 (a part opened
alone; a part focused in an assembly in the Part lens; lens switching with folders open and a row selected); P3 (desktop
and phone: the sketcher's tree beside a sketch, a convert pick from it, locked rows, the banner when the server's answer
cannot be read); B3 (desktop, and a tablet or a phone in landscape: Make Focus on a nested part with dim, rail, crumbs and
Focus here on a dimmed row; Edit Alone on a twice-placed sub-assembly and on a nested part with "in ...", "used 2 ×",
crumbs and Done); B5 (phone portrait: a tree 6 or more levels deep opened to its bottom, scrolling a long branch with the chain pinned above it, a tap on a pinned ancestor, a drag that starts on the chain, Tree > Expand to selection and a 3D pick of a deep part with the chain in the way, Make Focus on a nested part and then the rows outside it gone, the focused branch and the chain to it; indent stopping at the fifth level); B4 (phone portrait: the sheet's peek, half and full and the drag and fling between them; a 3D pick
opening a closed sheet at peek and closing it again when the selection is cleared; the bar and More for a component and
for a feature, body and plane in the Part lens; a tool panel dropping the sheet to peek and its return; the filter opening
it to full; Edit Alone's pill at peek; the bar above the home indicator; and in landscape the drawer with Zoom, the bar
only for nested components and rows tapped in the tree); B6 (headset: fast scroll, deep reveal, Fix / Float hints, PARTS tab Table and back); B7 and B7.1
(headset: Find kept after adding a component and after Save As, To selection, Collapse, remembered rows after reopening,
the "unavailable" hint); B8 (headset: rows outside an open room dimmed and the rail on the inside rows, the bar's "Placed
N times" against a real backend, the hint order on the row width); B8.1 (headset: a room on a Part placed inside a
sub-assembly: the sub-assembly and the root full with a faint rail, the placements with the full rail, the rest dimmed;
the faint rail kept when the sub-assembly is collapsed; a theme change with a room open moves the rails to the new
accent; "Placed N times" on a room row). Each worker adds its chunk's check from 10.1 here.

## 11. Running a phase: cost and process (Phases B, C and D)

Every phase from B on is run by a manager session and worker sessions, as section 9 describes. These rules were added on
24 Nov 2026, after Phase B's first chunks proved expensive in tokens. Each phase's managers follow them, and each phase's
briefs refer to them rather than repeating them.

**Manager sessions**
- **Hand over before the context grows.** When a manager session gets long, it writes a hand-off into its phase's
  section (what is in flight, what the owner owes, the next step), brings it to `main`, and the owner starts a fresh
  manager with a short prompt pointing at it. A long context is re-read on every turn; that was most of the cost.
- **Read little.** A manager reads its phase's section and the repo's `CLAUDE.md` up front, and other files only when a
  check or a brief needs them.
- **A mid-tier model is enough for a manager** once the briefs are written; use the strongest model for writing a phase's
  briefs and for its riskiest chunks.

**Reviews**
- **Workers review themselves first.** Every worker prompt says: "Run /code-review on your PR and fix what it finds
  before you reply." The manager's review is then a check, not the first look.
- **One manager review per round, sized to the round:** `/code-review` at `high` on a chunk's first PR; at `medium` on a
  fix round, limited to that round's own commits and to important findings. Always name the repo and a worktree path (a
  run started outside a repo reviewed the wrong one).
- **The manager's own checks are cheap; keep doing them:** CI, the diff stays in its chunk, generated files regenerate
  and match across repos, and a spot check of the biggest finding before passing it on.

**Rounds**
- **Send back only important findings.** Nits go into the next chunk in the same area, or a follow-up chunk
  (`<chunk>.1`).
- **Stop a send-back spiral.** When a round's important findings are rarer edge cases than the last round's, merge, and
  let the owner's device check and a follow-up decide what is left (B2 took four rounds on one document key).
- **The owner merges only on the manager's "merge", fix rounds included.** Merging an unchecked round cost a follow-up
  every time it happened (A4, P1, B7).

**Workers**
- **Mid-tier for narrow chunks**, the strongest only where a chunk is large or risky (most of `part_screen.dart`, a
  contract).
- **Every worker prompt carries these lines:** "Start from main"; "Follow section N of
  docs/assembly-tree-overhaul-scope.md; reply with the report and open the PR"; "You may commit and push to your session's
  branch and open the PR" (B1's session was blocked without it); "Run /code-review on your PR and fix what it finds
  before you reply". (A rule against model names in commits and docs was dropped on 25 Nov: the owner does not mind
  them. The cloud sessions' own instructions may still keep them out; neither a prompt line nor a check is needed.)
- **Keep prompts short:** the brief lives in the doc, and the prompt adds only what was learned since.

**Owner-run chunks** (from 25 Nov, B4 on). The manager's reviews kept finding important bugs the workers' own reviews
missed (P3 2, B8 2, B3 5), because workers reviewed at medium and only their last commit. A standing manager was the cost,
not the review, so the review moves to the worker and the manager goes:
1. The worker writes the chunk, then runs `/code-review high` on the whole PR (`origin/main...HEAD`), fixes the important
   findings, runs `/code-review medium` on its fix commits, fixes those, and updates its 10.7 row and the 10.8 lists
   (leftover nits, the device check) in the same PR. Nits go to 10.8, not another round.
2. The owner checks that CI ran and passed on the PR's head commit (a run that never started is not green), then
   merges.
3. A manager session is opened only to write a phase's briefs, for a contract or other risky chunk, or when a chunk's
   rounds stop converging; it hands off and closes.

## 12. Phase C: implementation briefs

Phase C is #7 (a Mates folder per assembly level, and the selection's mates), #13 (edit a feature in context), #12 (hover
linking), #14 (flyout tree), #15 (optional columns) and VR T2 (DIDSA-VR `docs/feature-tree-review-2026-11-11.md` R1, R4's
BUILD-tab move and R6: one tree component with scopes, the PARTS tab on it, the room's docked tree with its context strip and
"used N x"), with VR's BUILD tab adopting spec section 13. It also takes Phase B's leftovers (10.8). Written 25 Nov 2026.

It runs **owner-run** (section 11, "Owner-run chunks"): no standing manager. Each worker builds its chunk, reviews its own PR
and records its row and leftovers; the owner checks CI and merges. A manager session is opened only for C1 (a contract) or
when a chunk's rounds stop converging. This section is the source of truth for Phase C; where it says "as 9.x" or "as 10.x",
that subsection applies with `A` or `B` read as `C`.

Chunks: **C0-C5 are Flutter / contract** (DIDSA-CAD), **C6-C9 are VR** (DIDSA-VR). Section 7's VR parts of #7 and #12 are
in VR T3 (Phase D) (owner, 25 Nov: 12.8, answer 8).

### 12.1 Order and gates

```
C1 contract + Flutter model (spec 14, vectors v3; no part_screen.dart) ──────────────┐
C0 Flutter Phase B follow-up ─┐                                                      v
C3 Flutter #13 ───────────────┴─ (one after the other, either first) ──> C2 Flutter #7 ──> C4 Flutter #12 + #15 ──> C5 Flutter #14 ──> C10
C6 VR one tree component, PARTS tab ──> C7 VR room tree ──> C8 VR BUILD tab on spec 13 ──> C9 VR parts open to features
```

- A chunk starts only after the chunks it depends on are **merged to `main`**, and starts from `main`.
- **Flutter chunks that touch `part_screen.dart` run one at a time:** C0 and C3 in either order (whichever can start), then
  C2, C4, C5, C10. C1 touches only the contract, the reference, `assembly_tree_model.dart` and its test (it keeps the model's
  existing API, see its brief), so it runs alongside C0 or C3. The VR chain runs alongside all of
  them, one VR chunk at a time (they all touch `assembly_tree_window.gd` or what C6 splits it into).
- **C0 waits for the owner's Phase B device checks** (10.8), since it takes what they find. If they are not done when Phase C
  starts, run C3 first and C0 after it.
- **First to start:** C1, C6, and C3 (or C0 if the Phase B checks are done).
- **Owner device checks** after Phase C is complete, not after each chunk (as 10.8 settled): each worker adds its chunk's
  check to 12.8. C1 has none.

### 12.2 Contract additions (C1; fixed once C1 merges)

C1 adds spec **section 14** and vectors **version 3**, so both clients draw a Mates (and Patterns) folder under every
assembly level the same way, with mate rows that can be filtered. After C1 merges, changes go through a manager session, as
9.2 says. **The endpoint does not change** (owner, 25 Nov: 12.8, answer 1).

**Spec section 14, a folder per assembly level (#7).**

- **Where:** under an **open assembly occurrence row** (kind `assembly`), after its children and before its features: the
  **Mates** folder when that node's `mates.count > 0`, then **Patterns** when `patterns.count > 0` (answer 2), at depth + 1.
  The root's folders (section 7 item 5) are the same rule at depth 1. Group rows and part rows have none. Folders are
  collapsed by default. Under a **live** assembly row (section 13): its children, then its Mates and Patterns folders, then
  the live part's folders and features (section 13's "after anything section 7 lists under it" with these folders added).
- **Keys:** the owning row's key and `#mates` / `#patterns` (section 8 already says so: `mast/arm#mates`; the root's stay
  `#mates`, `#patterns`). Folder keys can be open keys (section 12 restore keeps them when the folder still shows).
- **Bubble:** the folder carries its level's mates: `error` = `mates.broken`, `warning` = `mates.near` (as the root's folder
  today), from the tree answer, so it shows before the items are fetched. An **open** assembly row then shows no bubble of
  its own while its Mates folder is listed (rule 5: not twice; section 6's "open occurrence row" line changes; answer 3);
  when the folder is not listed (a filter is on and nothing in it matches) the open row keeps its level's bubble, so a broken
  mate never vanishes. A collapsed row keeps its rolled-up `problems` bubble. The folder's numbers and its items can differ,
  and the spec says so: the numbers leave out mates touching a suppressed occurrence and do not count `held`; the items show
  each mate as it is.
- **Item rows** (kind `mate` / `pattern`, new in the spec; Flutter has them as client-only rows since A4): the client fetches
  a level's items when its folder first opens (`GET /parts/{owner part}/mates`, `/component-patterns`, the owner being the
  node's `resolved_part_id`) and passes them in, as features are passed. Input per folder key: `[{id, label, status,
  suppressed, held, lost}]` (`status` `ok` / `near` / `broken` from the listing; `held`; `lost` = `lost_references` not
  empty; patterns: `id`, `label`, `suppressed`). Keys: the folder key, `#item:` and the id (`mast/arm#mates#item:m3`, what
  Flutter writes today at the root). Item keys are never open keys.
- **Item label:** the mate naming rule, written from Flutter's `mateDisplayName` (`client/lib/viewport3d/assembly_tree_helpers.dart`:
  "Coincident 2", "Width 1", "Symmetric 1", counted per type within the level) and VR's mate names where they agree; the
  reference implements it and the vectors carry a `mate_names` case kind (input: one level's `/mates` entries; expected: the
  labels). Patterns keep `componentPatternDisplayName`'s rule, written into the spec the same way.
- **Item state slot**, one value: `lost` (red) > `held` (amber) > `broken` (red) > `near` (amber) > `suppressed` (dimmed) >
  `none`. (A lost mate is also `broken` in the listing; its state is `lost`. A held mate reads amber even when its listing says
  `broken`, as Flutter's tree draws it: owner, 25 Nov, C1's manager review, answer (a); this replaced C1's first order,
  lost > broken > near > held.) Item rows carry no bubble and cannot open.
- **Filter (section 11):** `:mates` (any mate item row) becomes a known token; `:errors` matches red items, `:warnings` amber,
  `:suppressed` suppressed items. Items match by label. Only fetched items can match (as features). A match inside a folder
  lists the folder (open) and its ancestors, as a group is listed. Folders never match themselves. Folders were not listed
  while a filter is on (B1); with this section they are listed exactly when an item in them matches.
- **Unfetched folder:** an open folder whose items are not fetched lists nothing under it (a client may show progress).

**Vectors, version 3.** New kinds `level_folders` (section 7's inputs plus `items`, folder key -> item list; expected: rows),
`level_folders_filter`, `level_folders_restore` and `mate_names`. Existing `rows`, `filter` and `restore` cases whose open
rows include an assembly with mates or patterns **change** (they now list that level's folder, and the open row loses its
bubble): C1 lists in its PR every existing case whose expectation changed, and why. All generated by
`tools/assembly_tree_vectors/`, never by hand. The Flutter model passes v3 in C1 itself (below), so `main` stays green. VR keeps
its v2 copy (C8 needs only the v2 `live_part` kinds) until the chunk that brings #7 to VR copies v3.

### 12.3 Every worker

As 9.3 and 10.3 (stale answers dropped with a test, the contract's behaviour kept, screenshots where a render is possible,
the repo's rules), plus:

- **PR title** `Tree C<n>: <summary>`; body as 12.4.
- **Owner-run:** the steps in 12.5 are part of the chunk, not optional.
- **Records:** DIDSA-CAD chunks update their 12.7 row and the 12.8 lists in the same PR. VR chunks cannot edit this file:
  they put their 12.7 row and their 12.8 text in the report, and the next DIDSA-CAD chunk to open a PR copies them in (or the
  owner does, in a small docs PR).
- **Leftovers:** a chunk that takes items from 10.8 or 12.8 marks each one done (with its test) or carried, by number.

**The worker prompt** (the owner fills in `<repo>` and `<chunk>`):

```
Start from main in <repo>. Follow section 12.6 <chunk> of docs/assembly-tree-overhaul-scope.md (on main in DIDSA-UK/DIDSA-CAD);
reply with the report (12.4) and open the PR. You may commit and push to your session's branch and open the PR. Process
(section 11, owner-run): when written, run /code-review high on the whole PR (origin/main...HEAD, naming the repo and its
worktree path) and fix the important findings; then /code-review medium on your fix commits and fix those; nits go to 12.8.
Update your 12.7 row and the 12.8 lists in the same PR (VR chunks put that text in their report instead). Say what you could
not verify.
```

`<repo>` is `DIDSA-UK/DIDSA-CAD` for C0-C5 and `DIDSA-UK/DIDSA-VR` for C6-C9. This is section 11's prompt with the review
steps made explicit; the file's path and repo are in the prompt because a VR session does not have this file in its own
repo.

### 12.4 Report format

As 10.4 with `Chunk: C<n>`, plus two lines before "Not verified":

```
Review: high -> <n> important (<what>, fixed, a test each); medium on the fix commits -> <n> (fixed); nits -> 12.8
Records: 12.7 row and 12.8 text updated in this PR (VR: the row and the text, here)
```

### 12.5 The owner-run steps (section 11)

1. **Worker:** builds the chunk; runs `/code-review high` on the whole PR (`origin/main...HEAD`, naming the repo and its
   worktree path); fixes every important finding with a test where it is a bug; runs `/code-review medium` on its fix commits
   only and fixes those; puts nits in 12.8, not another round; updates 12.7 and 12.8 (VR: in the report); replies with 12.4.
2. **Owner:** checks that CI **ran and passed on the PR's head commit** (a run that never started is not green), then merges.
   For C1, also wait for the manager's review (step 3) and any fix round it asks for.
   Device checks wait for the end of the phase (12.1).
3. **Manager session** (mid-tier is enough; the strongest for C1): opened only for **C1** (a high review of the contract
   before merge: spec wording a client author can follow, the reference and the regenerated vectors, the list of changed
   cases), or when a chunk's rounds stop converging (section 11, "Stop a send-back spiral"). It posts its findings on the PR
   (the worker fixes the important ones in the same PR), puts nits in 12.8, says "merge", and closes.

### 12.6 The briefs

#### C0. Flutter: Phase B follow-up (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** S-M. **Depends on:** the owner's Phase B device checks (12.1). Replaces B2.1 (10.7).

**Build:**
- 10.8's B5 sheet nits 1-8: measure the sheet's header and bar instead of the hard-coded 48 dp / 100 dp (1); count the Focus
  here bar in `_peekPixels` (2); keep pinned ancestors at their tested slots when there are more than `maxPinned` (3); capture
  `_appliedFocusPath` before the awaits (4); one semantics node per pinned row (5); reset the pin index cache when clearing the
  filter brings `_dropOutside` back (6); Fix, Rename, Delete, Isolate and `_TreeTarget`'s fallback take their owner Part from
  the loaded tree, not `_focusStack.current`, while a root change is loading (7); the chain's push-out and fling (8, optional:
  say if left).
- B2's two leftovers (10.7): rows opened before the first answer on a never-stored document are stored; a rename during the
  first load does not store rows that are not shown.
- What the owner's Phase B device checks found (the owner lists it in the prompt or in 12.8 before starting).

**Done when:** a test per bug (1-7, the two B2 items, each device-check bug); screenshots at 390 x 844 for 1-3;
`flutter analyze` clean, whole `flutter test` passes.

**Don't touch:** the contract, `assembly_tree_model.dart` (C1 owns it), Phase C features.

**Left for later:** 10.8 item 9 stays with the owner's device check.

#### C1. Contract: a folder per assembly level, mate rows, `:mates` (DIDSA-CAD)

**Suggested model:** strongest. **Size:** M. **Depends on:** nothing (Phase B merged; answers 1-3 given, 12.8).

**Build:**
- Spec section 14 as 12.2 sets it, plus the additions it needs in sections 6 (the open-row bubble), 7 (the folders' place
  and the `mate` / `pattern` kinds), 8 (item keys), 11 (`:mates`, folders listed with a match), 12 (folder keys of any
  level) and 13 (the order under a live assembly row). Worded for a client author who never reads the backend.
- `tools/assembly_tree_vectors/reference.py`, `test_reference.py`, `generate.py` writing `version: 3`; `vectors.json`
  regenerated. Cases at least: a folder under an open sub-assembly placed twice (two folder keys); a level with mates and
  no patterns; an open row's bubble moved to its folder; an unfetched open folder; every item state and two on one item;
  `:mates`; `:errors` matching a broken mate three levels down inside a collapsed branch (folder and ancestors listed open);
  restore with a nested folder key, an item key, and a folder whose level lost its mates; a filter that lists an open
  assembly row but not its folder (the row keeps its bubble); a live assembly row with mates (`live_part`); `mate_names` with
  Width and Symmetric mates.
- `client/lib/assembly/assembly_tree_model.dart` passes v3: per-level folders, items with the spec's state, `:mates` known;
  `client/test/assembly_tree_model_test.dart` runs the new kinds. **The model's existing API stays** (`setFolderItems` and
  the host-named `AssemblyFolderItem` with `note` / `tone`, which `part_screen.dart`, `assembly_tree_helpers.dart`,
  `assembly_tree_view.dart` and their tests use): add the spec's item input beside it, so no other file changes. C2 moves
  the callers over and removes the old form. If that cannot be done, C1 stops and says so: it then runs in the
  `part_screen.dart` chain, not alongside it.

**Done when:** `test_reference.py` passes and fails when `vectors.json` differs from the generator; the PR lists every
existing case whose expectation changed and why; `flutter test test/assembly_tree_model_test.dart` passes every v3 case;
`flutter analyze` clean, whole `flutter test` passes; the vectors workflow is green; the manager's review (12.5 step 3) is on
the PR and its important findings are fixed.

**Don't touch:** the endpoint and spec section 1 (answer 1), `part_screen.dart`, `assembly_tree_view.dart`, `assembly_tree_helpers.dart` and their tests, DIDSA-VR.

**Left for later:** VR's copy of v3 (with #7 in VR, Phase D: answer 8).

#### C2. Flutter: mates per assembly level and the selection's mates (#7) (DIDSA-CAD `client/`)

**Suggested model:** strongest (`part_screen.dart`). **Size:** M. **Depends on:** C1; C0 and C3 (one Flutter chunk at a time).

**Build:**
- **Per-level folders:** when a level's Mates or Patterns folder opens, fetch `listMates(owner)` /
  `/component-patterns` for that node's `resolved_part_id`, once per Part per tree answer (a Part placed twice shares one fetch);
  name and state them by the spec (moving `part_screen.dart` and the view off C1's kept `AssemblyFolderItem` form, then
  removing it); drop stale answers (a newer tree, a document change, a mate edit). The focused level's
  `_mates` / `_componentPatterns` (`part_screen.dart`, loaded with `listMates(focusPartId)`) feed its folder, so it is not
  fetched twice.
- **Mate rows at any level:** a tap selects the mate and highlights its two components (by full path under that placement); the
  bar / menu for a mate on the focused level is today's (`_onMateTap`, `_onMateLongPress`, which run only while
  `_focusIsTreeRoot` today); a mate on another level gets **Focus here to edit** (pushes the focus to that level, then opens
  the mate as `_onMateTap` does); no edits in place (answer 4). Pattern rows the same way.
- **The selection's mates:** the component drawer (`AssemblyComponentSelectionDrawer`; it docks under the tree on desktop) and
  the phone sheet's More list the selected component's mates on its parent level (mates whose references' top occurrence is
  the component), each with its state; a tap selects that mate and reveals its row.
- The filter hint gains `:mates`; a `:mates` filter says when some levels' mates are not fetched yet (as features).

**Done when:** `part_screen_test` "Assembly tree" adds: a nested level's folder fetches once and lists its mates with a broken
one red; two placements of one sub-assembly share the fetch and each highlights its own components; a late mates answer
after a mate edit is dropped; Focus here to edit from a nested mate; the drawer lists the selected nested component's mates
and a tap reveals the row; `:mates :errors` finds a broken mate in a collapsed branch once fetched. Desktop and 390 x 844
screenshots. Analyze and the whole suite pass.

**Don't touch:** the contract, the model's rules (raise a problem in the report), VR.

**Left for later:** mates repeated under components (left out on purpose, section 6); editing a nested level's mates in place
(not wanted: answer 4).

#### C3. Flutter: edit a feature in context from the tree (#13) (DIDSA-CAD `client/`)

**Suggested model:** strongest (`part_screen.dart`, focus and lens state). **Size:** S-M. **Depends on:** nothing in
Phase C (runs after C0 if C0 started first).

**Build** (Phase 20 in-context editing, `docs/assembly-scope.md` section 2v, already retargets Part-lens tools through the
focused path; this chunk is the way in from the tree):
- A read-only feature row under a part that is not live (P2: `onRowEdit` is null for them today, `part_screen.dart`
  `onRowEdit: live ? _editLiveRow : null`) gets **Edit in context**: on a double-click (desktop), a double-tap (touch), in its
  bar and in its menu.
- It pushes `AssemblyFocusStack` to the part's path (each level, as Make Focus from a nested row does), switches to the Part
  lens (the part becomes live), and once that part's live features land opens the feature's panel at its rollback point, as
  `_editLiveRow` / `_onFeatureTap` do. A focus change, a lens switch or a document change before the features land cancels
  it (the stale-answer rule).
- Inside Edit Alone, a feature row under a part in the re-rooted tree does the same within Edit Alone.
- After the panel closes the focus and lens stay where they are (answer 5).

**Done when:** `part_screen_test` "Build tree" adds: double-click a feature three levels down focuses its part, Part lens,
the panel open on that feature; the same from the bar on a phone; a focus change before the features land opens nothing; the
second placement of a sub-assembly focuses the second path; inside Edit Alone. Desktop screenshots of before and after.
Analyze and the whole suite pass.

**Don't touch:** the contract, the model, the Phase 20 retargeting itself, VR.

**Left for later:** VR's analogue is C9's Table action.

#### C4. Flutter desktop: hover linking and the Columns menu (#12, #15) (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** S-M. **Depends on:** C2 (one at a time; mate rows to hover).

**Build** (desktop layout only; touch gets neither, rule 4):
- **Row hover lights the part:** hovering an occurrence row lights that placement (by full path) in the viewport, a feature
  row of the live part what it made, a mate row its two components. Not through `PartViewport.highlightOverride`, which dims
  everything else for Select Other: a separate hover input that only lights. Cleared on exit; nothing while a picker or a
  drag is active.
- **Part hover lights the row:** `PartViewport` reports its hover changes (its `_recomputeHover` / `_syncHoverNode`) to the
  screen; the tree marks the hovered row, or the nearest listed ancestor when the row is collapsed. It never opens, scrolls or
  selects. Throttled so a moving pointer does not rebuild the tree each frame.
- **Columns menu** in the desktop tree header, saved in `ViewPreferences`; every column off by default: **Eye** (a column instead of the
  hover eye), **Colour** (the colour the placement shows; a click opens the Appearance tool: C10, C4-6), **DOF** (from `constraint.dof`;
  empty while status loads), **Coarse pin** (P1's icon toggle moves here, `ViewPreferences.assemblyTreePinColumn` kept), and
  the **grouping** switch (section 8, answer 6: header or Columns menu), which keeps its own default (on) and saved value. No **Transparency** column (answer 7: no
  per-placement transparency exists in the client or the backend today).

**Done when:** view tests: hovering a row reports its key once and clearing it reports null; a hovered collapsed descendant
marks its ancestor; each column on and off, saved and restored; the pin setting survives the move. `part_screen_test`: a row
hover lights the second placement only and dims nothing; a viewport hover marks the row and does not scroll. Desktop
screenshots with every column on. Analyze and the whole suite pass.

**Don't touch:** the contract, the phone layouts, VR.

**Left for later:** hover in VR (Phase D, answer 8); Transparency (once per-placement transparency exists, answer 7).

#### C5. Flutter desktop: the flyout tree (#14) (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** S-M. **Depends on:** C4.

**Build:** while a docked tool panel holds the left pane (`_desktopFrame` hides the tree while `_desktopToolPanelOpen`), a
translucent **pick-only** tree over the viewport's top left, below the picker prompt card (`picker_ribbon.dart`) so neither
covers the other: the same model, open rows and selection as the docked tree; a row click selects, as a tree click does
today, so the open tool takes it where it takes a tree selection now; no bar, no menu, no columns, no filter (or the filter
only: say which). It opens from a small "Tree" tab, closed by default (answer 6), closes on Esc and when the tool closes, and the docked tree
then shows the same open rows.

**Done when:** `part_screen_test`: opening a tool panel hides the pane and shows the tab; the flyout opens with the docked
tree's open rows; a row click selects and the tool sees the selection; no menu on right-click; Esc and closing the tool close
it; it does not overlap the picker prompt. Desktop screenshots. Analyze and the whole suite pass.

**Don't touch:** the contract, the docked panel's layout (L3), the phone layouts, VR.

**Left for later:** a flyout on a phone or tablet (not planned: the sheet drops to peek, B4).

#### C6. VR: one tree component with scopes; the PARTS tab on it (T2: R1, R4) (DIDSA-VR)

**Suggested model:** strongest (it splits the 1,866-line `scripts/assembly_tree_window.gd`). **Size:** M. **Depends on:**
nothing (Phase B merged).

**Build:**
- The shared component (the review's R1): the rows, the pooled row build (B6), the bottom bar, search, remembered rows, room
  context, refresh in place and selection both ways move from `assembly_tree_window.gd` into `scripts/tree/occurrence_tree_view.gd`
  (or as R1 names them), driven by a **scope** object: World (root `main.current_root_part_id()`, nodes from
  `RoomRegistry.world_parts`, adds Room), Table PARTS (the world's root, adds Table / Bring), and Room (C7). `occurrence_tree_model.gd`
  stays the pure rules.
- `assembly_tree_window.gd` becomes the World window on it. `scripts/design_table/table_tree_window.gd`'s PARTS tab uses it:
  **Table** and **Bring** move into the bottom bar (`_uses_action_bar()` returns true; the inline `_add_row_actions` buttons
  go), and **Room** and **Delete** come back (the review's B5). The BUILD tab is untouched (C8).
- VR leftovers from 10.8: 1 (the per-level fallback shows the way to a room below a closed row whose children are not
  fetched, or says why it cannot), 2 (`apply_theme` re-binds only rows on screen), 3 (`session_observer._queue_doc` compares
  after the model change resets `loaded_rev`).

**Done when:** every existing tree test passes unchanged in meaning (`tests/assembly_tree_window.gd`, `occurrence_tree_actions.gd`,
`assembly_tree_pool*.gd`, `assembly_tree_races.gd`, `assembly_tree_render.gd`, `tree_b71.gd`, `tree_b8.gd`, `tree_b8_render.gd`,
`tree_open_settings.gd`, `design_table_tree.gd`, and `e2e_assembly_tree.gd` against a live backend: every `tests/*tree*.gd`; say
which needed a path change); new headless tests: the PARTS tab's bar offers Table / Bring / Room / Delete for a placed part
and greys Table with its reason for a sub-assembly; a test per leftover; the render check's scenarios still pass, plus a
PARTS-tab screenshot. `tests/ci.sh` clean; tests registered.

**Don't touch:** the model's rules, rooms' own tree (C7), the BUILD tab (C8), DIDSA-CAD.

**Left for later:** the review's R4 extras (Mate, Appearance, Suppress in the bar), T3.

#### C7. VR: the room's docked tree and its context strip (T2: R6, section 4) (DIDSA-VR)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** C6.

**Build:**
- The room console (`scripts/room/room_console.gd`) gets a **Tree** button that opens a tree window in the Room scope, docked
  beside the console (as the table tree docks to the table) in the room's colour; it moves with the console.
- Rooted at the room's Part; rows resolve to the room's nodes (`RoomRegistry.parts_in_room`), never the world's hidden copy.
  Fix / Float, Rename and Delete write to the room's Part (as `room_edit.gd` and the room's mates already do); Hide is
  view-only (owner, 11 Nov).
- **The context strip** above it (section 4): the room's name, one read-only line "in Rover > Mast" (the placements of the
  room's Part in the world; the first one, and "+1 more" when there are several), and **"used N x"** from the console's
  `uses_text` when the Part is placed more than once. Crumbs are read-only (answer 9).
- Selection both ways inside the room (a pick in the room reveals its row); its open rows remembered per room's Part, as B7's
  are per document.

**Done when:** headless tests: the room tree lists the room Part's children; a row selects the room's node, not the world's;
Fix on a room row PATCHes the room's Part; the strip shows "in ..." and "used 2 x" for a Part placed twice; a pick in the room
reveals its row; closing the room closes its tree. Render-check screenshots of a room with its tree. `tests/ci.sh` clean;
tests registered.

**Don't touch:** the contract, the BUILD tab (C8), DIDSA-CAD.

**Left for later:** crumbs that act (not wanted for now: answer 9); a room tree for nested rooms beyond what the scope gives.

#### C8. VR: the BUILD tab on spec section 13, its actions in the bottom bar (DIDSA-VR)

**Suggested model:** mid-tier; the strongest if C6's report flags trouble in the shared view. **Size:** M. **Depends on:** C7.

**Build:**
- `occurrence_tree_model.gd` implements spec section 13 (the live part): folders Bodies, Planes (the three default planes,
  then the plane features), Surfaces, Curves; features in build order; the feature state slot. `tests/occurrence_tree_model.gd`
  stops skipping the three `live_part` kinds (`SKIPPED_KINDS`) and passes them (VR's v2 copy has them).
- The BUILD tab (`table_tree_window.gd` `_redraw_build`, today its own rows over `build_tree.gd`) draws the part on the table
  as the live part through the shared view. `build_tree.gd` keeps only what the spec does not cover (summaries, LABELS) or is
  retired; say which.
- Its action strip under the selected row (`_action_strip`: Edit, Fix a reference, Lines, Hide / Show, Roll back / forward,
  Delete) moves to the bottom bar (owner, 11 Nov: one pattern everywhere). The group eyes become the folders' Hide / Show.

**Done when:** every `live_part*` vector passes; `tests/design_table_build_tree.gd`, `design_table_visibility_tree.gd` and
`e2e_build_tree.gd` pass (moved to the new rows where needed: say which); new tests: the bar's actions for a feature, a body and
a default plane; a lost reference shows red with its reason in the bar. Render-check screenshots of the BUILD tab. `tests/ci.sh`
clean; tests registered.

**Don't touch:** the contract, the vectors (copy only), DIDSA-CAD.

**Left for later:** the rollback bar (#17, Phase D).

#### C9. VR: parts open to their features in the world and room trees (#19) (DIDSA-VR)

**Suggested model:** mid-tier. **Size:** S. **Depends on:** C8.

**Build:** a part row opens to its features (read-only names from `GET /parts/{id}/features`, fetched on first open with the
stale-answer rule; spec 7 feature rows). A selected feature row's bar offers **Table**: puts that part on the table and selects
that feature in the BUILD tab (VR's analogue of #13).

**Done when:** headless tests: opening a part row fetches once and lists its features; a late answer for another document is
dropped; Table from a feature row seats the part and selects the feature. Render-check screenshot. `tests/ci.sh` clean; tests
registered.

**Don't touch:** the contract, DIDSA-CAD.

**Left for later (Phase D, VR T3):** the Mates and Patterns folders in VR (with vectors v3), laser hover, the leader line and
Frame (answer 8).

#### C10. Flutter: end-of-Phase-C follow-up (DIDSA-CAD `client/`)

**Suggested model:** strongest (many small fixes across `part_screen.dart` and `part_viewport.dart`). **Size:** M (grew from S
with C2's, C4's and C5's nits). **Depends on:** C5 (merged).

**Build:**
- **C3-1** (12.8; owner, 25 Nov: answer 11): the edited feature's row stays selected after its edit panel closes, confirmed or
  cancelled, for both ways in (Edit in context and Edit on a live row), on desktop and on the phone overlay (where the
  panel's own selection change clears it today).
- **C3-2** (12.8; owner, 25 Nov: answer 12): a Cancel, or a Confirm that leaves the feature as it was, does not mark the part
  or its ancestors unsaved (today Cancel restores the feature with a PATCH, which does). A real edit still marks them.
- The 12.8 nits addressed to C10: **C2-1 to C2-5** (C2-2 first: Focus here to edit moves the focus with no banner when the
  level's load fails, and the error escapes), **C4-1 to C4-6** (C4-6: fix 12.6's wording, the Colour column opens the
  Appearance tool; draw the resolved colour only if it is cheap, else say so), **C5-3**. Each done with a test where it is a
  bug, or carried with the reason.
- **Not in C10** (they wait for the owner's Phase C device check, or are features): C4-7 (light a mate's faces), C5-1 (close
  the flyout when the tool changes), C5-2 (restrict flyout clicks by tool).

**Done when:** `part_screen_test` adds: after Edit in context and Cancel the feature's live row is still selected (desktop and
390 x 844); the same after Confirm and after Edit on a live row; Cancel leaves no unsaved mark on the part or the assembly;
a Confirm with nothing changed leaves none; a real edit still marks it; a test for each nit taken. `flutter analyze` clean,
whole `flutter test` passes.

**Don't touch:** the contract, the model, VR.

**Left for later:** what the owner's Phase C device checks find, with C4-7, C5-1 and C5-2 (a follow-up after them, as C0 was
for Phase B).

### 12.7 Progress

| Chunk | Status | PR | Model used | Notes |
|---|---|---|---|---|
| C0 Flutter Phase B follow-up | folded into X5 (13.6) | | | Replaces B2.1; now with F6, F13, F15, F16 from the device checks |
| C1 contract + Flutter model | merged 25 Nov | #412 | Opus 5.5 | Spec 14, vectors v3 (125 cases, 13 version 2 ones changed: listed in the PR), Flutter model passes v3; item order lost > held > broken > near |
| C2 Flutter #7 | merged | #416 | Opus 5.5 | A folder per level reads its Part's mates / patterns when it opens (once per Part per tree answer, stale answers dropped); spec-form items (tone form removed); another level's mate selects and highlights, Focus here to edit; the drawer (desktop) and the menu's Mates list the selection's mates; 12.8 C1-1 to C1-6 and C3-3 done |
| C3 Flutter #13 | merged | #414 | Opus 5.5 | Edit in context on a read-only feature row (double-click / double-tap, phone bar, menu): focus down to its part, Part lens, panel at its rollback point; cancelled by a focus, lens or document change, a newer request or a tool started meanwhile |
| C4 Flutter #12 + #15 | merged | #417 | Sonnet 5.5 | Hover both ways (desktop): a row lights its part through a separate light-only input (`ViewportTreeHover`: a placement by full path, a group its members, a mate its components, a live feature what it made), the part under the pointer marks its row or the nearest listed ancestor, 60 ms throttle; a Columns menu (Eye, Colour, DOF, and P1's pin moved in; every column off by default, saved); grouping keeps its header icon |
| C5 Flutter #14 | merged | #418 | Sonnet 5.5 | A Tree tab over the viewport's top left while a docked tool panel holds the left pane; it opens a translucent pick-only flyout (same model, so the same open rows and selection; header with a close only: no filter, columns, menu, eye, hover linking, bar or strips), closed by default, closed by Esc (first) and by the tool closing; it sits right of the docked panel, or below the prompt card, which reports its bottom edge (`PickerPromptCardScope`) |
| C6 VR one tree component | merged 25 Nov | DIDSA-VR #105 | Opus 5.5 | occurrence_tree_view.gd + occurrence_tree_scope.gd (World, Table PARTS); PARTS bar Table / Bring / Fix / Hide / Isolate / Rename / Room / Delete; 10.8 VR leftovers 1-3 done (tests/tree_c6.gd) |
| C7 VR room tree | merged 1 Dec | DIDSA-VR #107 | Sonnet 5.5 | Room scope (`Scope.for_room`) and `room/room_tree_window.gd`, docked at the console's left (Tree button); rooted at the room's Part, rows resolve to the room's nodes; Fix / Rename / Delete write to the room's Part, Hide / Isolate view-only; open rows per room's Part (`room:<id>`); context strip ("in Rover > Mast  +1 more", the console's "Placed N times"); Delete warns on shared Parts; C6-1 done, C6-2 carried |
| C8 VR BUILD tab on spec 13 | merged 1 Dec | DIDSA-VR #108 | Sonnet 5.5 | Model implements spec 13 (all `live_part*` vectors pass); BUILD tab on the shared view with its actions in the bottom bar; Sketches Hide/Show on the part row; row eyes kept |
| C9 VR parts to features | merged 1 Dec | DIDSA-VR #109 | Sonnet 5.5 | Part rows open to read-only features (once per generation, stale answers dropped); feature row bar: Table on the PARTS tab (seat + select in BUILD); the table's edits refresh all trees; C7-1 to C7-5 done |
| C10 Flutter end-of-phase follow-up | merged | #420 | Opus 5.5 | C3-1 (the edited feature's row selected again when its panel closes), C3-2 (a Cancel, or a Confirm that changed nothing, takes back the unsaved mark: what Save writes for the Part is read before the panel opens and after it closes); C2-1 to C2-5, C4-1 to C4-6 done; C5-3 partly (the rest carried, 12.8) |

### 12.8 Hand-off

**Phase C complete (1 Dec 2026).** Every chunk is merged except C0. In flight: nothing.

**Device checks done (owner, by 1 Dec):** the results and 16 findings (F1-F16) are in
`docs/assembly-tree/device-check-findings-2026-12.md`. Some come from the tree overhaul, some probably do not. Still owed: the
headset checks for C7, C8 and C9, a methodical pass of the earlier headset checks, and C2's broken-mate check (it needs a
test document, F10).

**Next (done 1 Dec): one investigation session** (strongest model); its briefs are section 13. It reproduces and locates each finding, says which come from this
work (and from which chunk) and which do not, and writes fix briefs as section 13 in the shape of section 12. It folds in
what is still open: C0 (now that the Phase B checks are done), and the nits left for after the device checks (C4-7, C5-1,
C5-2, C10-1 to C10-5, C8-1 to C8-4, C9-1 to C9-4). It does not fix anything itself.

**For C7, from C6:** the tree is a panel base class (`scripts/tree/occurrence_tree_view.gd`) that each window extends, set up
with a scope object (`scripts/tree/occurrence_tree_scope.gd`); the Room scope sets `remembers_rows` (per room's Part, 12.6) and
`room_context` as it needs. A docked tree 0.46 m tall sat in the keyboard's line of sight (`keyboard_dock.gd`); C6 kept
0.30 x 0.40 m, so check the room tree's height and dock against the keyboard too.

**Leftovers placed:** 10.8's B5 sheet nits 1-8 and B2.1 -> C0 (item 9 stays with the device check); VR leftovers 1-3 -> C6;
VR item 4 (the root as the way to a room): kept, answer 10 below. C6: 10.8 VR leftovers 1, 2 and 3 are done, each with its
test in `tests/tree_c6.gd`.

**Owner's answers (25 Nov 2026):** every recommendation accepted.
1. *C1.* A level's mates are fetched from `GET /parts/{owner}/mates` when its folder opens; the endpoint does not change, and
   `:mates` finds only fetched mates (as with features).
2. *C1.* A Patterns folder per level as well as Mates.
3. *C1.* An open assembly row's own mates bubble moves to its Mates folder (rule 5), except while a filter hides the folder.
4. *C2.* A mate on a level other than the focused one: select and highlight, with **Focus here to edit**; no edits in place.
5. *C3.* After editing a feature in context, the focus stays on that part in the Part lens.
6. *C5.* The flyout tree opens from a small Tree tab, closed by default.
7. *C4.* No Transparency column until there is per-placement transparency (none exists).
8. *Phase plan.* #7 and #12 for VR (Mates folders, laser hover) wait for Phase D with T3; no C10.
9. *C7.* The room tree's "in Rover > Mast" line is read-only.
10. *Headset, from 10.8.* B8.1's root drawn as the way to a room (not dimmed) stays; longer-term testing on the headset may
    settle a preference, so it stays on the device-check list.
11. *C3, its review (C3-1).* After an edit panel closes, the edited feature stays selected. Fixed at the end of Phase C, not in C3.
12. *C3, its review (C3-2).* A part is not flagged unsaved when nothing changed (a Cancel, or a Confirm with nothing edited). Fixed at
    the end of Phase C, not in C3.

**Nits carried:** (each chunk adds its own here, with the chunk it is for)
- *X5:* C0 item 8 (the chain's push-out and fling) left undone (optional). B2's second leftover (a rename during the first load) was not reproduced; no change. Items 4 (`_appliedFocusPath`) and 7 (Isolate's owner) are code changes with no failing test. Half is `min(2/3 space, full - 3 rows)`; measured on 390 x 844: space 788, peek 164, half 525, full 764.
  High-review nits: (a) `_guidesOf` keeps one guide per capped x, so a last child's own `start` line can be lost under a parent's `end` at the 4-level cap, and the title's line (depth 0) shares x with depth-1 chevrons; (b) `quick-tree-fab`'s `selected` is never true (the button is hidden while the tree is open) and the Assembly-lens tint of the old corner button was dropped; (c) `_treeModel.tree?.partId` in the owner fallbacks of `_setOccurrenceHidden` / `_onOccurrenceLongPress` can name the root Part for a stale nested row; (d) `_pinnedKeys` updates a frame late (a row can be announced twice for one frame) and is not cleared at peek; (e) the measured heights apply a frame late and `_scheduleRemeasure` queues a callback every build.
- *X1+X2* (placed on X4 and handled there: see 13.8's entry): the selection-mode border and quick-column badge still follow `_selectionMode` only, so a mouse (always selecting) shows no
  mode cue; left so the desktop viewport has no permanent border (X4 or later may decide). The pattern direction pick
  (`componentPatternDirectionFromRef`) resolves against the root Part with a root path, unchanged and untested under a focus. A
  Width/Symmetric mate left open while the focus moves keeps its stale ghost until the next pick or Confirm (the picks are refused, not
  sent). `_anyToolSessionActive` / `_anyToolPanelOpen` overlap; the empty-click rule uses the first plus the pattern panel and a tree
  picker. `_pickScopeFace` and the Width parallel check send the unrebased path for a pick outside the focus (a 422 with the new text,
  not a guard). Pattern direction, drawer-selected mate edit and the viewport mouse test are untested on a GPU.
- X3: (a)-(c) **done in X8** (430): (a) the two doc comments reworded; (b) `sketch_screen_assembly_context_test` "a mouse grab hands a point or a line the press point"; (c) `sketch_controller_test` "a Polygon edge grabbed with the cursor far away" and "a Circle centre grabbed with the cursor far away".
- **Done in C2** (each with its test): C1-1 (the filter's note, `assembly_tree_view_test` and `part_screen_test` ":mates :errors"); C1-2
  (`merge` prunes the items of folders that are gone, model test); C1-3 and C1-6 (`generate.py` takes only its three forms, else the usage
  and exit 2; `test_reference.py` `Arguments`); C1-4 and C1-5 (items in the spec's form, a held mate reads held; rows coloured by
  `itemState`, view test); C3-3 (a cancelled Edit in context says nothing and keeps the focus and lens: asserted in the two C3 cancel tests).
- **Done in C10** (each with its test unless said): C3-1 and C3-2 (`part_screen_test` "after the panel closes (C10: C3-1, C3-2)": desktop,
  390 x 844 and 844 x 390, Edit in context and Edit on a live row, Cancel and Confirm; a real edit still marks; a failed restore, a Save or
  Save All, a Hide made while the panel is open or while its first read is out all keep the mark; the compared form takes the root's section
  planes too, untested); C2-1 (the flash opens the edit's level,
  group rows included, kept by full path: view tests and two `part_screen_test` "C2-1 review" tests); C2-2 (banner, nothing escapes); C2-3;
  C2-4 (two tests); C2-5 (the strip wraps below 360 dp: view test; the sketcher's tree asks for folder items: `sketch_feature_tree_test`);
  C4-1 (exit token: `assembly_tree_columns_test`); C4-2 (a tool started under a lit row, and a tree-root change under a resting pointer: two
  `part_screen_test` tests); C4-3 (`treeHoverBodiesChanged`, a unit test; the focus transform and an instance entity's transform also
  resync, no test: the viewport has no scene without a GPU); C4-4 (a GPU-backed `part_viewport_test` that skips here and in CI); C4-5 (the
  enter reports again; no test, GPU only; the stylus half carried as C10-3); C4-6 (12.6's wording fixed; the disc draws the resolved colour,
  from the looks the viewport already has: a view test and a `part_screen_test`); C5-3 partly (the shortcut sheet's Esc line says the
  flyout closes first; the flyout's place beside the docked panel pinned by a test; the rest carried: its fixed 300 x 440 dp size, no filter
  and no hover linking are for the Phase C device check; the build-time flag reset stays, as `_treeSheetPickPeek`'s).
- C6-1 (**done in C7**, `tests/tree_c7.gd` section 8): Table and Bring say "nothing of it is in the arena" in two wrong cases: a closed sub-assembly with a single
  part, read one level at a time; a nested part before the world has been indexed (before C6, the occurrence id alone found
  it). Fix: decide "sub-assembly" from the row's kind, and fall back to the occurrence id for nested rows.
- C6-2 (C7 carried it; waits for the headset check): the PARTS list is short when the bar shows two lines of buttons and a long
  hint. If the headset check says so, the options are a shorter hint or a taller docked tree, but a taller tree moves the pop-up
  keyboard. C7 measured the room tree's list on Mesa: 284 px with no selection, 263 px with one (four rows, with its strip and a
  one-row bar).
- **Done in C9:** C7-1 to C7-5 (`tests/tree_c7.gd` 7b).
- C7-1 (for C9; nit): the room's key `room:<Part id>` shares the 64-document store with file paths, so many rooms evict older
  documents' remembered rows sooner, and two files with the same Part id share open rows; Save As does not move them. Option:
  `<doc>#room:<id>` or a separate list.
- C7-2 (for C9; nit): `open()` re-docks the tree on every Tree press (as the table tree does), so a tree carried elsewhere with its
  handle jumps back; dock only on the first open.
- C7-3 (for C9; nit): `refresh_context` runs `instance_count(..., fresh=true)` on open and on every tree answer (twice on the first
  open) and clears `RoomEdit`'s shared cache each time; read fresh only after a document change.
- C7-4 (for C9; nit): `RoomEdit.first_placement` is nearest-first, and a failed read of one branch skips it, so the "first" can
  differ from a full read's; treat a failed read as unknown.
- C7-5 (for C9; nit; partly pre-existing): Delete's placements count (`_on_delete_pressed`) is read without `fresh` and its answer
  is not checked against the armed row afterwards; `shares_root_part()` is true for a room on the world's own root (the count is
  then 0, correct) and `count_root` falls back to the room's Part when the world's root is unknown.
- C8-1 (VR; nit): body ids split into 10 or more (`ex#10`) tie-break as strings.
- C8-2 (VR; nit): a body whose feature is not listed sorts last.
- C8-3 (VR; nit): `_build_key` resets on any `changed` while a feature is selected, so a folder pressed while a feature is
  selected clears it first.
- C8-4 (VR): the rollback bar is #17 (Phase D).
- C9-1 (VR; nit): Table on a feature of a part just seated, before its features are read, says "not in the part" instead of
  waiting (use `_pending_feature` on the same-part branch).
- C9-2 (VR; nit): a failed feature read retries only on pressing the row's arrow, which also toggles it (two presses on an open row).
- C9-3 (VR; nit): `note_part_edited` ignores the part id: one edit re-reads every open row's list in every open tree. Track the
  part id per entry.
- C9-4 (VR; nit): the bar's `sel` bound to Table is the one from the last bar build; `:sketches` matches no fetched feature
  (spec 7 gives them no type).
- C4-7 (after Phase C: a feature; nit): hover lights a mate's *components*, not its two referenced faces; the references carry sub-shapes, so a later chunk can light the faces.
- C5-1 (after the Phase C device check; nit): the flyout closes only when no docked tool panel is open (`_desktopFrame` clears it), so switching straight from one docked tool to another (Measure to Section) keeps it open over the new tool. Clear it when the tool changes, if the device check wants that.
- C5-2 (after the Phase C device check; nit): a click in the flyout still goes to the host's tap handler, as the docked tree's does, except that a pattern row only marks the row (it would open the pattern editor over the running tool) and a missing file selects without the locate flow. A default-plane row still goes to `_onPlaneTap` and a mate row selects and highlights; that is what a plane-picking or component-picking tool wants, but over Measure it changes the selection. Restrict by tool if the device check finds it wrong.
- C10-1 (after the Phase C device check; nit): an edit whose panel never opens and that ends without `_endRollback` (Create Plane has no "not
  opened" fallback) leaves its record; the next tool's `_endRollback` then reselects that edit's feature. Clear the record when a create flow
  starts, and give Create Plane the fallback the other branches have.
- C10-2 (pre-existing; model; nit): `setLivePart` keeps the old live row's open folders for a return, but `merge` drops them when another
  row was made live (only a cleared live part is remembered). Remember the switched-away key too, or correct the doc. **Done in X6** (the model remembers the switched-away key; `assembly_tree_model_test.dart`, "C10-2: a live row switched away from keeps its open folders...").
- C10-3 (after the Phase C device check; nit): C4-5's stylus half is not done: a hover with no MouseRegion enter reports nothing. C10 first set
  the "over the viewport" flag on any hover, but a device with no enter has no exit either, so it stuck; taken back. Flutter's MouseTracker
  tracks every hovering device, so the device check says whether a stylus is a case at all.
- C10-4 (nit): the viewport's `onEnter` reports the hit from before the pointer left; re-entering over another part lights the old part's row
  until the first move (the throttle passes the first value at once). Report on enter only at the same position, or drop the stale hit.
- C10-5 (nit; the safe way): opening another feature of the same Part before the last edit's settle has answered keeps a false unsaved mark
  after that second edit's Cancel (the first settle gives way to the newer edit, and the second starts with the Part marked). An extra mark,
  never a lost one.
- C10-6 (for the Phase C device check): opening a feature for edit on a Part with no unsaved changes now waits for one read (what Save writes
  for it) before the panel opens, with nothing shown meanwhile; how long it feels on a large Part. A Part already unsaved opens as before.


**Now in the checklist (3 Dec):** what is still owed here is gathered, with ids, in <https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ> (14.8). The list is kept as the record.

**Owner device checks owed:** Phase B's list in 10.8 (still owed as of 25 Nov), then Phase C's, added by each chunk:
C0 (whatever it fixed from the Phase B checks); C2 (desktop and phone: a sub-assembly's Mates folder, a broken mate in it,
two placements highlighting their own parts, Focus here to edit, the drawer's mates (desktop) and More > Mates (phone), how long a large
level's mates take to appear); C3 (desktop and phone: edit a feature three levels down from the tree by a double-click, the bar and the menu; the second
placement of a sub-assembly; from inside Edit Alone; how long the wait feels while a large part loads); C10 (after Edit and
Cancel, the feature still selected and no unsaved mark, on desktop and both phone orientations; how long opening an edit waits on a large
Part, C10-6; the hover light on a moving focused part, C4-3; the viewport hover after a menu closes over it, C4-5); C4 (desktop:
hover both ways on a large assembly (how it feels, and whether 60 ms keeps the pointer smooth with the tree open), each column, the Columns menu, the viewport hover on a hidden part and a part in a collapsed branch); C5 (desktop: the flyout with Extrude, Mirror and a mate tool open); C6
(headset: the World tree as before; on the PARTS tab, the bar for a part and for a sub-assembly (its greyed reason), Table from the
bar on a nested part, Room and Delete, Find, and whether the list beside the two-line bar is tall enough (Mesa: 242 px with a part selected, 213 px with a
sub-assembly); leftover 1 with a real room); C7 (headset: a room's tree beside its console (Tree button), its height and place against the keyboard when
renaming a row; the strip with a Part placed once and twice; Fix, Rename and Delete from it, and Delete's warning on a Part placed
twice; a pick in the room revealing its row; Table / Bring on a sub-assembly with one part; C6-2's list height); C8 (headset: the BUILD tab's folders and bar for a feature, a body, a default plane, a folder and the part row; the eye per row;
a lost reference red with its reason and Fix; whether the bar fits beside the list on the 0.30 x 0.40 m panel; Find on BUILD);
C9 (headset: a part opened to its features, a laser press on a feature row, Table from a feature and the wait on a large part,
the same in a room's tree).

**Results (1 Dec):** `docs/assembly-tree/device-check-findings-2026-12.md`. Still owed from the list above: C7, C8, C9, a
methodical pass of B6-B8.1 and C6 on the headset, and C2's broken-mate check.

## 13. Fixes from the device checks: implementation briefs

The owner's device checks of Phases B and C (12.8) found F1-F16 (`docs/assembly-tree/device-check-findings-2026-12.md`). One
investigation session (1 Dec 2026) located and, where it could, reproduced each; its results are that file's section 4. This
section turns them into chunks, with what 12.8 still had open: C0 (the Phase B checks are done) and the nits left for after the
device checks. Written 1 Dec 2026.

**What the findings turned out to be.** Two bugs block work and **neither comes from the overhaul**:

- **F9(b)**, "occurrence not found" when mating inside a sub-assembly: with any focus (Make Focus, Edit Alone, Focus here to
  edit, Edit in context), a pick's occurrence path is root-based (`asm-1/c1`, read off the root's assembly-mesh), but the mate
  is posted to the focused Part, where that path does not exist. The backend answers `422 occurrence_not_found`. Reproduced in
  both halves (a `part_screen_test` probe and a backend test). There since Phase 12 (`b2941d51`, 16 Sep 2026). Create
  Component, rename and save are not part of the cause; they were simply the way into a sub-assembly.
- **F11 and F5**, left click and hover on geometry come and go: the desktop layout has no Orbit/Select button, the viewport
  starts in orbit mode (`_selectionMode = false`), picker tools switch it to selection mode and Move/Rotate (menu and drawer)
  switches it back. In orbit mode a left click is a background tap, a left drag orbits, there is no hover, and a right click
  still picks. That is every symptom. An empty click in orbit mode clears only a selected plane (F5); in selection mode it
  clears the picked entities, and the component only in the Assembly lens, but not a selected mate, plane or tree row. There since the button was left out of the desktop
  layout (`26dad216`, 30 Oct) on top of Stage 23's two modes.

From the overhaul: F1 (A1's spec 3 names the root row `part_name`; A4 drew it), F6 (B3), F15 (B4's heights) and F16 (B5's
design). Design requests: F2, F8, F9(a), F13, F16. Not the tree and older: F3, F4, F7, F14. F10 is test data, F12 a pass.

Chunks are **X1-X11** (X10 dissolved), run as eight sessions (13.1). **X1-X4 and X8 are not from the overhaul** and say so; they are here because the device checks found
them and they share `part_screen.dart` with the rest.

### 13.1 Order, gates and sessions

**Sessions** (owner, 1 Dec: group chunks to save tokens). Ten chunks run as **eight sessions** with nine PRs. A session that
holds two chunks reads the same files once and, where it opens one PR, pays for one review round. X10 is gone: its items moved to
the chunks that touch the same code (X4, X6, X7) or were closed (13.8 answer 8).

| Session | Chunks | PRs | Model | Starts | Why grouped |
|---|---|---|---|---|---|
| S1 | X1 + X2 | one, `Tree X1+X2` | strongest | now | Both block work, both are in the focus and pointer code of `part_screen.dart` and `part_viewport.dart`, both strongest |
| S2 | X9 | one | mid-tier | now | Alone: a backend script and files, nothing shared |
| S3 | X6 (+ C10-2) | one | strongest | now | The contract; C10-2 is the model's, which X6 opens anyway. Manager review (13.5) |
| S4 | X5 | one | mid-tier | after S1 merges | The phone sheet and the strips: its own area, already C0's size |
| S5 | X3, then X8 | two | strongest | X3 now; X8 after S4 and X3 merge | Both are the sketcher (`sketch_screen.dart`). X3 touches no `part_screen.dart`, so it goes at once; the same session does X8 when the owner says S4 is merged |
| S6 | X4 (+ C4-7, C10-4) | one | mid-tier | after S5's X8 merges | Viewport highlights and the mate edit: C4-7 lights mate faces and C10-4 is the viewport's enter, the same code as F4 |
| S7 | X7 (+ C10-1, C10-5) | one | mid-tier | after S3 and S6 merge | `part_screen.dart`'s side of X6, rename, and the edit-panel nits |
| S8 | X11 | one | strongest | after S3 merges | VR |

Not grouped, and why: X6 with X7 (the contract runs alongside the chain and needs a manager review; X7 is in the chain); X5 with
X4 (different code, and together they would be L); X9 with anything (it shares no files).

```
S1 X1+X2 ──> S4 X5 ──> S5 X8 ──> S6 X4 ──> S7 X7
                                            ^
S3 X6 contract ─────────────────────────────┴──> S8 X11 VR
S5 X3 (now; no part_screen.dart)
S2 X9 (any time)
```

- A chunk starts only after the chunks it depends on are **merged to `main`**, and starts from `main`.
- **`part_screen.dart` chunks run one at a time,** in the order above: X1+X2, X5, X8, X4, X7. X3, X9 and X6 touch no
  `part_screen.dart` and run alongside. X11 (VR) runs after X6.
- **Continuing a session (S5):** once S4 **and X3's PR** are merged, the owner sends the same session the worker prompt with
  `X8`; the worker restarts its branch from the latest `main` (its X3 PR merged, as the session's git rules allow) and opens a
  new PR. If that session's context has grown long (section 11), start a fresh one instead.
- **The owner's answers are in** (13.8, 1 Dec); nothing waits on a question.
- **First to start:** S1, S2, S3 and S5's X3 together.
- **Owner device checks** at the end, not per chunk (as 10.8 settled), except S1: check it as soon as it merges, since it
  unblocks desktop testing; and C2's broken-mate check once S2's document is merged.

### 13.2 Contract changes (X6; decided 1 Dec)

Both come from the device checks; the owner decided them on 1 Dec (13.8, answers 1 and 2). The endpoint does not change. After
X6 merges, changes go through a manager session, as 9.2 says.

**Spec 3, the root row's name (F1; owner: "Filename <Partname>").** Today: "The root row's name is `part_name`." New: when the
tree's root is the **document's root Part** and the client has a **document name** (an input, `document_name`: the file the
document was opened from or saved as, without its extension, as the client's title shows it), the root row's name is
`<document_name> <<part_name>>`, e.g. `Rover <Part 1>`; just `document_name` when the two are the same (compared trimmed, ignoring
case) or `part_name` looks generated (rule 2); else `part_name` as today. The angle brackets are the instance numbers' form
(`Bolt <2>`); the root row never carries an instance number, so the two cannot be confused, and the spec says so. A tree rooted elsewhere keeps `part_name`: Edit Alone's tree (rooted at the target's Part), the
focus-rooted fallback (B3), VR's room tree (Room scope) and a part opened from inside an assembly. The client passes
`document_name` only for a tree rooted at the document's root Part, so the rule needs no new field in the answer. The flat app's title already shows the file name
(`part_screen.dart` `_displayPartName`); the tree shows `_part?.name` (`_treeRootDisplayName`), which stays "Part 1" for a
document started as Part 1 and saved as `Rover.didsa`. VR's root label reads `part_name` the same way
(`occurrence_tree_model.gd`). (Not chosen: Save As renaming the root Part.)

**Spec 13, the default planes first (F8; owner: option A).** Today the live row lists its children, its Mates and
Patterns folders, then Bodies / Planes / Surfaces / Curves, then its features; Planes holds the three default planes and the
plane features. Options:

- **A (chosen):** a new folder **Origin** (`K#origin`, "Origin") is the live row's **first** child, above its child
  occurrences: the three default planes (`K#plane:xy` / `xz` / `yz`, keys unchanged). The Planes folder keeps only the plane
  features, where it is today, and is shown only when there are some (like Bodies). Created planes stay below, as the owner said.
  Fusion's Origin folder and SOLIDWORKS' planes at the top both read this way.
- **B (not chosen):** the whole Planes folder (default planes and plane features) moves to the top. Simpler, but a created plane then sits
  above the features it was built from.
- **C (not chosen):** the three default plane rows sit directly under the live row, at the top, with no folder. Three rows on every part,
  against rule 3.1 (one line, nothing until it needs attention).

Under A, the `live_part`, `live_part_filter` and `live_part_restore` cases whose expectations list Planes change (the folder
moves, a default-plane key's parent changes from `K#planes` to `K#origin`); a restore of a stored `K#planes` open key that held
only default planes opens nothing (say so in the spec). Vectors **version 4**; X6 lists every changed case and why, as C1 did.

### 13.3 Every worker

As 12.3 (and 9.3, 10.3: stale answers dropped with a test, the contract's behaviour kept, screenshots where a render is
possible, the repo's rules), plus:

- **PR title** `Tree X<n>: <summary>`; body as 13.4. A chunk marked "not from the overhaul" says so in its first line.
- **Owner-run:** the steps in 13.5 are part of the chunk.
- **Records:** DIDSA-CAD chunks update their 13.7 row and the 13.8 lists in the same PR, and the finding's row in the findings
  file's section 4 (status: fixed in X<n>, #432). VR chunks put that text in their report; the next DIDSA-CAD chunk copies it in.
- **Leftovers:** a chunk that takes items from 10.8, 12.8 or 13.8 marks each one done (with its test) or carried, by number.
- **A finding that needs a device** (DeX mouse, touch, GPU) is fixed by its cause and tested at the level a test can reach; the
  report says which part only the owner's device can confirm.

**The worker prompt** (the owner fills in `<repo>` and `<chunk>`):

```
Start from main in <repo>. Follow section 13.6 <chunk> of docs/assembly-tree-overhaul-scope.md (on main in DIDSA-UK/DIDSA-CAD);
reply with the report (13.4) and open the PR. You may commit and push to your session's branch and open the PR. Process
(section 11, owner-run): when written, run /code-review high on the whole PR (origin/main...HEAD, naming the repo and its
worktree path) and fix the important findings; then /code-review medium on your fix commits and fix those; nits go to 13.8.
Update your 13.7 row and the 13.8 lists in the same PR (VR chunks put that text in their report instead). Say what you could
not verify.
```

`<repo>` is `DIDSA-UK/DIDSA-CAD` for X1-X9 and `DIDSA-UK/DIDSA-VR` for X11. `<chunk>` is what 13.1's session table names: `X1
and X2 (one PR)` for S1, `X6` for S3, and so on.

### 13.4 Report format

As 12.4 with `Chunk: X<n>`, plus one line after "Chunk":
`Findings: <F-numbers fixed, and for each: from the overhaul (chunk) or not>`.

### 13.5 The owner-run steps (section 11)

As 12.5, with 13.x for 12.x:

1. **Worker:** builds the chunk; `/code-review high` on the whole PR (naming the repo and its worktree path); fixes every
   important finding with a test where it is a bug; `/code-review medium` on its fix commits and fixes those; nits to 13.8;
   updates 13.7, 13.8 and the findings file (VR: in the report); replies with 13.4.
2. **Owner:** checks that CI **ran and passed on the PR's head commit**, then merges. For X6, also wait for the manager's review
   (step 3). After X1 and after X2, try them on DeX (13.8, "Owner device checks").
3. **Manager session** (the strongest model for X6): opened only for **X6** (spec wording, the reference, the regenerated
   vectors and the list of changed cases), or when a chunk's rounds stop converging. It posts its findings on the PR, puts nits
   in 13.8, says "merge", and closes.

### 13.6 The briefs

#### X1. Flutter: mates under a focus use the focused level's paths (F9(b); not from the overhaul) (DIDSA-CAD `client/`)

**Suggested model:** strongest (`part_screen.dart`, every focus mode). **Size:** S-M. **Depends on:** nothing.

**Cause (reproduced):** under a focus the viewport's picks carry **root-based** occurrence paths (`selection_hit_test.dart`
`hitTestComponentInstanceEntities`: `instance.occurrencePath.join('/')` of the root's `assembly-mesh`). `_confirmMate`
(`part_screen.dart`) posts the mate to `focusPartId` with those paths unchanged (`_mateEntityRefFor`), and
`_drivableOccurrenceId` turns `asm-1/c2` into `asm-1`, the focused occurrence itself. A probe test focused in `asm-1` sent
`POST /document/parts/sub/mates?solve=auto&occurrence_id=asm-1` with references `asm-1/c1` and `asm-1/c2`; the real backend
answers `422 {"type": "occurrence_not_found", "occurrence_id": "asm-1/c1"}` (`router.py` `_check_mate_occurrence_path`) and
accepts the same mate as `c1` / `c2`. The client shows the raw JSON body: `_detailOf` unwraps a `detail` string and a nested `detail.detail` string (the gear
errors' shape), and this answer has neither (only `type` and `occurrence_id`).

**Build:**
- One helper that rebases a pick's path to the focused level, with the focus path `F` (`_focusStack.currentOccurrencePath`):
  a path under `F` loses `F`'s segments (`asm-1/c1` -> `c1`); a path equal to `F` becomes `""`; `""` already means the focused Part's own geometry
  under a focus (the viewport draws the focused Part's bodies as its own; `_scheduleMeasureQuery`'s Edit Alone fix relies on it) and stays
  `""`. Anything
  else (a peer or parent of the focus) cannot be picked, since it is not selectable, but is refused with a message rather than
  sent.
- Use it everywhere a pick goes to the focused Part: `_mateWireReferences` (the two-pick mates and Width / Symmetric through
  `WidthPick.references()`, **including the midplane's `bOccurrenceId`**, which the backend checks on its own, and what
  `mateDrivingOccurrenceId` reads in `width_pick.dart`), `_mateDrivePreference` / `_drivableOccurrenceId`, the preview (`_scheduleMatePreview` and what
  `_matePreviewMembersFrom` matches), `_checkWidthPairParallel`, and `matePickPointsFor`. Check the component pattern's and the
  limit / coupler paths the same way and say what else needed it.
- The reverse for display: `_onMateTap` selects a focused-level mate's references with their level-relative ids, which match no
  instance under a focus. Prefix the focused level's path first, then the tree root's: `_fullPath([..._focusRelPath,
  ...ref.occurrenceId.split('/')])`, as C2 does for another level's components (`_fullPath([...owner, c])`). `_fullPath`
  alone adds only `_appliedTreeRootPath`, which is `[]` under Make Focus, so it would change nothing.
- `_detailOf` (`document_api_client.dart`): extend its existing nested-detail branch so a structured detail with a `type` and
  no inner `detail` string reads as the type in words ("occurrence not found: asm-1/c1"), not the raw JSON; the gear errors'
  shape is unchanged.
- The fake backend in `part_screen_test.dart` checks a mate's references against the Part it is posted to (422
  `occurrence_not_found` as the real one does), so a test can no longer pass with the wrong paths.

**Done when:** `part_screen_test` adds: focused on `asm-1` (Make Focus), a mate from two picks under it posts to `sub` with
`c1` / `c2` and drives `c2`, and is stored; the same in Edit Alone on `asm-1`, after Focus here to edit, and on the second
placement `asm-2` (its paths, not `asm-1`'s); a Width mate under a focus whose gap faces are on two different parts (`b_occurrence_id` rebased too); a pick on the focused
Part's own geometry sends `""`;
a focused-level mate row's tap highlights `asm-1/c1`, `asm-1/c2`; unfocused mates unchanged (the M1-M3 tests pass as they are).
A backend test that pins the two answers (root-based refused, relative accepted). Analyze and the whole suite pass.

**Don't touch:** the backend's rules (the paths are the client's to get right), the contract, VR.

**Left for later:** nothing known. The owner's check: 13.8.

#### X2. Flutter desktop: a mouse always selects with the left button; an empty click clears everything (F11, F5; not from the overhaul) (DIDSA-CAD `client/`)

**Suggested model:** strongest (pointer routing in `part_viewport.dart`, every tool's mode). **Size:** S-M. **Depends on:** X1
(one `part_screen.dart` chunk at a time).

**Cause (located; the DeX half not reproducible here):** `_selectionMode` starts `false`; on desktop nothing shows the
Orbit/Select button (`if (_standaloneSelectionModeFabVisible && !_desktopLayout)`, and the quick column is the phone's). About 50
tool openers set it `true`; Move/Rotate from the component menu (`ComponentContextMenuAction.moveRotate`) and the drawer's Move
set it `false`, as do Presentation mode and the sketch orientation step. A probe test on the desktop layout read
`selectionMode=false` at open, after Move/Rotate and after Esc, with no button. In orbit mode (`part_viewport.dart`): a left
click goes to `_handleTap` (planes or `onBackgroundTap`, which clears only the plane state), a left drag orbits, `_onPointerHover`
does nothing, and a right click still selects through the context menu. So an empty click clears only a selected plane (F5). `docs/desktop-input-scope.md` (section 2, "These apply
whatever the Orbit/Select FAB is set to") meant the left button to select with a mouse; it was never done.

**Build:**
- With a mouse (`LayoutModeScope.mouseActiveOf`, or the viewport's last pointer kind), the viewport is in selection mode for
  the left button whatever `_selectionMode` says; middle and right drags already orbit and pan in selection mode (D1). Decide
  where (the screen passing `_selectionMode || mouse`, or the viewport) and say why. Touch keeps the two modes and the button.
- Move/Rotate and the orientation step force orbit mode only for touch (with a mouse the gizmo is grabbed with the left button and
  the view moves with the middle / right buttons, so nothing is lost).
- An empty click with nothing owning the selection clears **everything selected**, in both lenses: the entities, the component
  (today `_clearSelectedEntities` clears it only in the Assembly lens), a selected mate (`_selectedMateId`), plane and created
  plane, a tree-only row selection, and closes the drawer. A tool that owns the
  selection (Mate, pattern sources, Move/Rotate) keeps today's rule.
- The hover linking (C4) then works whenever the pointer is over the viewport; check that the viewport-to-row mark still clears on
  exit.

**Done when:** `part_screen_test` (desktop, mouse): at open `PartViewport.selectionMode` is true for a mouse; still true after
Move/Rotate from the menu and from the drawer, and after Esc; a left click on empty space clears a selected component (Assembly and
Part lens), a selected mate row and a selected plane; touch: the button still switches modes and Move/Rotate still turns orbit on. `part_viewport_test`:
a mouse left press-release over geometry commits a selection and a mouse hover recomputes the hover with the screen's mode off
(using the CPU hit tests the existing tests use). Analyze and the whole suite pass.

**Don't touch:** the touch gestures, the phone layouts' button, the contract, VR.

**Left for later:** the D6 note in `docs/desktop-input-scope.md` (update its "Orbit/Select button" lines in this chunk).

#### X3. Sketchers: a mouse drag starts where it was pressed (F3; not from the overhaul) (DIDSA-CAD `client/`)

**Suggested model:** strongest (the session goes on to X8). **Size:** S. **Depends on:** nothing (no `part_screen.dart`).
Session S5: X3's PR first, then X8's in the same session.

**Cause (located by reading, not reproduced: it needs a mouse drag):** a mouse press-drag in the Orbit View picks up an entity
through `sketch_screen.dart` `_grabEmbeddedEntityAt`, which computes the press point but calls `SketchController.beginPointDrag(id)`
/ `beginLineDrag(id)` without it. `_beginPointDrag` takes the drag's origin from the controller's `cursorX` / `cursorY`, which
with a mouse in selection mode is wherever the cursor model last was (hover does not move it; only the draw cursor does).
`updatePointDrag` moves the point by `(pointer - origin cursor)`, so the first move jumps by the gap between the stale cursor
and the press. Mouse drag in the sketchers came with `13d417b4` (28 Oct); its check was of a line's end point, where the gap
can be small.

**Build:** the mouse grab passes the press point; the drag's origin is the press point (the grabbed point's own position stays
its start). Check the 2D canvas's mouse drag (`sketch_canvas.dart`) and the line and text-resize drags the same way, and the
touch drag mode (which moves the cursor first, so is probably right): say which needed it.

**Done when:** a controller test: with the cursor model far away, a grab at a circle's centre then a move of 1 mm moves the centre
1 mm; the same for a line drag; `sketch_canvas_mouse_drag_test` gains the 2D case if it was affected. Analyze and the whole suite
pass.

**Don't touch:** the drag projector, touch drag mode, `part_screen.dart`.

**Left for later:** nothing.

#### X4. Flutter: Edit Mate on desktop, two highlight flickers (F7, F4, F14; not from the overhaul) (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** X8 (one `part_screen.dart` chunk at a time). Session S6, with
C4-7 and C10-4 (13.1).

**Causes (located; F4 and F14 need a GPU and touch to see):**
- **F7:** a mate's Edit (`_openMateEdit`, `09611f63`, Sep 2026) is a modal `AlertDialog`: its barrier covers the viewport, it
  cannot move and pan / orbit stop. New Mate already docks in the desktop's left pane (`_desktopToolPanelOpen` has `_mateActive`).
- **F4:** `_syncHoverNodeCore` (`part_viewport.dart`, since Jul 2026) draws the hover overlay on a face that is already selected,
  over the selected-face overlay on the same triangles: two coplanar translucent meshes, which flicker as the pointer moves
  (the hover node is rebuilt on every move). Not C4: its tree-hover light is a separate node and not drawn from a viewport hover.
- **F14:** Select Other (`366864a0`, Sep 2026) is a tap then a press-and-hold. The tap selects (painted), the hold's timer undoes
  that toggle (`_fireSelectOther`: `onSelectionToggle(toUndo)`, unpainted), then the sheet opens and its highlight override paints
  the candidate: three paints in a few frames. Not C4 (hover linking is desktop only and off while the Select Other sheet is open).

**Build:**
- **F7:** on the desktop layout, Edit opens in the left pane like New Mate (the same `MatePanel` with its edit state, or a
  panel of its own beside it), non-modal, so the view moves while it is open and the ghost preview stays; the phone keeps its
  dialog or moves to the same panel (say which).
- **F4:** no hover overlay on an entity that is selected (or draw the hover on top with the selected one under it, if the look is
  better: say which).
- **F14:** the undo of the first tap and the opening of the sheet happen in one frame (pass the entity to undo to
  `onSelectOtherRequested` and let the screen do both in one `setState`), so the selection paint goes straight from the tap's
  pick to the list's candidate.
- **C4-7** (owner, 1 Dec: 13.8 answer 9): hovering a mate row lights the mate's two referenced faces (or edges, vertices), not
  its two components: the references carry sub-shapes; resolve each by its full path (X1's rule) through the same highlight
  builder the selection uses. A mate whose reference is lost lights its component, as today.
- **C10-4** (12.8): the viewport's `onEnter` reports the hit from before the pointer left; report on enter only when the pointer
  is where it left, or drop the stale hit until the first move.

**Done when:** `part_screen_test` (desktop): hovering a mate row lights its two faces (by full path, on the second placement
too) and a lost reference's component; Edit from a mate row's menu opens the panel in the pane with no `ModalBarrier`, the
viewport receives a drag while it is open, Save and Cancel work as the dialog did; `part_viewport_test`: no hover node for a
selected face (or its order); a Select Other test: between the hold firing and the sheet there is no frame with the selection
cleared. Analyze and the whole suite pass.

**Don't touch:** the mate edit's backend calls and its atomic save, the contract, VR.

**Left for later:** the look of F4 and F14 on a device (the owner). C10-4 has no test without a GPU (as C4-5): say so.

#### X5. Flutter: C0, the Phase B follow-up, with F6, F13, F15, F16 (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** X1+X2 (one `part_screen.dart` chunk at a time). Session S4.

**Build:**
- **C0 as 12.6 has it:** 10.8's B5 sheet nits 1-8 (8 optional) and B2's two leftovers, each with its test.
- **F6 (from B3, #406):** `EditAloneStrip` (`assembly_context_strip.dart`), in its strip form (not the pill, which has no
  `Spacer`), puts the name in a `Flexible` and a `Spacer` in the same row, so the two split the free width and the name is cut
  at half of it while "used 2 ×" stays. The name takes all
  the width the count and Done leave (drop the `Spacer`; `Expanded` or `MainAxisAlignment.spaceBetween`); the count is cut last.
- **F15 (from B4, #408):** half height is `maxH * 0.5` of the space the sheet is given
  (`assembly_tree_view.dart` `_sheetFrame`), clamped between peek and full; with a row selected peek is 20 + 48 + 48 + 56 =
  172 dp. On paper half is about twice peek, so the cause is **not confirmed**: first measure the three heights on the phone
  layout at 390 x 844 (what `maxH` really is under the app bar and above the Start button; screenshots at each) and put the
  numbers in the report. Then (owner, 1 Dec: answer 5): "half" becomes two-thirds of the space (or full minus three rows,
  whichever is lower), so the swipe up from peek clearly shows most of the tree.
- **F16 (from B5, #409; owner: answer 6, thin lines):** thin indent guides in the phone sheet, one vertical line per level from a
  parent to its last listed child, drawn under the pinned chain too so a pinned ancestor's line leads into the rows below it. No
  other change to the chain.
- **F13 (owner: answer 4, yes):** the phone's tree button (`feature-tree-fab`, top left) moves into the Start button's
  quick column; the top-left column keeps what is left.

**Done when:** C0's "Done when" (12.6); a view test that a long name with "used 2 ×" in a 360 dp strip keeps more than half the
width; F15: the drag and snap tests with the new half height; F16: a widget test of the guides (a line per level, ending at the last child, continued under the chain);
F13: the quick column has the tree button and the old one is gone. Screenshots at 390 x 844. Analyze and the whole suite pass.

**Don't touch:** the contract, the model's rules, VR.

**Left for later:** 10.8 item 9 stays with the owner.

#### X6. Contract: the root row's name, the default planes first (F1, F8) (DIDSA-CAD)

**Suggested model:** strongest. **Size:** M. **Depends on:** nothing (answers 1 and 2 given). Runs alongside the
`part_screen.dart` chain (it touches none of it). Session S3, with C10-2.

**Build:** spec 3 and spec 13 as 13.2 sets them; `tools/assembly_tree_vectors/` reference, tests and generator
writing **version 4**, `vectors.json` regenerated (never by hand), with cases at least: `Rover <Part 1>`; a document name equal to the Part's name (one name); a generated Part name (the
document name alone); no document name (`part_name`); and a tree rooted at another Part (Edit Alone's target) keeping
`part_name`; under option A, the Origin folder first under a live part with child occurrences and mates, a live part
with no plane features (no Planes folder), Origin and Planes in a filter (`:hidden` on a hidden default plane) and a restore of an
old `K#planes` key. The Flutter model (`client/lib/assembly/assembly_tree_model.dart`) passes v4 with its API kept (the
document name is an optional input; `part_screen.dart` starts passing it in X7). The PR lists every changed case and why.
- **C10-2** (12.8; pre-existing, the model): `setLivePart` keeps the old live row's open folders for a return, but `merge` drops
  them when another row was made live. Remember the switched-away key too (a model test), or correct the doc and say why.

**Done when:** `test_reference.py` passes and fails when `vectors.json` differs from the generator; `flutter test
test/assembly_tree_model_test.dart` passes v4; analyze and the whole suite pass; the manager's review is on the PR and its
important findings fixed.

**Don't touch:** the endpoint, `part_screen.dart`, the view, VR (X11 copies v4).

**Left for later:** VR (X11).

#### X7. Flutter: X6 in the screen, and rename for a new component (F1, F8, F9(a)) (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** X6, X4. Session S7, with C10-1 and C10-5.

**Build:**
- `part_screen.dart` gives the model the document name (`_displayPartName`'s file name, or nothing) only while the tree is
  rooted at the document's root Part (not in Edit Alone or the focus-rooted fallback); the root row reads `Rover <Part 1>`.
- The view draws the Origin folder with the default planes' bar actions unchanged.
- **F9(a)** (owner, 1 Dec: answer 3, yes). Today Rename always sets the placement's `name_override`; the Part and its file keep
  "Component 3" (`_onCreateNewComponentPressed` names the Part and auto-assigns `Component 3.didsa`). For a Part that has
  **never been written** (`_neverWrittenPartIds`) and is placed once, Rename renames the Part and its assigned path (no file to
  move yet; a collision takes a suffix as `_autoAssignPath` does) and clears the override; otherwise it stays a placement name.
  **Rename file...** for saved Parts is #20 (section 6, Phase D), not this chunk.
- **C10-1** (12.8): clear the edit record when a create flow starts, and give Create Plane the "not opened" fallback the other
  branches have. **C10-5** (12.8): opening another feature of the same Part before the last edit's settle has answered leaves a
  false unsaved mark after the second edit's Cancel. A test each.

**Done when:** `part_screen_test`: a document saved as `Rover.didsa` shows `Rover <Part 1>` on the root row (desktop and phone), and Edit Alone on
`Wrist` still shows "Wrist"; the
default planes in their new place with their bar; F9(a) (Rename on a new component, then Save, writes
`<new name>.didsa` and the parent refers to it; Rename on a saved Part still sets the placement name); C10-1's and C10-5's
tests. Analyze and the whole suite pass.

**Don't touch:** the contract (X6 owns it), VR.

#### X8. Flutter: other assembly bodies while sketching in context (F2; not from the overhaul) (DIDSA-CAD `client/`)

**Suggested model:** strongest (the sketcher's viewport and the focus transform). **Size:** M. **Depends on:** X5 (one
`part_screen.dart` chunk at a time). Session S5, after X3.

**Cause (located):** `_openSketch` pushes `SketchScreen` with `bodies: _visibleBodies` and ghost segments from them: the
focused Part's own bodies only. The assembly around it is never passed. In-context editing (Phase 20) and C3's way in from the
tree made this reachable; it was always so.

**Build (owner, 1 Dec: answer 7, view only):** the sketcher's Orbit View draws the other placed instances, as the part screen
does under a focus (faded, in the focused Part's frame, `focusWorldTransformMatrix`), not pickable; the 2D canvas is unchanged.
A switch in the sketcher's view menu hides them. Picking or converting their edges (cross-part references) is not in this chunk.

**Done when:** a sketch screen test: opened from Edit in context on a nested part, its viewport has the other instances, faded,
and a tap on one picks nothing; opened on a part alone, none; the switch hides them. A GUI-harness screenshot if the render
allows. Analyze and the whole suite pass.

**Don't touch:** sketch references and Convert Entities, the backend, VR.

**Left for later:** referencing other parts' geometry from a sketch (a feature of its own, if wanted).

#### X9. Test document: a broken mate three levels down (F10) (DIDSA-CAD)

**Suggested model:** mid-tier. **Size:** S. **Depends on:** nothing. Session S2.

**Build:** a script (`tools/test_documents/broken_mate_deep.py`, run against the backend's in-process app as the backend tests
do) that writes a small project: `Rover` > `Arm` (sub-assembly) > `Wrist` (sub-assembly) > two parts with a coincident mate in
`Wrist`, stored with one part moved off it, so the mate's status is `broken` (`mate_status.py`: beyond tolerance at the stored
poses), plus one `ok` mate at each level so the folders show both. Written as the files the client opens (one `.didsa` per Part,
relative `external_ref`s, as Save All writes them: read `docs/save-project-overhaul-scope.md`), into
`docs/assembly-tree/test-documents/broken-mate-3-deep/` with a README saying how to copy it to the phone (a project folder or a
server project) and what the check should show. A backend test loads it and asserts the `assembly-tree` answer's rolled-up
`problems` on each level and the `broken` mate in `Wrist`'s listing; the script has a `--check` that fails when the files differ
from what it writes.

**Done when:** the files are in the repo, regenerated by the script, and the backend test passes; the README's steps are
written for the DeX desktop and the phone.

**Don't touch:** the client, the contract.

**Left for later:** the owner runs C2's broken-mate check with it (13.8).

#### X10. (Dissolved, 1 Dec)

Its items moved to the code they share (13.1): C10-2 to X6, C4-7 and C10-4 to X4, C10-1 and C10-5 to X7. C5-1, C5-2 and C10-3
are closed (owner, 1 Dec: 13.8 answer 8): the flyout works with tools (F12) and no stylus case came up.

#### X11. VR: vectors v4, the root's name, the default planes, the BUILD and feature nits (DIDSA-VR)

**Suggested model:** strongest (the v2 to v4 jump). **Size:** M-L. **Depends on:** X6. Session S8.

**Build:**
- Copy vectors v4 to `tests/fixtures/assembly_tree_vectors.json`. VR is on **version 2** (`tests/occurrence_tree_model.gd` checks
  `version == 2`; `SKIPPED_KINDS` is empty), so it jumps over v3 as well, which brought: the `level_folders`,
  `level_folders_filter` and `level_folders_restore` kinds (VR's Mates folders are Phase D, answer 8: skip them by name), the
  `mate_names` and `pattern_names` kinds (implement them if cheap, else skip by name and say so), and **13 version 2 cases whose
  expectations C1 changed** (listed in #412: an open assembly row's bubble moves to its folder, and the item order lost > held >
  broken > near). Those 13 must pass, which may need model changes of their own; list each in the report. The test's final check
  requires `skipped == 0`: relax it to the named kinds only, and keep the count checks per kind.
- `occurrence_tree_model.gd` implements 13.2: the root's `document_name` (the opened file's name; `main.gd` knows
  it), as `Rover <Part 1>` by spec 3, for the World and Table PARTS trees only (a room's tree is rooted at the room's Part and keeps `part_name`), and the
  default planes' new place on the BUILD tab.
- 12.8's VR nits: **C8-1** (body ids `ex#10` tie-break numerically), **C8-2** (a body whose feature is not listed), **C8-3**
  (a folder press while a feature is selected), **C9-1** (Table before the features are read waits, `_pending_feature`),
  **C9-2** (a failed feature read retries without closing the row), **C9-3** (`note_part_edited` re-reads only that part's
  rows), **C9-4** (the bar's `sel` read at press time; `:sketches`). C8-4 stays with #17 (Phase D).

**Done when:** every v4 case VR runs passes; a test per nit taken; the render check's BUILD screenshot with the planes' new
place. `tests/ci.sh` clean; tests registered (`tests/run_all.sh`, `tests/README.md`).

**Don't touch:** DIDSA-CAD, the contract.

**Left for later:** the headset checks still owed (13.8). The root stays undimmed as the way to a room (13.8 answer 10): no
change.

### 13.7 Progress

| Chunk (session) | Status | PR | Model used | Notes |
|---|---|---|---|---|
| X1 + X2 (S1): mates under a focus (F9(b)); desktop selection (F11, F5) | merged 2 Dec | #424 | strongest | Not from the overhaul. One PR. Owner: try on DeX (13.8) |
| X3 (S5) sketch mouse drag (F3) | merged 2 Dec | #427 | Sonnet 5.5 | Not from the overhaul. `beginPointDrag` / `beginLineDrag` take the press point; the Orbit View's mouse grab and touch drag mode pass it. Not run on a device |
| X4 (S6) Edit Mate, flickers (F7, F4, F14), C4-7, C10-4 | merged 2 Dec | #431 | Sonnet 5.5 | Not from the overhaul. Edit Mate docks in the desktop pane (the phone keeps its dialog); no pointer hover on a selected entity (the selected look wins); Select Other's undo and list in one update; a mate row lights its two faces; a re-entered pointer drops a stale hover hit; takes X1+X2's nits (13.8). `/code-review high`: 3 important (fixed), 3 nits; medium on the fix commit: 2 important (fixed), 2 nits (fixed); the rest in 13.8. No GPU or device: the three looks (F4, F14, C4-7) and C10-4 are not seen |
| X5 (S4) C0 + F6, F13, F15, F16 | merged 2 Dec | #429 | Sonnet 5.5 | Replaces C0 (12.6). `/code-review high`: 0 important, 5 nits (13.8); no fix commits, so no medium round. Not run on a device |
| X6 (S3) contract (F1, F8), C10-2 | merged 2 Dec | #426 | Sonnet 5.5 | Vectors v4, spec 3 and 13; Flutter model passes v4; C10-2 done (model test). Manager review done (2 Dec): 2 important fixed, nits X6-6, X6-7 |
| X7 (S7) X6 in the screen, rename for a new component (F1, F8, F9(a)), C10-1, C10-5 | merged 2 Dec | #432 | Sonnet 5.5 | The root row reads `Rover <Part 1>` while the tree is the document root Part's (`_treeDocumentName`, from the tree itself, set on every build so a Save As follows); strips use the same label; Origin has its own icon (`Icons.open_with`) and count, the planes' bar is unchanged; Rename on a never-written, once-placed component renames the Part and the path its first Save writes and clears the placement name (a saved Part is as before); C10-1 (Create Plane's "not opened" fallback; a create flow clears a stale edit record); C10-5 (a new edit of the Part inherits the pending settle's before); X6-2 to X6-5, X6-7 done. `/code-review high`: 0 important, 5 nits (3 fixed in the fix commit); medium on it: 2 important (carried, 13.8: both are about when a ribbon create flow under an open edit panel keeps the edit's record), 4 nits. No GPU or device: the root label, the Origin icon and Rename are not seen |
| X8 (S5) bodies while sketching (F2) | merged 2 Dec | #430 | Sonnet 5.5 | Not from the overhaul. The sketcher draws the other placed instances faded and not pickable, in the focused part's frame; View menu switch "Other components"; takes X3's nits (a)-(c). No GPU: the render and the real fade are not seen |
| X9 (S2) test document (F10) | merged 2 Dec | #425 | not recorded | Lets the owner finish C2's check. `tools/test_documents/broken_mate_deep.py`, `docs/assembly-tree/test-documents/broken-mate-3-deep/`, `backend/tests/test_broken_mate_deep_document.py` |
| X10 | dissolved | | | Items moved to X4, X6, X7; C5-1, C5-2, C10-3 closed |
| X11 (S8) VR | merged 2 Dec | DIDSA-VR #110 | not recorded | Vectors v4 (145 cases, from v2), the root's name (`Rover <Part 1>`; World and Table PARTS trees only), the Origin folder first on the live part; level folders (Mates / Patterns) drawn as labelled rows that do not open (their items stay Phase D); C8-1 to C8-3 and C9-1 to C9-4 done. Its report has no Review line (13.4). Headset and live backend not checked |

### 13.8 Hand-off

**Investigation done (1 Dec 2026).** Findings located and placed; results in the findings file's section 4.

**State (2 Dec 2026): section 13 complete.** Every chunk is merged: X1 + X2 (#424), X3 (#427), X4 (#431), X5 (#429), X6 (#426),
X7 (#432), X8 (#430), X9 (#425), X11 (DIDSA-VR #110); X10 was dissolved. Every finding but F12 (a pass) is fixed in code; each
still needs the owner's device check (below), since no chunk could run DeX, a phone, a GPU or the headset. In flight: nothing.

**Next:** (1) the owner's device checks below; what they find goes to one follow-up (as C0 was for Phase B), with the carried items
it touches. (2) Phase D (section 7: #16, #17, #18, #20, VR T3 with VR's Mates folder items and laser hover): its briefs are
section 14 (written 2 Dec). The two can run side by side: Phase D is mostly backend work.

**For the next `part_screen.dart` chunk:** X7 (a), which X7's medium review marked important and carried (no known path leaves a
stale edit record today; a dedicated "edit panel open" flag in place of `_anyToolSessionActive` in `_runFeatureAction` settles it,
with a test that asserts the panel's state after a ribbon tap). Then X7 (b)-(g), X4 (a)-(e) and X8 (a)-(d) as their entries say.

**Carried nits placed (2 Dec):** X3's (a)-(c) went to **X8** (done there). X1+X2's went to **X4** (the
viewport and pick code): the mode cue for a mouse, the pattern direction pick under a focus, the stale Width ghost when the focus
moves, `_pickScopeFace` and the Width parallel check sending an unrebased path; the `_anyToolSessionActive` / `_anyToolPanelOpen`
overlap was X4's to tidy or leave (the X1+X2 entry below says what X4 did with each). X6-2 to X6-5 and X6-7 are **X7**'s, as marked. X9's three stay carried (a CI step for the
document copies; the OCCT face order on arm64; the two `compose` copies): none blocks the owner's C2 check.

**Not verified by the investigation:** nothing was run on DeX, a phone, a GPU or the headset. F9(b) was reproduced (client probe
and backend test). F11 was reproduced at the state level (the desktop opens in orbit mode and Move/Rotate leaves it there, with
no button); the pointer behaviour in orbit mode is from reading `part_viewport.dart`, consistent with every symptom. F3, F4, F6,
F7, F14 and F15 are located by reading. F2, F8, F9(a), F13 and F16 are design requests. The probe tests were not committed (X1
and X2 write the real ones).

**Owner's answers (1 Dec 2026):**
1. *F1.* The root row reads "Filename <Partname>" (`Rover <Part 1>`) when the tree is rooted at the document's root Part: spec 3
   (13.2), X6, X7, X11.
2. *F8.* Option A: an **Origin** folder first with the three default planes; plane features stay in Planes below (13.2).
3. *F9(a).* Yes: Rename on a never-saved component renames the Part and its file-to-be (X7). **Rename file...** for saved Parts is
   added to the plan as #20 (section 6, Phase D).
4. *F13.* Yes: the phone's tree button moves into the quick column (X5).
5. *F15.* As recommended: X5 measures first, then half becomes two-thirds of the space.
6. *F16.* Thin lines (indent guides); no tint on the chain (X5).
7. *F2.* View only: faded, not pickable, a switch to hide them (X8).
8. *C5-1, C5-2, C10-3.* Closed.
9. *C4-7.* Yes, in the tree overhaul: hover lights a mate's two faces (X4).
10. *Check 10.* The root stays undimmed as the way to a room.
11. *Sessions.* Group chunks into sessions to save tokens: 13.1's table.

**X6 (S3) done, in review (2 Dec 2026).** Spec 3 (the root row's name, `document_name`) and spec 13 (an **Origin** folder first) are in, vectors are **version 4**
(145 cases: 16 changed, 20 new), and the Flutter model passes them with its API kept (`AssemblyTreeModel.documentName` is the optional input,
null by default; `rootLabel`). `part_screen.dart` still shows `_part?.name`; X7 passes the document name. VR keeps v2 until X11 copies v4.
The model's `AssemblyRowKind` gained `originFolder`, so the three exhaustive switches in `part_screen.dart` and the icon switch in
`assembly_tree_view.dart` got one `case AssemblyRowKind.originFolder:` line each (the compiler requires it; nothing else changed in either).
C10-2 is **done** (`merge` and a same-row refresh now keep the folders of a row that was live; a model test).
**Changed v3 cases** (all live-part kinds: the Origin folder is listed first, the default planes moved under it, Planes lists only the
plane features and only when there are some, an old `#planes` key is dropped): `live_part_alone_collapsed`, `live_part_alone_folders_open`,
`live_part_alone_empty_folders`, `live_part_every_feature_state`, `live_part_plane_feature_named_xy`, `live_part_three_levels_down`,
`live_part_three_levels_down_folders_open`, `live_part_leaf_four_deep`, `live_part_at_root_of_assembly`, `live_part_assembly_with_mates`,
`live_filter_default_plane`, `live_filter_plane_feature_twice`, `live_filter_features`, `live_filter_hidden`, `live_filter_empty_query`,
`live_restore_folder_key_and_feature_key`. No case without a live part changed. New: kind `root_name` (the `rows` inputs plus an optional
`document_name`), ten `root_name_*` cases (kinds `root_name`, `filter`, `live_part`; one has spaces around `part_name`) and ten `live_origin_*`, `live_filter_*` and
`live_restore_*` cases (`generate.py --changed <v3 file>` lists the changed ones).
**For X7:** pass `documentName` only for a tree rooted at the document's root Part (not Edit Alone's, the focus-rooted fallback or a part opened
from inside an assembly); `_treeRootDisplayName` and the title; the view's Origin folder row (icon, counts) and the Origin / Planes taps. **For X11:**
copy v4; `origin_folder`, `root_name` and the optional `document_name`.

**Nits carried:** (each chunk adds its own here, with the chunk it is for)
- X8: (a) hiding the reference body also hides the context (the viewport's `bodiesHidden`), while the "Other components" switch still reads on. (b) The context's edges are not faded (as under a focus). (c) A document root's own sketch gets no context (the root has no focus path); showing it would need the instances at an identity frame. (d) `_sketchContextInstances` recomputes on every ping before the equality check reuses the list; cache on the mesh and focus identities if a large assembly shows it.
- *X7* (high and medium review; each a nit unless marked): (a) **carried, marked important by the medium review:** `_runFeatureAction` clears a stale edit record only when no tool session is active (`_anyToolSessionActive`), so a ribbon create flow started under an open edit panel keeps the edit's record and its end may consume it, and a stuck tool flag would keep a stale one. No known path leaves a stale record now (Create Plane's fallback was the one); a dedicated "edit panel open" flag would settle both. The test cannot tell the guard from none (the panel's state after the ribbon tap is not asserted). (b) C10-5's reuse needs the settling edit to be the one just before (`settle.gen == gen - 1`): a begin that aborted in between bumps the gen and the new edit then starts without a before (the mark stays, never lost). (c) The Rename branch for a never-written Part: `setState` after the path scan has no `mounted` check, and only `StorageException` is caught; its storage-error message has no test. (d) X6-7's prune runs when the live part is set with a folder's data not yet loaded, as the same-row refresh already does; if a reload sets it empty first, an open folder closes. (e) A path in a folder: a never-written Part with a folder in its path keeps the folder, but the collision check lists the root only. (f) The strips' root name is the root row's label (`Rover <Part 1>`); in Edit Alone the label comes from `_part?.name`, the document root Part's, as before (pre-existing). (g) C10-1's clear is not tested directly (no known stale record to make).
- *X4* (high and medium review): (a) a body hidden inside a placed instance, with the instance itself shown, may be lit by a mate row's hover (the tree
  hover checks the instance's `hidden` and, for the live part's own entities, the body's; not a placed instance's body-level hidden state; C4-7). (b) Other
  tool openers do not refuse over an open Edit Mate panel (as none does over New Mate); the panel ends as a Cancel instead (`_syncMateEdit`: another tool
  opens, the focus moves, or the mate is gone for this focus's list). The focus and mate-gone clauses have no test, and nor has the medium review's
  fix that an Edit ended while New Mate is open leaves New Mate's preview token and ghost alone (a frame's order stops a widget test reaching it).
  (c) "a New Mate left open while the focus moves out gets its preview back" passes with and without the post-refresh call (another path previews
  again once the tree has loaded); the call is kept for the ordering the review described. (d) C10-4's drop is decided by a pure rule
  (`hoverHitSurvivesEnter`, 3 px of slack against the exit event's own position); the viewport's enter / exit wiring has no test without a GPU, as
  C4-5's. (e) F4's skip is tested as a rule and, GPU-gated, in `part_viewport_test` (skipped here); a hovered face of a selected *component* still
  draws its own overlay over the component's tint (not the finding: the selected entity is the component).
- *X1+X2* (placed on X4; each marked, 2 Dec): **(a) mode cue, done for the phone layout with a mouse:** the selection border, the Start button's badge and
  the Orbit / Select button follow what the viewport does (`_selectionModeCue`; test "the phone layout with a mouse shows selection mode"). The
  **desktop layout is left as it was** (it follows `_selectionMode`: no button changes the mode there, and the border still comes and goes with the
  picker tools), so a permanent desktop border, or none at all, is still the owner's call. **(b) pattern direction under a focus, done:** the direction is
  read from the focused Part with the focused level's path, and a pick outside the focus is refused with a message (tests "Pattern Component's direction
  pick under a focus ..." and "a direction pick outside the focus is refused"). **(c) stale Width ghost, done:** `_refreshFocusTargetContent` re-runs the
  mate preview when a New Mate is open, so the old picks' ghost goes and the outside-focus message shows at the focus change (test "a Width mate left open
  while the focus moves"). **(d) the Width parallel check, done** (a face outside the focus is said so and nothing is sent; test "a Width pair with a face
  outside the focus"); **`_pickScopeFace`, done in code, no test** (a face outside the focus fails its owner lookup with "it is outside the part being
  edited"; no harness for the Pattern / Mirror scope was built for it). **(e) the `_anyToolSessionActive` / `_anyToolPanelOpen` overlap, left:** the
  empty-click rule uses the first, the pattern panel, a tree picker and now `_mateEditActive`; merging them would touch about 30 call sites for no change in
  behaviour. **Still carried:** the viewport mouse test, the drawer-selected mate edit and the pattern direction pick are untested on a real GPU.
- X3: (a)-(c) **done in X8** (430): (a) the two doc comments reworded; (b) `sketch_screen_assembly_context_test` "a mouse grab hands a point or a line the press point"; (c) `sketch_controller_test` "a Polygon edge grabbed with the cursor far away" and "a Circle centre grabbed with the cursor far away".

- *X11* (DIDSA-VR #110, merged 2 Dec; from its description and `docs/status.md`): the level folders are drawn as labelled rows (count and health) but their
  **items are not read or drawn in VR**, so a folder cannot be opened there (Phase D, owner answer 8); C8-4 stays with #17. C8-1 to C8-3 and C9-1 to C9-4
  are done in it (its status entry lists each). Its report carried no Review line (13.4), so no review result is recorded for it. **Not verified there:**
  the headset (how the Origin folder, the longer root name `Rover <Part 1>` and the level-folder rows read at arm's length), a live backend
  (`e2e_assembly_tree.gd` was not run against vectors v4's answers, which did not change), a real laser press, and the Planes / Origin eyes by hand.
- *X9:* the generator's `--check` is not in CI (it needs the backend's environment, and the backend job's image holds `backend/`
  only), and `backend-verify.yml` runs only on `backend/**`, so the copy-equality test skips in CI and a docs-only change runs
  nothing: the owner's copy can drift from the tested one with CI green. A step on a runner that has `docs/` could compare the
  two folders' bytes (that needs no OCCT); running `--check` still needs the backend's environment. (High review, nit.)
- *X9:* the mates store faces by `index` (Wrist.didsa, in file order: 5, 4, 1, 3), and the face order is not promised across OCCT builds. Whether
  mate resolution falls back to the stored signature when the index no longer matches was not checked; the tests ran in one
  environment only (x86_64), and the backend CI also has an arm64 leg. If a leg fails on the roll-up, regenerate there first.
  (High review, nit.)
- *X9:* `compose` exists twice (the generator's and the test's); both look occurrences up by `external_ref`, not by
  `ref_part_id` as the client does, and neither was compared with the Flutter composer. A stale `ref_part_id` would not fail
  the tests; the shape test does assert it equals the target file's Part id. (High review, nit.)
- **X6-1** (high review, nit): **done** after the manager review: a row made live again drops the open folder keys its new data no longer has
  (`setLivePart`); model test "X6-1: a row made live again drops the open folders its new data no longer has; a folder that fills again starts collapsed".
- **X6-2** (X7): **Done in X7:** the screen passes `documentName` (`_treeDocumentName`); tests "The root row's name (X7, F1)" (desktop and phone, Edit Alone, the strips) and the Save-names-it test.  `AssemblyTreeModel.documentName` is not set by any screen yet (`part_screen.dart` shows `_part?.name`): the root row still reads
  "Part 1" in the app until X7 passes it. Deliberate (X6 does not touch `part_screen.dart`).
- **X6-3** (X7): **Done in X7:** Origin has its own icon and its count; test "X7: Origin has its own look and count...".  the phone sheet and the desktop tree list the default planes under **Origin** now (X6 only updated the tests that tapped
  "Planes"); X7 draws the Origin row's own look and counts.
- **X6-4** (X7; medium review, nit): **Done in X7:** `seededTreeRestore` no longer counts a stored `#planes` (helper test).  `seededTreeRestore` counts a stored `#planes` as waiting while the live part is unset, so a pre-v4 key reads
  as restorable until the live part arrives and then opens nothing (spec 12 says so; no migration to `#origin`). Stop counting it, or prune on arrival.
- **X6-5** (X7; medium review, nit): **Done in X7:** the test asserts the whole ordered list.  `part_screen_test.dart` "the Part lens shows the whole tree..." now checks only that Origin is above the
  components; assert the whole ordered key list as its sibling does.
- **X6-7** (X7; medium review of the fix round, nit): **Done in X7:** a clear then a set of the same row prunes too (model test X6-7).  the X6-1 prune runs when another row was live before; a clear then a set of the same row (`before` null)
  does not prune, so a folder that emptied during the clear can come back open when it refills. Prune there too if it shows.
- **X6-6** (spec, nit): addressed in the manager-review fix round: section 7 item 3 now points to section 13 for the live row's Origin-first order and the
  version 4 note no longer lists section 11 (it has no version 4 change).

**Now in the checklist (3 Dec):** what is still owed here is gathered, with ids, in <https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ> (14.8). The list is kept as the record.

**Owner device checks owed:** after **S1**, X1's part (DeX): Make Focus on a sub-assembly made with Create Component, renamed and saved,
and mate two of its parts (two picks, and Width); the same in Edit Alone and on the second placement. X2's part (DeX): left
click and hover on faces at open, after Move/Rotate (menu and drawer), after Esc, after closing a tool; an empty click clears a
component, a mate row and a plane. After **X9**: C2's broken-mate check with the test document (desktop and phone): copy `docs/assembly-tree/test-documents/broken-mate-3-deep/` as its README says; the README lists what each level's Mates folder and bubble should show. How the apps draw it was not seen by X9 (no DeX, phone or GPU there). At the end:
F3 (drag a circle by its centre and a line's end, Orbit View and 2D), F4 (move the mouse over a selected face: one look, no flicker), F6, F7 (Edit a mate
from its row on DeX: the panel is at the left, the view still pans and orbits while it is open, the ghost follows the fields; on the phone it is still a
dialog), F14 (double-tap and hold on a selected face on a touch screen, no flash of the selection), C4-7 (hover a mate row: its two faces light, on the
second placement too) and C10-4 (leave the viewport with a menu over it, come back elsewhere: no stale light), F15, F16, F13, F1, F8, F9(a), F2 as built;
and from 12.8 still owed: the headset checks for C7, C8 and C9, a methodical pass of B6-B8.1 and C6, and X11's BUILD tab.

## 14. Phase D: implementation briefs

Phase D is section 7's last row: **#16** (drag to reorder and restructure), **#17** (the rollback bar), **#18** (user folders),
**#20** (Rename file...) and **VR T3** (DIDSA-VR `docs/feature-tree-review-2026-11-11.md` R3 and R7: the Mates and Patterns
folders' items in VR, laser hover both ways, the leader line and Frame; 12.8 answer 8). T3's search is already built (B7's
Find). Written 2 Dec 2026, from `main` at `5b518c4` (DIDSA-CAD) and `6400ce8` (DIDSA-VR).

It runs **owner-run** (section 11): no standing manager. A manager session is opened for the contract chunk (D1), for D2 if
the owner says so (14.8, question 6), or when a chunk's rounds stop converging. Where this section says "as 13.x", that
subsection applies with `X` read as `D`.

**What exists already (read 2 Dec).** The backend stores a Part's occurrences in order (`Part.occurrences`; the tree answer
lists them in that order, spec 1) but has no call that reorders them or moves one to another Part, and nothing for folders.
Rollback is client state only: the backend takes `rollback_excluded_feature_ids` on the mesh and face-owner calls
(`router.py` `get_part_mesh`), and a new Feature is always appended (`Part.add_feature`). Flutter engages a rollback only
inside an edit (B4, `_beginRollback` / `_endRollback`); its tree bar's **Roll back to here** button is wired to `null` until
#17 (`part_screen.dart`, "No persistent rollback point exists yet"). VR's design table already has a session-only rollback
point (`table_build.gd` `rollback_to`, every feature after it excluded, as Flutter's), and spec 13 already has the
`rolled_back` feature state. Rename on a **once-placed, saved** Part already renames the Part and moves its file at once
(`StorageService.renameFile`, save-project scope 3.2); placed more than once it sets only the placement's name; a
never-written Part is X7's. VR's model passes vectors v4 with the level folders, but its view draws a Mates / Patterns folder
as a label that does not open (X11).

Chunks are **D1-D9**: **D1-D7 are DIDSA-CAD** (D1 the contract, D2 and D3 the backend, D4-D7 Flutter), **D8-D9 are VR**.

### 14.1 Order, gates and sessions

**Sessions** (as 13.1: grouped to save tokens). Nine chunks run as **five sessions** with **seven PRs**.

| Session | Chunks | PRs | Model | Starts | Why grouped |
|---|---|---|---|---|---|
| S1 | D1 | one, `Tree D1` | strongest | now | The contract (spec 13 and 15, vectors v5, the folders' storage and calls). Manager review (14.5) |
| S2 | D2 + D3 | one, `Tree D2+D3` | strongest | now | Both backend only, both in `router.py` and `models.py`, neither touches the tree rows; one review round |
| S3 | D4 + D5, then D6 | two | strongest | D4+D5 after S1, S2 and S4 merge; D6 when D4+D5 merges | The tree's own actions in `part_screen.dart` and `assembly_tree_view.dart`: folders and the move share the drop targets, and the rollback bar reuses the row drag |
| S4 | D7 | one | mid-tier | now | Needs no backend change, so it goes first in the `part_screen.dart` chain; mostly storage and Save |
| S5 | D8, then D9 | two | mid-tier | D8 now; D9 after D1, S2 and D8 merge | Both VR's tree view; the session reads the VR tree once |
| S6 | D2.1 | one, `Tree D2.1` | mid-tier | now (added 2 Dec) | The manager's check of D2+D3's fix round, made after it merged: one important finding and three nits, backend only |

Not grouped, and why: D1 with D2+D3 (the contract needs a manager review and should not wait on the move's mate rules, or
the other way round); D7 with S3 (D7 can start now, S3 cannot); D8 with anything in DIDSA-CAD (another repo).

```
S1 D1 contract: user folders, the rollback bar row (v5) ────┬──────────────> S3 D4+D5 Flutter folders and move ──> S3 D6 Flutter rollback bar
S2 D2+D3 backend: move occurrences; insert a feature ───────┤                   ^
S4 D7 Flutter Rename file... (now) ─────────────────────────┼───────────────────┘
S5 D8 VR T3 (now) ──────────────────────────────────────────┴──> S5 D9 VR folders, the rollback bar row, v5
```

- A chunk starts only after the chunks it depends on are **merged to `main`**, and starts from `main`.
- **`part_screen.dart` chunks run one at a time,** in this order: D7, D4+D5, D6. D1, D2+D3 touch none of it and run
  alongside. The VR chain runs alongside everything.
- **D1 and D2+D3 run side by side** and share two join items; **whichever merges second** adds them, each with a backend test:
  (a) a moved occurrence leaves its old Part's folders; (b) the move takes an optional `folder_id` in the target level (14.2).
  The section numbers are fixed whichever merges first: D1 writes section 15, D2 section 16 (if D2 merges first, its section 16
  follows section 14 and D1 puts 15 before it).
- **Continuing a session (S3, S5):** once the gate is met, the owner sends the same session the worker prompt with the next
  chunk; the worker restarts its branch from the latest `main` (its earlier PR merged) and opens a new PR. If the context has
  grown long (section 11), start a fresh session instead.
- **The owner's answers are in** (14.8, 2 Dec: every recommendation); nothing waits on a question.
- **First to start:** S1 (D1), S2 (D2+D3), S4 (D7) and S5's D8 together.
- **Owner device checks** at the end of the phase, not per chunk (as 10.8 settled): each worker adds its chunk's check to 14.8.
  D1 and D2+D3 have none.

### 14.2 Contract changes (D1, D2; decided by the owner's answers, 14.8)

After D1 merges, changes go through a manager session, as 9.2 says. **The tree endpoint gains one field** (`folders`); the
rest is new calls. Spec sections are worded for a client author who never reads the backend.

**User folders (#18; spec section 15, new).** Display only: a folder changes nothing in geometry, mates, solving, export or a
bill of materials.

- **Stored** on the Part: `Part.tree_folders`, an ordered list of `{id, name, occurrence_ids}` (ids of that Part's own
  occurrences). Saved in the Part's `.didsa` under `tree_folders`, left out when empty, so an older file and an older client
  see nothing new. An occurrence is in at most one folder of its Part; folders hold **placed components only** (no features,
  mates or other folders: question 3). A Part placed twice shows the same folders under both placements.
- **Calls** (on the Part whose level it is: the root, or an assembly node's `resolved_part_id`): `POST /parts/{part_id}/tree-folders`
  `{name, occurrence_ids}` -> 201 the folder (server id); `PATCH /parts/{part_id}/tree-folders/{folder_id}` `{name?,
  occurrence_ids?}` (the whole member list when given); `DELETE` -> 204 (the members go back to the level). Adding a member
  takes it out of any other folder of that Part. An id that is not one of the Part's occurrences is a 422; a blank name is a
  422 (names are trimmed, at most 80 characters; two folders may share a name). **Deleting an occurrence** takes it out of its
  folder (D1). A moved occurrence: join item (a), 14.1.
- **The tree answer:** the root and every assembly node gain `folders` (`[{id, name, occurrence_ids}]`, the folder order, ids
  in the Part's occurrence order, ids no longer among the Part's occurrences left out); `[]` on part and missing nodes (every
  field is always present, spec 1).
- **Rows** (spec 7, 8, 11, 12 gain lines): kind `folder` (not to be confused with the Mates / Patterns / live folders), key
  `<owner key>#folder:<id>` (the root's `#folder:<id>`), label the name, `count` its members, at the depth of the level's
  children, **placed where its first member is** in sibling order (as a group row is); an **empty** folder is listed after the
  level's children and before its Mates folder. Open, it lists its members at depth + 1 in sibling order. **Grouping** (spec 4)
  runs inside each folder and among the loose children separately: a group never spans a folder's edge. A member's key stays
  its full occurrence path, so selection, reveal and remembered rows keep working; **reveal** (spec 8) adds the folder's key
  (and a group's inside it) for a path whose node is in a folder. State slot, `hidden`, `suppressed` and the collapsed bubble:
  as a group row (spec 4, 6). `expandable` when it has members. **Filter:** a folder matches by its name (users name folders to
  find them), and is listed, with its ancestors, when it or a member matches. **Restore:** folder keys are open keys; a
  folder that is gone drops its key. Under the live part (spec 13) the Origin folder stays first.
- **Vectors version 5:** new kinds `user_folders`, `user_folders_filter`, `user_folders_restore` (spec 7's inputs, the tree
  carrying `folders`). No existing case changes from folders (none has any).

**The rollback bar (#17; spec 13 gains it).**

- **A row,** kind `rollback_bar`, key `K#rollback`, label "Rollback", at the live part's feature depth, listed **whenever the
  live part has at least one feature**: directly before the first feature whose `rolled_back` is true, else after the last
  feature. Not in the Planes folder (build order only), no state, no bubble, cannot open, never an open key, never matches, and
  **not listed while a filter is on**. Clients draw it as a thin bar, not a full row (rule 1). Listed always, not only while
  rolled back, so a desktop pointer has something to grab; the phone uses **Roll back to here** on a feature's bar and **Roll
  forward** on the bar row. The existing `live_part` cases with a feature change (the bar is listed), and a `live_part_filter`
  case only where its query is empty (no filter); restore cases cannot (the bar is never an open key). D1 lists them.
- **What "rolled back" means** (both clients already agree): every feature after the bar in build order is left out of the
  build (`rollback_excluded_feature_ids`), not only its dependants.
- **The bar's place is view state** (question 2): per live Part, remembered per document on the device beside its open rows
  (spec 12), not saved in the file and not sent to the backend except as `rollback_excluded_feature_ids`. Saving, exporting
  and mass properties use the whole part; a client says so while rolled back.
- **A feature made while rolled back** goes in at the bar (question 1): the client sends D3's `insert_before` (the first
  rolled-back feature) with the create call and its previews; the new feature is listed just above the bar, and the bar stays
  where it was relative to the features after it.

**Moving occurrences (#16; spec section 16, new, D2: the backend's rules for a client author; no vectors).**

- **One call** for reorder and restructure: `POST /parts/{part_id}/occurrence-moves?dry_run=` with `{from: [path], to_parent:
  [path], before: <occurrence id> | null}`. `part_id` is **the document's root Part, always** (inside Make Focus or Edit Alone too, so mates above the shown tree are
  seen); `from` the moved occurrence's path from it;
  `to_parent` the path of the target assembly occurrence (`[]`: the root's own level); `before` a sibling in the target level
  (`null`: at the end). Join item (b) adds `folder_id`. `dry_run=true` changes nothing and answers what a real call would do.
- **Same parent: a reorder.** Only the order changes.
- **Another parent: a restructure.** The occurrence leaves its parent Part and joins the target level's Part, **keeping its
  place in the world**: its new transform is the target level's world transform inverted, times its old world transform
  (composed along the two paths from `part_id`). Its id is kept unless the target Part already has it (then a new one, in
  the answer). `fixed`, `hidden`, `color` and `name_override` go with it; `external_ref` is project-relative
  (`moved-files-scope.md` 1) and so unchanged (D2 checks `relative_path.dart` and says).
- **Mates are carried** (owner, section 6: "backend moves that carry mates"): every mate, on any level along the two paths,
  with a reference that goes through the moved occurrence by the `from` placement, is rewritten to the new path; a mate whose
  two references then sit under different levels moves to their lowest common level (a new id), its references re-expressed
  from there. A reference that reaches the moved occurrence through **another placement** of its old parent Part (which loses
  it too) cannot be carried: that mate is **dropped**, and listed. Mates inside the moved occurrence's own Part are untouched.
- **Refused** (422 with a `type`, nothing changed): `occurrence_not_found`; `target_not_assembly` (a part, a missing file, a
  pattern copy); `cycle` (the moved occurrence's Part **is** the target level's Part or places it **at any depth**: this
  covers a target inside the moved occurrence and one placement of a Part dropped onto another placement of the same Part);
  `before_not_in_target` (`before` is not an occurrence of the target level's Part once the moved one is taken out);
  `pattern_member` (the occurrence seeds a component pattern or is one of its copies; a later phase may carry patterns).
  The client checks the cycle first and never sends one (the repo rule: the server must not be the only check). Where the
  tree it holds cannot show it (a truncated or `cycle` node in the moved row's subtree or above the target), the client asks
  the dry run before offering the drop. `before` equal to the moved occurrence's own id, in its own level, is a no-op (200,
  nothing changed).
- **The answer:** the new path and id; the mates rewritten, moved (old and new id and level) and dropped (in full); how many
  placements the tree has of the old parent Part and of the target Part (a Part placed twice changes in both places: question
  4); and `undo`, a snapshot of everything the move changed in each Part it touched (their occurrences with ids, order and
  transforms, their mates with ids, their folders' members). `POST /parts/{part_id}/occurrence-moves/undo` with that snapshot
  puts those Parts back exactly (ids included: a mate that moved level, or an occurrence renamed by a clash, gets its old id
  back), and refuses (409 `stale_undo`) when one of them has changed since the move. Atomic: on any failure nothing changes.
  No re-solve (poses are kept).
- Parts outside the tree that place the old or target Part (other files) are not seen; the client's confirm says the Part
  changes for every file that places it.

**Insert at a point (D3; backend, no spec change beyond spec 13's line above).** Every route that creates a Feature, and the
`coarse-preview` routes, take an optional query parameter `insert_before=<feature id>`: the new feature is checked and built
with that feature and every later one left out (as `rollback_excluded_feature_ids` does), stored just before it, and the later
features rebuilt; a later feature that loses a reference shows `lost_reference` as today, not an error. An id that is not a
feature of the Part is a 422. Without it, nothing changes.

### 14.3 Every worker

As 13.3 (and 12.3, 10.3, 9.3: stale answers dropped with a test, the contract's behaviour kept, screenshots where a render is
possible, the repo's rules), plus:

- **PR title** `Tree D<n>: <summary>`; body as 14.4.
- **Owner-run:** the steps in 14.5 are part of the chunk.
- **Records:** DIDSA-CAD chunks update their 14.7 row and the 14.8 lists in the same PR. VR chunks put that text in their
  report; the next DIDSA-CAD chunk to open a PR copies it in (or the owner does, in a small docs PR).
- **Leftovers:** a chunk that takes items from 13.8 or 14.8 marks each one done (with its test) or carried, by number.
- **Backend chunks** run `python -m pytest tests/ -m "not gears" -n auto` in `backend/` (or the files touched plus the assembly
  and native-format files if the whole suite is too slow here; say which), and keep a native file written before the chunk
  loading unchanged (a test).
- **Edits that change a Part** (a move, a folder, an insert) mark that Part unsaved in the client and are one undo step.

**The worker prompt** (the owner fills in `<repo>` and `<chunk>`):

```
Start from main in <repo>. Follow section 14.6 <chunk> of docs/assembly-tree-overhaul-scope.md (on main in DIDSA-UK/DIDSA-CAD);
reply with the report (14.4) and open the PR. You may commit and push to your session's branch and open the PR. Process
(section 11, owner-run): when written, run /code-review high on the whole PR (origin/main...HEAD, naming the repo and its
worktree path) and fix the important findings; then /code-review medium on your fix commits and fix those; nits go to 14.8.
Update your 14.7 row and the 14.8 lists in the same PR (VR chunks put that text in their report instead). Say what you could
not verify.
```

`<repo>` is `DIDSA-UK/DIDSA-CAD` for D1-D7 and `DIDSA-UK/DIDSA-VR` for D8-D9. `<chunk>` is what 14.1's session table names:
`D2 and D3 (one PR)` for S2, `D4 and D5 (one PR)` then `D6` for S3, and so on. A VR session also reads DIDSA-VR's `CLAUDE.md`
before any code.

### 14.4 Report format

As 12.4 with `Chunk: D<n>`, including its `Review:` and `Records:` lines (X11's report left out `Review:`; keep it).

### 14.5 The owner-run steps (section 11)

As 13.5, with 14.x for 13.x:

1. **Worker:** builds the chunk; `/code-review high` on the whole PR (naming the repo and its worktree path); fixes every
   important finding with a test where it is a bug; `/code-review medium` on its fix commits and fixes those; nits to 14.8;
   updates 14.7 and 14.8 (VR: in the report); replies with 14.4.
2. **Owner:** checks that CI **ran and passed on the PR's head commit**, then merges. For D1 (and D2+D3 if question 6 says
   so), also wait for the manager's review (step 3).
3. **Manager session** (the strongest model): opened for **D1** (spec wording, the reference, the regenerated vectors and the
   list of changed cases) and, by question 6, **D2+D3** (the move's mate rules against a few hand-made assemblies, the refusals,
   atomicity, the undo), or when a chunk's rounds stop converging. It posts its findings on the PR, puts nits in 14.8, says
   "merge", and closes.

### 14.6 The briefs

#### D1. Contract: user folders, the rollback bar row (#18, #17) (DIDSA-CAD)

**Suggested model:** strongest. **Size:** M. **Depends on:** the owner's answers 2 and 3. Session S1.

**Build:**
- **Backend (#18):** `Part.tree_folders` (model, `native_format.py` read and write, left out when empty), the three
  `tree-folders` calls with 14.2's rules, `DELETE .../occurrences/{id}` taking the occurrence out of its folder, the tree
  answer's `folders` (`schemas.py` `AssemblyTreeResponse` / `AssemblyTreeNode`). If D2 is merged first: join items (a) and (b)
  (14.1).
- **Spec:** section 15 (user folders), section 1's `folders` field, and the lines 14.2 lists in sections 4, 6, 7, 8, 11 and 12;
  section 13's rollback bar row and "a feature made while rolled back" (14.2). Worded for a client author.
- **Reference and vectors:** `tools/assembly_tree_vectors/` `reference.py`, `test_reference.py`, `generate.py` writing
  **version 5**, `vectors.json` regenerated (never by hand). Cases at least: a folder with members placed between loose
  children (where it sits); an empty folder (after the children, before Mates); a group of four inside a folder and four more
  outside it (two groups); a folder under a sub-assembly placed twice (two keys); a collapsed folder's bubble from a broken
  member; a folder whose state is a member's `missing`; filter by a folder's name and by a member's name three levels down;
  reveal of a member inside a folder inside a group; restore of a folder key and of a gone folder; the root's folder under
  the live part (Origin still first); the rollback bar at the end, before the first rolled-back feature, before every feature
  (all rolled back), absent with no features and while a filter is on. `generate.py --changed <v4 file>` lists every changed
  case (14.2 says which kinds can change), and the PR says why.
- **Flutter model** (`client/lib/assembly/assembly_tree_model.dart`) passes v5 with its API kept (folders come with the tree
  answer; the `folder` and `rollback_bar` kinds are new `AssemblyRowKind`s, so the exhaustive switches in `part_screen.dart`
  and `assembly_tree_view.dart` get a `case` line each and nothing else, as X6 did); `client/test/assembly_tree_model_test.dart`
  runs the new kinds.

**Done when:** backend tests: the three calls (create, rename, members, delete, a foreign id, a blank name, one folder per
occurrence), a delete taking its occurrence out, the tree answer's `folders` on the root, a nested level and a part (`[]`), a
native round trip and an older file with no `tree_folders`; `test_reference.py` passes and fails when `vectors.json` differs
from the generator; `flutter test test/assembly_tree_model_test.dart` passes every v5 case; `flutter analyze` clean, whole
`flutter test` passes; the vectors workflow is green; the manager's review is on the PR and its important findings fixed.

**Don't touch:** `part_screen.dart` and the view beyond the `case` lines, the move (D2) beyond the join items, DIDSA-VR (D9
copies v5).

**Left for later:** folders of features, nested folders (answer 3; roadmap).

#### D2. Backend: move occurrences, reorder and restructure, carrying mates (#16) (DIDSA-CAD `backend/`)

**Suggested model:** strongest. **Size:** M-L. **Depends on:** the owner's answers 4, 6 and 7. Session S2, one PR with D3.

**Build:**
- `POST /parts/{part_id}/occurrence-moves` with 14.2's request, `dry_run`, refusals, mates rule, answer and `undo` snapshot,
  and `.../occurrence-moves/undo`; both atomic (work on copies; commit only when every step passed). The world-pose rule from the existing transform composition (the one
  `assembly-mesh` walks with); `_check_mate_occurrence_path` and `base_segment` for paths.
- Spec section 16 (14.2's text, worded for a client author: the request, every refusal `type`, the answer's fields, what
  "dropped" means, the "other files" caveat).
- If D1 is merged first: join items (a) and (b) (14.1).

**Done when:** backend tests, each on a small hand-made assembly: a reorder (order only; mates untouched); into a sibling
sub-assembly with a mate to a part that stays (the mate stays on the root, its path rewritten); out of a sub-assembly with a
mate to a part that stays inside (the mate moves up a level, new id, both references re-expressed); out of a sub-assembly
placed twice where a root mate reaches the moved part through the **second** placement (dropped, listed); a move under a
sub-assembly whose part is mated at the root (the root mate rewritten); the world pose kept
under a rotated and translated parent and target (to 1e-9); an id clash in the target (a new id, mates follow it); each
refusal, among them one placement of a Part dropped onto its other placement (`cycle`), a Part placing the target three
levels down (`cycle`), and a `before` from the old level (`before_not_in_target`); `before` equal to the moved id is a no-op;
`dry_run` changes nothing and answers what the real call does; the undo gives back the document exactly (native export equal:
the ids of moved and dropped mates, a clash-renamed occurrence's id and folder members included) and refuses a stale snapshot;
a failure part-way leaves nothing changed. The whole backend suite passes.

**Don't touch:** the client, the solver, the tree endpoint, D1's folders (beyond the join items).

**Left for later:** carrying component patterns (refused now); form a new sub-assembly from rows, dissolve one (question 7);
moving several rows at once.

#### D3. Backend: insert a feature at a point (#17's backend) (DIDSA-CAD `backend/`)

**Suggested model:** strongest. **Size:** M. **Depends on:** the owner's answer 1 (with its other answer, D3 is dropped). Session S2, one PR with D2.

**Build:** 14.2's `insert_before` on every route that adds a Feature to `part.features` and on the `coarse-preview` routes.
Do it in one place if the routes allow (a shared dependency and an index on `Part.add_feature`), not thirty copies; list in the
PR every route that takes it and every one that does not, and why (an import, an AI plan step). The build-and-check runs with
`insert_before` and every later feature excluded, as `get_part_mesh` excludes `rollback_excluded_feature_ids` and as an edit of
a middle feature (B4) builds; then the later features rebuild. Recompute order (`graph.py`: the list order breaks ties) puts
the new feature at its place.

**Done when:** backend tests: an extrude on a face of a body that a later fillet rounds, inserted before the fillet (built
against the unrounded face, stored before it; the fillet rebuilds or shows its lost reference, not an error); a sketch on a
face inserted before the feature that made a later face; a coarse preview with `insert_before`; an unknown id (422); without
the parameter every existing create test unchanged. The whole backend suite passes.

**Don't touch:** the client, D2's code, the feature schemas beyond the parameter.

**Left for later:** reordering existing features by drag (a later phase; `graph.py`'s dependants would check it).

#### D2.1. Backend: a move's undo survives a re-validated signature; D2-4, D2-7 to D2-9 (DIDSA-CAD `backend/`)

**Suggested model:** mid-tier. **Size:** S. **Depends on:** D2+D3 (merged). Session S6; runs alongside everything (backend only).

**Why:** #436 merged before the manager's `/code-review medium` on its fix round had been read. That check found one important bug
left (section 11: an important finding after a merge becomes a `<chunk>.1`).

**Build:**
- **The undo after a geometry drift** (important). `_same_reference` (`occurrence_moves.py`) lets a signed reference's index change
  but not its signature. `refresh_mate_references` (`subshape_identity.py`) also stores a **new signature at the same index** when the
  face moved but the topology did not (an extrude's depth edited in a child Part). So a mates listing after the move makes the undo
  answer 409 `stale_undo`, though nothing in the assembly changed. Accept what a re-validation stores whichever of index and signature it
  changed, and still refuse a re-pick: re-validate the `after` reference against the current geometry and compare that with now, or
  check that `now`'s signature is the one `measure_signature` gives at `now`'s index (say which, and why it cannot pass a re-pick).
- **D2-4:** the undo route applies `not_root` as the move does.
- **D2-7** (nit): the insert stand-in (`feature_insert.py`) is a shallow `dataclasses.replace`, so a route's in-place change to a shared
  container (`body_appearances.setdefault`, `hidden_feature_ids`, `face_appearances.append`) reaches the real Part during the route and
  stays if the route fails. Copy the mutable containers the routes change, or narrow the docstring and spec 13 to `features` only.
- **D2-8** (nit): `_signature_from_dict` still reads `valence` with `int()`, so a `3.5` in an undo is cut, not refused (`invalid_undo`).
  Use `_whole_int` there and on the other `int(` reads that assembly-state parsing reaches.
- **D2-9** (nit): `jobs.py`'s comment on `append_feature` still describes the removed hold-back; say what the splice lock does.

**Done when:** backend tests: a child Part's extrude depth edited (same topology), a move, `GET .../mates` (which stores the new
signature), then the undo succeeds; a re-pick of the reference after the move still gives 409 `stale_undo`; the undo with another
`part_id` than the root refused (`not_root`); a route that fails at the bar leaves the real Part's appearances unchanged (if D2-7 is done
by copying); `valence: 3.5` refused. The whole backend suite passes.

**Don't touch:** the client, the contract beyond spec 13's and 16's lines these items need.

#### D4. Flutter: user folders in the tree (#18) (DIDSA-CAD `client/`)

**Suggested model:** strongest (`part_screen.dart`). **Size:** M. **Depends on:** D1, D7 (one `part_screen.dart` chunk at a
time). Session S3, one PR with D5.

**Build:**
- The view draws `folder` rows (a folder icon, name, count, the bubble collapsed), open and closed like any row and remembered.
- Actions, on the phone bar's More and in the desktop menu: on an occurrence row, **Move to folder...** (its level's folders,
  **New folder...**, **No folder**); on a folder row, **Rename** and **Delete** (says the components stay); on an assembly or
  the root row, **New folder**. They call D1's calls on the level's Part (`resolved_part_id`, or the root); a Part placed more
  than once says its folders show under every placement ("used N x").
- One undo step each; the undo of an occurrence delete puts it back in its folder.
- The owner Part is marked unsaved; stale tree answers after a folder edit are dropped.

**Done when:** `part_screen_test` "Assembly tree": New folder from an occurrence row (desktop and 390 x 844), then the row
under it; Move to folder and No folder; Rename and Delete (members back in their places); a folder under a sub-assembly
placed twice listed under both; undo of each; a deleted occurrence's undo back in its folder; `:errors` finding a broken part
inside a collapsed folder. Desktop and 390 x 844 screenshots. Analyze and the whole suite pass.

**Don't touch:** the contract, the model's rules, the backend, VR.

#### D5. Flutter: drag to reorder and restructure; Move to... on the phone (#16) (DIDSA-CAD `client/`)

**Suggested model:** strongest. **Size:** M-L. **Depends on:** D2, D4 (same PR). Session S3.

**Build:**
- **Desktop drag** of an occurrence row (not the root, a group, a folder, a missing row or a pattern copy). Drop between two
  rows of one level: reorder (`before`). Drop on an assembly row or the root row: into that level, at the end. Drop on a user
  folder row: into that folder (with join item (b) when across levels). A closed row opens after a 600 ms hover; the list
  scrolls near its edges; an invalid drop shows its reason under the pointer (a cycle, checked from the tree before any call,
  and by the dry run where the tree is truncated: 14.2; a pattern member; a part row; a missing file) and sends nothing.
- **Phone** (and the desktop menu): **Move up**, **Move down** (reorder within the level) and **Move to...** (a sheet listing
  the tree's assembly levels, indented, the invalid ones greyed with their reason; then the level's folders when it has any).
- **Across levels**, a `dry_run` first: when it moves or drops a mate, or the old or target Part is placed more than once in the
  tree, a confirm lists that ("Changes Arm everywhere it is placed (used 3 x); 1 mate is dropped: Coincident 2") and says that
  other files placing those Parts change too; else the move goes at once. A reorder needs no confirm.
- After the move: the moved row selected and revealed at its new path, the Parts marked unsaved, one undo step (the answer's
  `undo`, sent to `.../occurrence-moves/undo`). Inside Make Focus and Edit Alone the call still names the **document's root
  Part** and full paths (the focus path put in front of the shown tree's paths), so mates above the focus are carried.

**Done when:** `part_screen_test` "Assembly tree": a desktop drag reordering two rows (the call's `before`, the new order); a
drag into a sub-assembly that carries a mate (no confirm when nothing is dropped or shared); a drag out of a sub-assembly
placed twice (the confirm lists "used 2 x" and the dropped mate; Cancel sends nothing); a drop onto its own descendant refused
with no call, and one placement of a sub-assembly onto its other placement refused the same way; a drop whose cycle lies below
a truncated node asks the dry run and shows its reason; under Make Focus, a move sends the document root and full paths; a drop
onto a folder row; the phone's Move up and Move to... (390 x 844); undo restoring the order, the level
and a dropped mate; a late tree answer from before the move dropped. Desktop and 390 x 844 screenshots. Analyze and the whole
suite pass.

**Don't touch:** the contract, the backend, VR.

**Left for later:** dragging several rows, a folder or a group; forming or dissolving a sub-assembly (question 7).

#### D6. Flutter: the rollback bar (#17), with X7's carried nits (DIDSA-CAD `client/`)

**Suggested model:** strongest (`part_screen.dart`'s edit and create flows). **Size:** M. **Depends on:** D1, D3, D4+D5.
Session S3, after D4+D5.

**Build:**
- The `rollback_bar` row drawn as a thin bar. **Desktop:** drag it between feature rows (D5's row drag) to set the rollback
  point; double-click it to roll forward. **Phone and menus:** the feature bar's **Roll back to here** (today's `null` button)
  and **Roll forward** on the bar row.
- The point per live Part, remembered per document with the open rows (14.2); the rolled-back features dimmed (spec 13's
  `rolled_back`, already drawn) and left out of the build through the existing `_rollbackExcludedFeatureIds`. An edit of a
  feature above the bar works as today (B4) and leaves the bar where it was; an edit of a rolled-back feature opens with the
  build up to it, and the bar comes back after.
- **Creating while rolled back:** every create call and its previews send `insert_before` (D3); the new feature's row lands just
  above the bar; picks are made on the rolled-back geometry (as an edit's are).
- While rolled back the screen says so (a strip under the tree header: "Rolled back: 3 features skipped [Roll forward]"); Save
  saves the whole part; exports and mass properties use the whole part and say so.
- **X7 (a)-(g)** (13.8), first **(a)**: a dedicated "edit panel open" flag in place of `_anyToolSessionActive` in
  `_runFeatureAction`, with a test that asserts the panel's state after a ribbon tap; (b)-(g) done or carried, by letter.

**Done when:** `part_screen_test` "Build tree": Roll back to here on the phone (390 x 844) and a desktop drag of the bar
(the excluded ids sent with the mesh call, the rows dimmed, the strip shown); Roll forward; the point restored on reopening the
document; an extrude made while rolled back sends `insert_before` and lands above the bar; an edit of a rolled-back feature
and the bar back after; a late mesh answer from before a bar move dropped; X7 (a)'s test and one per nit taken. Desktop and
390 x 844 screenshots. Analyze and the whole suite pass.

**Don't touch:** the contract, the backend, VR.

**Left for later:** reordering features by drag; the rollback point saved in the file (question 2's other option).

#### D7. Flutter: Rename file... (#20) (DIDSA-CAD `client/`)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** the owner's answer 5. First in the `part_screen.dart` chain.
Session S4.

**Build:**
- **Rename file...** in a row's More (phone) and the desktop menu, on a placed Part that has a file (`_relativePathByPartId`
  has it; not missing, not a pattern copy, not never written: X7's Rename covers that) and on the root row (the document's own
  file). A dialog with the file name (its extension kept), "used N x" when the Part is placed more than once (every placement
  without its own name shows the new name), and the files it will also update (question 5).
- On confirm: the Part's name (`updatePart`), the new path in `_relativePathByPartId`, the Part and every Part that places it
  marked unsaved. On the next **Save / Save All**: the file is moved (`StorageService.renameFile`, local, SAF, iOS and server
  projects through the routing service), the parents written with the new `external_ref` (`stampExternalRefs`), and the other
  files in the project folder that place it (by `ref_part_id` or the old path, from `project_file_index.dart`) rewritten in the
  same Save. A name already taken in that folder, on disk **or by another Rename file... waiting for the same Save**, is refused in
  the dialog (no suffix: the user chose it). Save moves the waiting files in two steps (each to a temporary name, then to its
  new name), so two files can swap names.
- The existing Rename keeps its behaviour (a once-placed saved Part's file moves at once); its dialog points to Rename file...
  when the Part is placed more than once.
- If a Save stops part-way, the moved-files rule (step 2, by id) still finds the file; the report says what a test showed.

**Done when:** `part_screen_test`: Rename file... on a Part placed twice, then Save writes `<new>.didsa`, removes the old file
and both placements' parent refers to it; on the root row (the title follows); a name already taken refused; another file in
the project folder that places the Part rewritten in the same Save; a second rename to a name waiting for the same Save
refused; two files swapping names in one Save; a server project through the fake remote storage; cancel
changes nothing. Analyze and the whole suite pass.

**Don't touch:** the backend, the contract, VR.

**Left for later:** VR's Rename file... (section 6: "VR to follow"; not in Phase D).

#### D8. VR T3: the level folders' items, laser hover, the leader line and Frame (#7, #12 in VR; R3, R7) (DIDSA-VR)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** nothing (VR passes v4, whose level folders it already lists).
Session S5.

**Build:**
- **Mates and Patterns folders open** in the World, Table PARTS and Room trees: on first open, `GET /parts/{owner}/mates` and
  `/component-patterns` for the level's `resolved_part_id`, once per Part per tree answer, stale answers dropped; the items go to
  the model as spec 14 says (VR's model already lists them); item rows with spec 14's label and state. `:mates` finds fetched
  mates and the status line says when some levels are not fetched yet.
- **A mate row** selects and lights the mate (`mates_tool.highlight_mate` on the scope's own level; another level's by full path
  under that placement, `highlight_for` with the placement's nodes). Its bar: on the scope's own level (World: the root Part;
  Room: the room's Part) **Delete** (two presses, as the tool's); on another level **Room** (open that level's room to edit),
  VR's form of Flutter's "Focus here to edit" (12.8 answer 4). **A pattern row** selects and lights its copies; no edits.
- **Laser hover (#12):** the laser on a row lights its part(s) with a light-only overlay (not the selection; a group or folder its
  members, a mate row its two parts); the laser on a part in the world marks its row, or the nearest listed ancestor, and never
  opens, scrolls or selects. Throttled; off while a grip is held or a tool owns the laser.
- **Leader line (R3):** on a tree selection whose part is outside the view or more than 3 m away, a thin line from the row's edge
  to the part for 2 s, fading. **Frame** in the bar (any row with nodes): moves you so the selection fills the view at a comfortable
  distance, with the comfort vignette (as `session_navigation.gd`'s jump); inside a room, within the room.

**Done when:** headless tests: a nested level's Mates folder fetches once (a sub-assembly placed twice shares it) and lists a
broken mate red; a late answer for another document dropped; a mate row lights the second placement's parts only; Delete on the
scope's level and Room on another level; a row hover lights and clears without selecting, a part hover marks a collapsed
row's ancestor; the leader line made for a far selection and not for a near one, and gone after 2 s; Frame moves the rig (the
target in front, within the distance). Render-check screenshots: an open Mates folder, a leader line. `tests/ci.sh` clean;
tests registered (`tests/run_all.sh`, `tests/README.md`).

**Don't touch:** the contract, the vectors, DIDSA-CAD.

**Left for later:** editing a mate from its row (as Flutter: no edits in place).

#### D9. VR: vectors v5, user folders, the rollback bar row (#18, #17 in VR) (DIDSA-VR)

**Suggested model:** mid-tier. **Size:** M. **Depends on:** D1, D3, D8. Session S5, after D8.

**Build:**
- Copy vectors v5 to `tests/fixtures/assembly_tree_vectors.json`; `occurrence_tree_model.gd` implements spec 15 and spec 13's
  rollback bar; the per-kind counts in `tests/occurrence_tree_model.gd` updated, nothing skipped.
- **User folders** drawn in the World, Table PARTS and Room trees; bar actions as D4's (Move to folder, New folder, Rename with
  the popup keyboard, Delete), on D1's calls, one undo step each.
- **The BUILD tab's rollback bar row** (C8-4) at the table's `rollback_to`; Roll back to here and Roll forward stay in the bar (no
  drag in VR). A feature made on the table while rolled back is inserted at the bar (`insert_before`, D3); say what VR did before
  (it appended).

**Done when:** every v5 case passes; headless tests: a folder listed and opened in each scope, Move to folder and Delete (members
back), the rollback bar row placed by `rollback_to`, a feature made while rolled back sent with `insert_before`. Render-check
screenshots of a folder and the BUILD tab's bar. `tests/ci.sh` clean; tests registered.

**Don't touch:** the contract, DIDSA-CAD.

**Left for later:** drag and Move to... in VR (#16 is Flutter's in Phase D); Rename file... in VR.

### 14.7 Progress

| Chunk (session) | Status | PR | Model used | Notes |
|---|---|---|---|---|
| D1 (S1) contract: user folders, rollback bar row, v5 | merged (2 Dec) | #435 | strongest | Spec 15 (new) and 13's bar; vectors v5 (173 cases; changed: the 15 cases listing an open live row with a feature, and `live_filter_empty_query`); backend `Part.tree_folders`, the three calls, the delete cascade, the answer's `folders`; Flutter model passes v5 (the view and `part_screen.dart`: `case` lines only). Adds a fourth kind, `user_folders_reveal`. D2 not merged: join items (a), (b) left to D2. Review: high 5 important + 2 nits, medium 1 important + 2 more; fixed, the rest D1-1 to D1-4 (14.8). Manager review: 2 important fixed (undo keeps the folder: `folder_id`, the app's side D1-8; a node-capped level keeps its folders), wording 3-5 done, nits D1-5 to D1-7; medium on the fix: D1-8, D1-9 |
| D2 + D3 (S2) backend: move occurrences; insert a feature | merged (2 Dec) | #436 | strongest | Spec 16 (new: `POST /parts/{root}/occurrence-moves?dry_run=` and `.../undo`) and spec 13's `insert_before` (one decorator, `feature_insert.py`: 46 create and coarse-preview routes, the single delete and `ai-plan/validate`; the two job routes refuse it). The move plans on copies of every Part's assembly state and commits only when every step passed; mates carried by the `from` placement, moved to their lowest common level (new id) or dropped; appearance and scene overrides by the same rule (not in the brief); exact undo, digest-checked. Join items (a), (b) done (D1 merged first). Leftovers D1-5, D1-6, D1-9 done. Review: high 4 important + 3 nits, all fixed with tests; medium on the fix: 0 important, 5 nits (D2-1 to D2-5). Manager review: findings 1, 2 and items 3-9 fixed with tests (D2-1 to D2-3 resolved); medium on that fix: 3 important (2 fixed with tests, 1 kept as the manager's rule: D2-6), 2 nits fixed. `api_features` gains `feature.insert_before`, `occurrence_moves` |
| D2.1 (S6) backend: the undo's re-validated signatures, D2-4, D2-7 to D2-9 | merged (2 Dec) | #438 | mid-tier | The undo re-validates `after`'s mate references against the geometry now and accepts a Part equal to the result (`_still_as_left`); a re-pick still 409. D2-4, D2-7 (the stand-in owns copies of every list, dict and set), D2-8, D2-9 done, a test each. Review: high 1 important (the re-validation pass compared overrides and scenes with themselves: fixed, test), 5 nits; medium on the fix: 0 important, 2 nits (D2.1-1 to D2.1-7, 14.8) |
| D4 + D5 (S3) Flutter folders, drag and Move to... | merged (3 Dec) | #440 | strongest | One PR. Folder rows (icon, name, count, open on tap, remembered, hover lights the members); "Move in tree..." on an occurrence's menu (phone More, desktop menu) holds Move up, Move down, Move to... and Move to folder... (New folder..., No folder), so the menu does not grow past the screen; a folder row's menu Rename and Delete; New folder on an assembly or the root row; "used N×" in the folder dialog. Desktop drag (before / into / folder), 600 ms hover opens, edge scroll, the refusal under the pointer (cycle and placements from the tree; a truncated tree asks the dry run). A dry run and a confirm across levels (used N×, mates moved and dropped, a blank target, other files); each edit one undo step (folders by their before and after, moves by `.../undo`); the owner and `changed_part_ids` unsaved; stale tree answers dropped; `occurrence_moves` checked. Make Focus and Edit Alone send the root and full paths. D1-1, D1-2, D1-4, D1-8, D1-9 and D2-6 done. Review: high 7 important + 2 nits, all fixed with tests; medium on the fix: 6 important, fixed with tests, 2 nits (1 fixed; D4+D5-1 to D4+D5-4, 14.8) |
| D6 (S3) Flutter rollback bar, X7 (a)-(g) | merged (3 Dec) | #441 | Sonnet 5.5 | The bar row is a thin line (phone) or a grab line with the label (desktop): drag it (desktop), Roll back to here / Roll forward on a row's menu, double-click the bar to roll forward, a "Rolled back: N features skipped" strip with Roll forward. View state per live Part, remembered per document with the open rows (`AssemblyTreeOpenStore`, 40-document LRU), never saved or marked unsaved. A create (every `<kind>-features` route, sketch, coarse-preview, AI validate, single delete) carries `insert_before` through `InsertBeforeClient`; a backend without `feature.insert_before` rolls forward first; the gear, bevel and chain screens roll forward first (they build their own client). An edit suspends the bar and puts it back after. Stale mesh answers are dropped. X7 (a), (c), (g) done; D1-3 done (the bar is selectable). Screenshots: `docs/assembly-tree/d6-screenshots/`. |
| D7 (S4) Flutter Rename file... | merged (2 Dec) | #439 | mid-tier | First in the `part_screen.dart` chain. Row menu (phone More and desktop menu) and the root row's own menu (long press, right click); the rename waits for Save (`_pendingFileRenames`): Save, Save All and Save As move the file first, in two steps through temporary names when one file takes another's name, then write the Parts at their new paths and rewrite the other files in the folder that place it (`rename_file.dart`). No backend or contract change. Review: high 4 important (all fixed, a test each but the Change Folder one) + 5 nits; medium on the fix: 2 important (1 fixed with a test, 1 not a bug: the referrer stays unsaved, now asserted), 2 nits fixed (D7-1 to D7-4, 14.8) |
| D8 (S5) VR T3 | merged (2 Dec) | DIDSA-VR #111 | Opus 5.5 | Headless and Mesa only; Frame added to every occurrence bar; mate Delete not undoable (as the tablet's) |
| D9 (S5) VR v5, folders, rollback bar row | merged (3 Dec) | DIDSA-VR #112 | Sonnet 5.5 | VR vectors v5, user folders in 3 trees, rollback bar row, `insert_before`. Headless 7046 and render 134 green. Nothing run on a headset or live backend. Review: high 4 important, all fixed with tests; medium 1, fixed (D9-1 to D9-6, 14.8) |

### 14.8 Hand-off

**State (3 Dec 2026): Phase D complete.** Every chunk merged: **D1** (#435), **D2+D3** (#436), **D2.1** (#438), **D7** (#439),
**D4+D5** (#440), **D6** (#441), **D8** (DIDSA-VR #111), **D9** (DIDSA-VR #112). No chunk is left in the phase.

**Done 5 Dec: the device checks were run; their follow-up is section 15.** **Next (as of 3 Dec): the owner's device checks.** Every check still owed, from Phases B, C and D and section 13, is gathered with ids in one
checklist, "Assembly tree: outstanding device checks", <https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ> (private to the owner): **D-1 to D-16** desktop (DeX),
**P-1 to P-12** phone, **H-1 to H-12** headset, **R-1 to R-6** against a real backend or real storage, each with a Result and a
Comments cell. The "owed" lists in 10.8, 12.8, 13.8 and below are kept as the record of what each chunk asked for; the checklist is the one to
work from. The owner takes the filled checklist to a new session, which records the results (as
`docs/assembly-tree/device-check-findings-2026-12.md` did for the first round) and writes **one follow-up chunk** for what fails, with the
carried leftovers below (X4, X7 (b), (d)-(f), X8, X9, C6-2) where the results touch them. That chunk sits outside Phase D.

**Leftovers placed:** X7 (a)-(g) -> **D6** (the edit record and create flows it touches): **(a), (c), (g) done in D6**; (b), (d), (e), (f) carried (below). X4 (a)-(e) and X8 (a)-(d) stay
carried for the device-check follow-up (they are the viewport's and the sketcher's, and mostly need a GPU to see). X9's three
stay carried. C6-2 stays with the headset check. C8-4 (the rollback bar in VR) -> **D9**.

**Owner's answers (2 Dec 2026): every recommendation accepted.** The questions as asked, each answered with its
recommendation (the briefs are written for these; the other options are in `docs/roadmap.md`, "Assembly tree: left for later"):
1. *#17, a feature made while rolled back.* **Answer (recommended): it goes in at the bar** (D3's `insert_before`), as in SOLIDWORKS and
   Fusion; later features rebuild and may show lost references. Other: the bar is for looking only, and making a feature rolls
   forward first (D3 dropped, D6 smaller).
2. *#17, where the bar's place lives.* **Answer (recommended): view state on the device**, remembered per document with the open rows,
   not saved in the file (the backend and VR's table already treat rollback this way). Other: saved in the Part's file, so it
   opens rolled back everywhere (a backend field, and every placement of the Part would show it rolled back).
3. *#18, what a folder holds.* **Answer (recommended): placed components only, one level** (no nested folders, no feature folders).
   Other: feature folders under a part (they must keep build order, which makes them harder) or folders in folders.
4. *#16, moving into or out of a sub-assembly placed more than once.* **Answer (recommended): allowed after a confirm** that says it
   changes every placement and lists the mates carried and dropped. Other: refused while the Part is placed more than once.
5. *#20, the other files.* **Answer (recommended): Rename file... also rewrites the other files in the project folder that place the
   Part, listed in the dialog, in the same Save.** Other: only the open document's files; the others find the file by id next
   time they open (moved-files rule, step 2) and fix it on their own Save.
6. *Process.* **Answer (recommended): a manager review on D2+D3 as on D1**, since a wrong mate rewrite spoils documents quietly. Other:
   the worker's own reviews only (one manager session saved).
7. *Scope.* **Answer (recommended): forming a new sub-assembly from rows and dissolving one stay out of Phase D** (each makes or removes a
   file). Other: add them to D2 and D5 (about M more).

**Decided here (the owner did not object, 2 Dec):** the rollback bar row is listed whenever the live part has a feature (14.2: a desktop pointer
needs something to grab; the phone draws it thin); a user folder matches the filter by its name; Frame moves you, with the comfort
vignette, rather than bringing the part to you; a mate on another level gets **Room** in VR, not Delete.

**Now in the checklist (3 Dec):** what is still owed here is gathered, with ids, in <https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ> (14.8). The list is kept as the record.

**Owner device checks owed:** (each chunk adds its own here)
- D6 (headless widget tests against a fake backend only; screenshots in `docs/assembly-tree/d6-screenshots/` are `flutter test` renders with
  Roboto, not the app build): on a desktop, **drag the bar** up and down the build order: does the grab line read as grabbable, is the
  refusal (a bar inside an open panel, a tool open) readable, does the part redraw at each stop without lag? Double-click the bar rolls
  forward. On a phone: **Roll back to here** from a feature row's menu, the strip's Roll forward, the thin bar at full row height (is it
  tappable and not too faint?). Against a real backend: make an extrude while rolled back (it lands before the bar and later features
  rebuild), delete one, Edit a feature above and below the bar (the bar comes back after the panel), the Quest/other older backend roll-forward
  message, and Export while rolled back (the snackbar says the whole part is exported).
- D4+D5 (headless widget tests against a fake backend only; screenshots in `docs/assembly-tree/d4-d5-screenshots/` are `flutter test`
  renders with Roboto, not the app build): on a desktop, **drag** rows: does the line or the box under the pointer read clearly, does a
  closed row open after a short rest, does the list scroll at its edges at a usable speed, is the refusal under the pointer readable? On a
  phone, **Move in tree...** from the bar's More: Move up, Move down, Move to... (the sheet of levels, greyed with a reason) then a
  folder. Against a real backend: a move across levels with a mate (the confirm's text, the mate after the move and after Undo), a move
  out of a sub-assembly placed twice ("used 2×"), and Save All afterwards writing every changed Part. **Folders:** New folder, Move to
  folder, No folder, Rename, Delete, each undone; delete a component that sits in a folder and undo it (back in its folder and place).
  Against a backend older than D2+D3 (no `occurrence_moves`): no drag and no Move entries, folders refused as the backend refuses them.
- D9 (DIDSA-VR #112, from its report): on the headset, make a folder, move parts in and out, and rename it with the keyboard. Delete a
  part that sits in a folder and undo it, then delete the folder and undo that. Roll the BUILD tab back and create a feature: it should
  land before the first skipped one, and the bar should move below it. Run `e2e_assembly_tree.gd` against a backend with D1 and D3.
- D2.1: none (backend only; nothing calls the move or its undo until D5).
- D7 (headless tests only; no device, no real folder): on a phone and a desktop, **Rename file...** on a placed Part (More, right click) and on
  the root row (long press, right click): is the dialog clear (the name, "Used N×", the other files it will update), do the rows and the title
  show the new name at once, does the unsaved dot show on the Part and the Parts that place it, and after Save All is the file renamed and the
  parent reopened from disk finding it? Also on a real Android (SAF) and an iOS folder (their `renameFile` is not run by any test), on a cloud
  project (the move is one commit; with the store unreachable Save says it could not rename), and two files swapping names in one Save.
- D8 (DIDSA-VR #111, from its report; headless and Mesa only): open a sub-assembly's Mates folder in the World tree and a room's tree, and press a
  mate under the second placement: its faces light there, not under the first. Run the laser over rows: do parts light, does the light go out on
  leaving the panel, does the band mark a closed row when you point at a part? Select a part 5 m away or behind you: is the leader line visible and
  long enough to follow? Frame: is the distance comfortable, is the pulse acceptable, does the window come along well? Inside a room: does Frame
  keep you inside it?
- D2+D3: none (14.1: backend only). Nothing in either app calls the move or `insert_before` until D5 / D6 (and D9 in VR).
- D1: none (14.1). Between D1 and D4 / D6 merging, the Flutter tree draws a user folder (only a hand-edited file or a direct call makes
  one) as a plain row that does nothing, and **every live part with a feature shows a full-height "Rollback" row** after its features
  (or before the first rolled-back one), which does nothing on tap until D6 draws it as a thin bar. Nothing to check; expect it.

**Nits carried:** (each chunk adds its own here, with the chunk it is for)
- **D6-1** (nit): `_openGearScreenForEdit` rolls forward without telling the person (and does nothing when a tool blocks the move). The add-feature
  path shows a snackbar; add one here.
- **D6-2** (nit): the export note appears only when `FilePicker.saveFile` returns a location; on web (it writes the bytes and returns null) no note is shown.
- **D6-3** (nit): "Continue with AI" passes the shared client (`insert_before` on), but the AI screen's own tree does not re-sync the bar on return;
  the next features refresh restores it from the stored point.
- **D6-4** (nit): `InsertBeforeClient._partPath` is unanchored (a base-URL path prefix is allowed); a prefix that itself contains `/document/parts/` would pick the first match.
- **D6-5** (nit): `_refreshMeshForBar` catches every error for its message and logs with `debugPrint` only; narrow to the API's exception types.
- **X7 (b), (d), (e), (f)** (carried from D6): not taken; (c)'s storage-error message has no test.
- **D6 tests not written:** the gear screens' roll-forward (no test opens them), the prune-after-edit mesh refresh (reviewer-found, fixed without a test).
- **D1 review results.** `/code-review high` on the whole PR: 5 important, 2 nits. Fixed with a test each: the rollback bar was a `live`
  row (an eye that did nothing, a locked pick under a picker); Expand to selection on a group inside a closed folder did not open the
  folder; an empty folder kept its open key on refresh and in the stored keys; a hand-edited file with a repeated folder id loaded two
  rows with one key; a member list that is not a list made the import a 500 (nit, fixed). Carried (view only: D1 may add `case` lines
  and nothing else there), below. `/code-review medium` on the fix commit: 1 important (an empty folder's selection was dropped on
  refresh: fixed, test), 2 more: an empty folder id or a name that is not a string on load (fixed, test); the bar's selection, below.
- **D1-1** (**done in D4**; high review, important): a tap on a user folder's row selects it but does not open it; groups and the other
  folders open on tap. Add `AssemblyRowKind.folder` to `groupLike` in `assembly_tree_view.dart` `_tap`. Test: "a folder row opens on a tap
  (D1-1) and its hover lights its members (D1-4)".
- **D1-2** (for **D4**; high review, nit): a folder whose members are all hidden shows the always-shown eye-off icon, which does nothing;
  leave `folder` out there as `group` is (`assembly_tree_view.dart`, the eye-off condition). **Done in D4** (the folder row has no eye
  eye-off when every member is hidden; asserted in the D1-1 test).
- **D1-3** (**done in D6**; medium review): the bar's key is a known row for the selection when the live part has a feature, so a selected bar
  survives a refresh (test: "the bar is selectable and stays selected across a refresh of the live part").
- **D1-4** (**done in D4**): `groupMemberPaths` (C4's hover) answers only group keys; a folder row's hover lights nothing until D4 adds it.
  It answers folder keys now, so the row hover lights the members (the D1-1 test checks the answer).
- **D1 manager review** (2 Dec, on #435): 2 important, fixed with a test each: (1) the undo of an occurrence delete lost its folder:
  `POST /parts/{id}/occurrences` takes an optional `folder_id` (spec 15; a folder deleted since is ignored and the occurrence comes back
  loose, rather than the manager's suggested 422, which would lose the occurrence: medium review), `test_tree_folders.py` "the undo of a
  delete puts the occurrence back in its folder". Backend only: **the app's undo sends it in D4** (D1-8). (2) The Flutter model dropped the folders of a level that lists
  no children (a node cap): vector case `folders_node_capped_level` (fails before the fix); after the medium review such a level can
  open even with no features (spec 7 rule 6: it has folders). Wording: (3) this block was in 12.8 and 13.8
  too (removed there); (4) spec 9 counts fifteen `live_part` cases, and the changed cases' `why` mention the bar; (5) spec 13 says
  `insert_before` comes with D3 (until then the backend appends).
- **D1-5** (for **D2+D3** or the next backend chunk; manager review, nit): a native load accepts folder ids containing `#` or `/`, and
  blank or over-80 names (`_tree_folders_from_dict`); spec 8's keys rely on neither character. Skip or re-mint such ids; trim and clip names.
- **D1-6** (same; nit): `POST .../tree-folders` on a Part with no occurrences answers 201, but the folder never shows (`folders: []` on a
  part). Refuse it (422 `not_assembly`), or say so in spec 15.
- **D1-7** (nit): **done in the fix round**: spec 15 says the 80-character limit counts code points (Python `len`; Dart `name.runes.length`).
- **D1 fix round, medium review** (on the manager-review fix commit): 3 important: the app's undo does not send `folder_id` yet
  (D1-8); a deleted folder made the undo fail (now restored loose, test); a capped level with no features still could not open (spec 7
  rule 6, the vector case without features). Nits: `""` as `folder_id` (now no folder, test); the restore reused `ordered_members`;
  a capped folder reads empty (spec 15 says so); the restore position (D1-9).
- **D1-8** (**done in D4**; medium review, important): the app's undo of an occurrence delete must record the occurrence's folder at delete
  time and send `folder_id` with `createOccurrence` (`toRestoreJson` has no such field yet). The undo entry records the folder (remapped if
  the folder was deleted and its delete undone) and the next occurrence; test "a deleted component's undo puts it back in its folder and its
  place (D1-8, D1-9)".
- **D1-9** (backend done in D2+D3; **app side done in D4**; medium review, pre-existing): the undo appends the restored occurrence at the end of
  the Part, so a folder whose first member it was moves down the level. Carry the old index (or a `before`) in `OccurrenceCreate`. The
  app's undo sends `before` (the D1-8 test).
- **D7 review results (2 Dec).** `/code-review high` on the whole PR: 4 important, 5 nits. Fixed, a test each (the first three; the unit tests in
  `rename_file_test.dart`, the widget ones in `part_screen_test.dart` "D7: Rename file..."): (1) Save As on a Part with a waiting rename took the Part for
  never saved (its new path has no file yet), wrote the copy and left the rename waiting: Save As now moves the waiting files first; (2) renaming
  back to the name on disk was accepted after another waiting rename took that name (Save then failed): refused; (3) the plain Rename of a
  once-placed Part moved its file onto a name a waiting Rename file... has: it checks the waiting renames and the session's paths first;
  (4) Save As used the folder the dialog's Change Folder picked for the waiting moves: they run in the folder they were made in, before the
  same-path shortcut (no test: the fake folder picker has one root). `/code-review medium` on the fix commit: 2 important: (a) the plain Rename
  now said "already its name" where `renameFile` ran before: left to `renameFile` again (test); (b) "Save As on a sub-component moves the file but
  leaves the parent on disk naming the old path": no change: the parent stays marked unsaved (a test asserts it) and the next Save writes it,
  as a Save that stops part-way does. 2 nits fixed: the Change Folder shortcut (4 above), a no-file component's path counts as taken when
  renaming back. The rest below.
- **D7-1** (nit; **done in E3**: dropped at Save when the session export no longer has the Part (`_applyPendingFileRenames`; test `E3 (D7-1)`)): a Part removed from the session (its component deleted, or a delete undone away) keeps its entry in `_pendingFileRenames`: the next
  Save moves its old file to the new name and rewrites the files that place it. Drop the entries whose Part is not in the session export at Save.
- **D7-2** (nit; **done in E3**: the dialog opens at once, the folder is listed once and the files read in parallel (`filesPlacing(listed:)`; tests `E3: the dialog is on screen before a slow folder answers` and `rename_file_test` `E3 (D7-2)`). Not taken from `project_file_index.dart`: the store's index does not say which files place a Part): `filesPlacing` reads and decodes every native file in the folder when the dialog opens and again at Save; on a server project each
  read is a download. Take the candidates from `project_file_index.dart` (the store's index), or read only files it shows can place the Part.
- **D7-3** (nit; **done in E3**: the exact name is compared, and a case-only move goes through a spare name (`isCaseOnlyRename`; tests `E3 (D7-3)` in both files)): a case-only rename (`Bracket` to `bracket`) is refused as "already its name" (the name key is lower case). Compare the exact name
  there, and check the two-step move on a case-insensitive file system.
- **D7-4** (nit; **done in E3**: a name set before a failing `getPart` is put back, and nothing is stored (test `E3 (D7-4)`)): `_renameFile` sets the Part's name (`updatePart`) before it stores the waiting rename; if the `getPart` after it fails (the root
  only), the name changed and the path did not. It also replaces a custom Part name with the file's name (the brief's rule). Store first, or undo
  the name on failure.
- **D7 not verified (headless):** no real SAF, iOS or desktop folder ran `renameFile` (a fake folder and the fake store did); Save As with Change
  Folder is not tested; a rewrite of another file that fails shows a dialog (not tested).
- **D8 (DIDSA-VR #111, copied from its report; merged 2 Dec).** `/code-review high`: 6 important, fixed (Frame broke 3 bar tests; the hover light
  stuck on when the laser slid off the panel and when a pooled line was re-bound under it; the light was not clipped by the section plane or rooms;
  closing one tree put out another tree's mate light; one hand's hover cleared the other hand's mark; each with a check in `tree_d8`, the clip fix
  by its shader only). `/code-review medium` on the fix commits: 3 important, fixed with checks (a return onto the same row did not light it again;
  lines kept stale hover ids after a close; item rows stayed pressed after a close). Two nits fixed in place. Differs from the brief: the scope's own
  level is lit through the placement-resolving call, not `mates_tool.highlight_mate`; a mate's Delete is the mates tool's own (not undoable, as the
  tablet's); Frame is also in the bar of occurrence rows (so five existing bar tests were updated); a folder row opens, with an arrow. Not verified:
  anything on a headset; whether `mouse_entered` on a row drives the hover (the tests call it as the signal would); a live backend; Frame with Reduce
  motion (it always jumps); the clipped light under a section cut or a room wall.
- **D8-1** (nit; for D9 or the device-check follow-up): hovering a Mates or Patterns folder resolves every mate against every scene node (roughly
  mates × nodes); index the nodes by path once per hover. `_folder_note` rebuilds `Model.index_rows` per folder bind.
- **D8-2** (nit): `_clear_mate_light` compares item keys that are relative to each tree's root, so two trees at the same level (two rooms, or a room
  and the table) can clear each other's light. Record the owning tree.
- **D8-3** (nit): the light shader grows by the X scale only; a part scaled unevenly stands off unevenly.
- **D2+D3 leftovers taken:** **D1-5 done** (a load gives a folder id holding `#` or `/` a new id, trims and cuts a name to 80 code points,
  reads a blank one as "Folder"; `test_tree_folders.py` "a load mends folder ids and names"). **D1-6 done** (a folder on a Part that places
  nothing: 422 `not_assembly`, spec 15; test). **D1-9 done** (`POST .../occurrences` takes `before`: the restore goes back in its place,
  spec 15; test); the app's side is D4's, with **D1-8** (the undo must send `folder_id` and `before`). Join items (a) and (b) done in D2
  (D1 merged first), a test each.
- **D2+D3 review results.** `/code-review high` on the whole PR: 4 important, 3 nits, all fixed with a test each: the single delete with
  `insert_before` could remove a feature a later one depends on (now 400 unless nothing in the whole history depends on it); a background
  job finishing while a request had the history cut stored its feature mid-history (now after the held-back features,
  `append_feature`); a restructure's `before` naming the target's own occurrence that shares the moved id was refused; the undo could
  close a cycle through a Part the move did not change (now 409 `stale_undo`). Nits fixed: a no-op position with `folder_id` now puts it
  in the folder; the move refuses a `part_id` that is not the document root (`not_root`); a dry run bumps no document revision.
  `/code-review medium` on the fix commit: 0 important, the nits below.
- **D2+D3 manager review (2 Dec), fixed:** (1) the insert no longer cuts the shared Part: the route reads a request-scoped stand-in
  (`store.part_stand_in`) and its features are spliced in on return, so a GET, save or job thread reads the whole history (test: a read
  made from another thread during an inserting create); (2) re-validation fields (`index`, `signature`, `lineage`) are left out of the
  undo's digest, so `GET .../mates` after a move does not make the undo stale (test: a drifted signed reference re-found by the listing,
  then undo); (3) the undo reads a whole-number float as an integer, else 422 `invalid_undo`; spec 16 says to send `undo` back raw;
  (4) spec 16 lists `not_root` and the undo's 409 `stale_undo` for a cycle; (5) the answer, undo included, is built before the commit;
  (6) `?insert_before=` empty is absent; (7) `_is_dry_run` parses the query (last value, FastAPI's true values); (8) a reorder answers
  the path through `to_parent`; (9) a Part with no occurrences and no features is an empty assembly and takes a move (fixed, not
  recorded as D2-6). Each with a test.
- **`/code-review medium` on the manager-review fix:** (important, fixed) dropping re-validation fields from a digest also hid a
  re-pick of a reference: the undo now carries `after` (the state the move left) instead of `after_digest` and allows only what a
  re-validation stores (a signed reference's index, an unsigned one's adopted signature, lineage); test: a re-pick gives 409
  `stale_undo`. (important, fixed) the splice copied back every field that differed from the live Part, putting back a field another
  request had replaced meanwhile: it now copies only the fields the route replaced; test. (important, kept: D2-6) the empty-assembly
  rule. (nits, fixed) a lineage `index` of 3.5 was cut to 3, now refused; `_is_dry_run` no longer strips spaces (pydantic refuses
  `" true"`).
- **D2-6** (**done in D5** with the confirm; the flag is not done): by the manager's item 9, a Part with no features and no occurrences takes a move, so a blank part just made (not
  yet modelled) is a target too and becomes an assembly. The client confirms a drop onto a row that places nothing; a stored "is an
  assembly" flag would tell them apart (a format change, not done). D5's confirm says "it is a blank part: it becomes an assembly"
  (test: "a drop into a blank part ... confirms that it becomes an assembly (D2-6)").
- **D2-1** (resolved by the manager review's item 7; nit, medium review): `session_hooks._is_dry_run` reads `dry_run=true` from the raw query; `?dry_run=true&dry_run=false` (FastAPI
  takes the last) is a real move with no revision bump, `?dry_run=1` a dry run that bumps. Parse the query as FastAPI does, or let the route
  say.
- **D2-2** (resolved by the stand-in, finding 1: each request's insertion is its own context; nit): two cuts of one Part at once (`feature_insert_point`) would clash in `_held_back` (requests are serialised per session, so
  none today); refuse a second cut or keep a stack.
- **D2-3** (resolved by the stand-in, finding 1: a job thread reads the real, whole Part; pre-existing): a bevel pair / planetary job's resolve runs in its own thread and could
  read a Part's features while a request at the bar has them cut (its feature is then built on the shorter history, though stored at the
  end). Snapshot what the resolve needs at submit time.
- **D2-4** (nit; **done in D2.1**): the undo route now applies `not_root` as the move does (`test_the_undo_names_the_documents_root_as_the_move_does`).
- **Manager's check of the fix round (2 Dec, after #436 merged):** `/code-review medium` on `ebb6be5..91fc967`. Finding 1 (the stand-in),
  items 3 and 5-9 are fixed. **Finding 2 is only partly fixed** (important): a mates listing that stores a new signature at the same index
  (geometry drift, same topology) still makes the undo stale. Placed in **D2.1** with D2-4 and these nits:
- **D2-7** (nit; **done in D2.1**, by copying): the stand-in owns a copy of every list, dict and set of the Part, and a container the route changed
  (in place too) is copied back (`test_a_route_that_fails_at_the_bar_leaves_the_real_parts_appearance_alone`: a STEP import at the bar that fails).
- **D2-8** (nit; **done in D2.1**): `valence` is read with `_whole_int`, so `3.5` is `invalid_undo` (`test_a_valence_that_is_not_whole_is_refused_not_cut`). It was the only `int(` read assembly-state parsing reaches; the others (`_external_curve_from_dict`, chamfer option keys) are features' and left.
- **D2-9** (nit; **done in D2.1**): `jobs.py`'s comment on `append_feature` now says what the splice lock does.
- **D2-5** (nit, for D6): the delete refused at the bar answers 400 with a plain string, like the locked refusal; a typed detail (say
  `has_dependents`) would let a client offer the cascade.
- **D2.1 (2 Dec):** the manager's finding 2 is fixed: the undo's staleness check (`_still_as_left`) first compares `after` with the Part as
  before; if that differs and the Part has mates, it re-validates `after`'s mate references against the geometry now
  (`refresh_mate_references` on a copy) and accepts a Part equal to the result. That covers a new signature at the same index (an extrude's
  depth edited in a child Part) as well as the index and adopted-signature cases; a re-pick names another face and still gives 409
  (`test_the_undo_survives_a_signature_a_listing_stored_at_the_same_index`, `test_a_re_pick_after_a_drifted_listing_still_makes_the_undo_stale`).
  Spec 16 says so. `/code-review high`: 1 important, fixed with a test: the pass built its copy from `after`'s occurrences, mates and folders
  only, so it compared the Part's overrides and scenes with themselves and a change to them was accepted (`test_a_change_to_another_field_of_a_mated_part_still_makes_the_undo_stale`).
  Nits below. `/code-review medium` on the fix: 0 important, 2 nits.
- **D2.1-1** (nit): `_still_as_left` runs `refresh_mate_references`, which catches only `HTTPException` and `KeyError`; another error from
  the geometry kernel (a part whose history no longer builds) would make the undo a 500. Catch `Exception` there and answer 409.
- **D2.1-2** (nit): the stand-in's copies are of the containers, not their items: a route that edits an `Appearance` or `FaceAppearance`
  in place and then fails still changes the real Part. No route does today; the spec's "a call that fails changes nothing" holds for the
  lists, maps and sets. Deep-copy them or narrow the wording.
- **D2.1-3** (nit): a container a route changed is put back whole at the splice, so a change another request made to the same container
  meanwhile (a hide, say) is lost. Merge the route's delta instead, or serialise the call.
- **D2.1-4** (nit): the undo's `not_root` is a new 422 for a client that undid through a non-root id. The move refused such an id already,
  and no client calls either yet (D5, D9); check they send the root id.
- **D2.1-5** (nit): `test_a_change_to_another_field...` guards the fix only through `appearance_overrides` and `scenes`; `occurrences` and
  `tree_folders` passed before it too. Say so, or assert the branch reached.
- **D2.1-6** (nit): `_still_as_left` lists the assembly fields by hand (three places with `AssemblyState` and `assembly_state_to_dict`); build
  it from `dataclasses.fields(AssemblyState)`.
- **D2.1-7** (nit): if the geometry drifts again after a read has stored a signature, the undo is refused (spec 16 says so): the user redoes
  the move. Nothing to do unless a device check finds it common.
- **For D5 (Flutter):** the move answer's `changed_part_ids` are the Parts to mark unsaved; `old_parent_placements` / `target_placements`
  above 1 call for the confirm; a dropped mate comes in full (as `GET .../mates`, without status). A dry run's `mates_moved` ids are not the
  real call's. **For D6:** a preview made at the bar is deleted with the same `insert_before` (spec 13), and the two gear job routes refuse
  it (roll forward first). Check `api_features` (`feature.insert_before`, `occurrence_moves`) before offering either.
- **For D9 (VR):** vectors v5 adds a fourth kind the brief did not name, `user_folders_reveal` (reveal over a tree with folders), so a
  client without folders fails on it by name rather than giving wrong keys.
- **D4+D5 review results.** `/code-review high` on the whole PR: 7 important, 2 nits, all fixed with a test each (`part_screen_test.dart`,
  "D4 and D5"): (1) a drop among the loose rows of its own level left the component in its folder (spec 16 keeps it): the app now takes it
  out in the same undo step; (2) Move to... its own level moved it to the end: it is a folder edit only, the folder it is in greyed;
  (3) the edge scroll kept the target from before the scroll: it hits the row under the pointer again; (4) a drop on the line above or
  below a folder row put it in the folder: it lands loose beside it; (5) Move up / Move down followed the Part's order, not the rows as
  listed (a step could change nothing visible): they step past a whole folder; (6) a move that dropped appearance or scene overrides did
  not ask: the confirm lists them; (7) a folder edit's undo guessed the Part's occurrences from the tree (a level not shown, or capped):
  it reads them from the backend. Nits fixed: a dry run marked the Part unsaved; a dragged closed row opened itself after 600 ms.
  `/code-review medium` on the fix commit: 6 important, fixed with tests: a failed folder edit after a move lost the move's undo (it is
  recorded first); a refused move undo left the folder undone and the entry gone (the folder is put back and the entry kept); with
  grouping on, Move up and the drop lines ignored instance groups (they follow the model's listing, `listedLevelEntries` /
  `entriesListedWith`); the edge scroll read the rows from before a row opened (it reads the rows and the box as they are); the line under an
  open folder's row landed after the whole folder (first in it now; the same for an open assembly row); a drop into its own parent's row
  left its folder (only a drop on a line does). Nits: the greyed Move up / Move down said "in its level" inside a folder (fixed: level,
  folder or group); D4+D5-1 below.
- **D4+D5-1** (nit, decided here): Move to... its own level changes only the folder; to move a component to its level's end, drag it or use
  Move down.
- **D4+D5-2** (nit): Move up / Move down inside an instance group or a folder can change where the group or folder lists, when the moved
  component is its first member (a group or folder lists where its first member is).
- **D4+D5-3** (nit, pre-existing pattern): an undo entry other than a move's (a folder edit, a transform, a delete) is taken off the stack
  before its call; if the call fails it is gone. The move's entry is now put back; do the same for the others.
- **D4+D5-4** (nit): a drop on the line above the root row moves the component to the end of the root level (the root has no row above it);
  greying that line would be clearer.
- **D4+D5 known limits** (decided here): the phone has no drag (the brief's Move up, Move down and Move to... instead). The move entries sit in
  a "Move in tree..." submenu, so the component menu stays one screen tall on a phone.
- **D4+D5 not verified (headless):** no device, no real mouse drag (a test gesture with a mouse pointer), no real backend (a fake that
  moves, folders and snapshots its own state for the undo), no app-build screenshots (the GUI harness needs a GTK build and the OCCT
  backend; the pictures are `flutter test` renders), other project files that place a changed Part (the confirm only says they change),
  a backend older than D1 (folders) beyond `api_features`.
- **D9 (DIDSA-VR #112, copied from its report; merged 3 Dec).** VR vectors v5, user folders in three trees (World, Table PARTS, Room),
  the rollback bar row, `insert_before`. Headless 7046 and render 134 green. `/code-review high`: 4 important, all fixed with tests;
  `/code-review medium` on the fix commits: 1, fixed. Not verified: the headset, a live backend, Room scope in a running room, an older
  backend, and the `folder_remap` hook (no direct test). Nits:
- **D9-1** (nit): `room_manager.folder_remap` is set by whichever view deleted last and is never scoped or cleared.
- **D9-2** (nit): `restore_occurrence` retries without folder and place on any failure, so a lost reply could place the part twice.
- **D9-3** (nit): `configure()` resets the `/health` answer, but a reply already in flight for the old backend can still write it.
- **D9-4** (nit): the `insert_before` provider is not tied to the request's part id.
- **D9-5** (nit): laser hover and `listed_ancestor` don't know user folders, so a part in a collapsed folder marks the parent assembly row.
- **D9-6** (nit): undo and redo of folder edits don't respect `_folder_busy`, and an undone folder delete returns at the end of the folder
  order.

## 15. Second device checks (3 Dec): follow-up briefs

**State (8 Dec 2026): code complete.** E1, E2, E3 merged in DIDSA-CAD (#448, #446, #447) with the investigation (#445); in DIDSA-VR, H-5 (#113)
and E4 (#114) are green and waiting for the owner's merge (they merge cleanly together in either order; `tree_c7`, `tree_e4` and `room_minimise`
pass on the merged result). What is left is the owner's device checks and the carried nits (15.3).

**Round state (5 Dec 2026).** The owner filled the checklist "Assembly tree: outstanding device checks" (<https://claude.ai/artifact/JepXogLcPdki8RQ6qJNKkQ>):
46 checks: 40 pass (P-10 with a request), 5 partial (D-16, P-1, P-6, P-11, R-4), 1 fail (P-2), and seven general comments. The results and what the investigation found are
in `docs/assembly-tree/device-check-findings-2026-12.md` section 5. Two were fixed by the investigating session, a test each, before these briefs:
the mouse pan now keeps the model under the cursor (`OrbitCamera.panByScreenDeltaUnderCursor`, in the part viewport, the mesh viewer and the
Ctrl+arrow nudges; touch pan unchanged), and a long phone menu stops below the status bar (`showAdaptiveSheet` gives every scroll-controlled sheet
`useSafeArea` by default, and the Move to... level sheet passes it; P-11's first half). In DIDSA-VR, H-5: the room's tree leaves its console once carried by
its handle (`room_tree_window.gd`, `tree_c7.gd` 7b).

**Owner's answers (5 Dec 2026), each the recommendation:**
1. *Row names (D-16, P-1, the last general comment).* **The file name first, the Part's name after it in round brackets when it differs**:
   `Bracket (Mount plate)`, numbered `Bracket (Mount plate) <2>`. The root row changes to the same form, `Rover (Part 1)` (it was `Rover <Part 1>`;
   the angle brackets stay the instance numbers' alone). A new Part and Rename file... keep the Part's name equal to the file name, so most rows
   show one name.
2. *Origin under every part (general comment).* **Yes:** every part row (not only the live part) can open, its Origin folder first with the three
   default planes, read-only away from the live part. A new component with no features opens to its Origin.
3. *Highlight colour.* **Drop lime** from the face highlight palette (amber, cyan, magenta stay).
4. *Phone sheet heights (P-2).* **Free height:** the sheet stays where a drag lets go, between peek and full; a fast flick still goes to peek or full.

**Left for later** (owner's questions in D-13 and D-14, already answered 2 Dec, answer 3): no folders of features and no dragging of features;
reordering features by drag goes to `docs/roadmap.md` ("Assembly tree: left for later") as a backend feature (a move in the build history), not
part of these chunks. R-4's iOS folder is still untested (owner-run, no code).

### 15.1 Order and sessions

| Session | Chunk | Repo | Model | Depends on |
|---|---|---|---|---|
| T1 | E2 | DIDSA-CAD `client/` | mid-tier | nothing |
| T1 | E3 | DIDSA-CAD `client/` | strongest (`part_screen.dart`'s tool flows) | E2 merged |
| T2 | E1 | DIDSA-CAD (spec, reference, vectors, `client/` model) | strongest | E3 merged (it touches the same view) |
| T3 | E4 | DIDSA-VR | mid-tier | E1 merged |

`part_screen.dart` chunks run one at a time (E2, E3, then E1). Paste-ready prompts: `docs/assembly-tree/device-check-2026-12-worker-briefs.md`. Every worker follows 14.3 with `E` for `D`, reports as 14.4, runs the owner steps
of 14.5 (`/code-review high` on the whole PR, fix the important findings, `/code-review medium` on the fix commits), updates 15.2 and 15.3 in the
same PR (VR: in the report). The worker prompt is 14.3's with `section 15` for `section 14.6`. **PR title** `Tree E<n>: <summary>`.

#### E1. Contract version 6: file-first names, Origin under every part (answers 1, 2) (DIDSA-CAD)

**Build:**
- **Spec 3**: the base name is (1) `name_override`; (2) the file name (as now: last `/` segment of `external_ref`, last extension off), unless it
  looks generated; (3) the Part's name; (4) `Component N`. When the base is the file name and `part_name` is not generated and differs from it
  (trimmed, ignoring case), the label is `<file> (<part_name>)`. Instance groups keep their key; the group's base is the first member's usable
  file name (as now), and numbering appends ` <n>` after the bracket. The root's version 4 rule becomes `<document_name> (<p>)`. Update section
  10's table and every example.
- **Spec 7 / 13**: every `part` row (not missing, not a pattern copy) is `expandable` and lists, when open, an `origin_folder` first (key
  `<row key>#origin`, as the live row's) with its three `default_plane` rows, then its features as C9 lists them. Away from the live part these
  rows are read-only. (As built in E1 and E4: no bar actions and no eye at all, as spec 13 has it; the brief's "Hide / Show and Zoom" was not
  taken.) A part's features are still fetched on open; the Origin needs no fetch.
- `tools/assembly_tree_vectors/reference.py`, `generate.py --changed`, `vectors.json` **version 6**, spec 9's version note (which cases changed:
  every case naming a Part through its file, the `root_name*` cases, every case with an open part row).
- **Flutter adopts it in the same PR** (its tests read the vectors from `../docs`): `assembly_tree_model.dart` (names, the Origin under part rows),
  `assembly_tree_view.dart` (the Origin folder and its planes on a non-live part, read-only bar), `part_screen.dart` only where it passes names.
- Keep: plain Rename on a saved Part placed more than once still sets the placement's name (it shows as the override, rule 1); Rename file...
  still sets the Part's name to the file's.

**Done when:** the reference tests and the vectors CI pass, and `backend/tests/test_assembly_tree.py` (the rollup vectors the generator also
writes); Flutter's vector runner passes v6; `part_screen_test`: a Part saved as `bracket.didsa`
named "Mount plate" reads `bracket (Mount plate)`, placed twice `bracket (Mount plate) <1>`/`<2>`; a document `Rover.didsa` root reads
`Rover (Part 1)`; a new component with no features opens to Origin with three planes (desktop and phone). Analyze and the whole suite pass.
**Don't touch:** the backend endpoint (names are the clients'), VR (E4).

#### E2. Flutter: highlight, Select Other over the sheet, free sheet height, the bar's drag on the phone (DIDSA-CAD `client/`)

**Build:**
- **Assembly highlight in the Part lens** (general comment: "selecting a sub-assembly lights only its own bodies"). `_treeHighlightKeys`
  (`part_screen.dart`) returns nothing unless `_lens == AssemblyLens.assembly`, and the component selection lights the one instance whose path equals
  the row's (`part_viewport.dart` `_worldTrianglesForOccurrence`), so in the Part lens (the default) a sub-assembly row lights only that Part's own
  bodies. It works in the Assembly lens, hence "sometimes". Remove the lens gate (keep it off while a tool or picker owns the highlight), so a
  sub-assembly lights every part below it and the root row lights everything, the live part's own bodies included.
- **Drop lime** (answer 3): `_faceHighlightPalette` in `part_viewport.dart` keeps amber, cyan, magenta; its contrast pick still works with three.
- **Select Other on the phone** (general comment): its panel is a bottom panel drawn in the viewport's Stack (`select-other-slot`), under the tree
  sheet, which is drawn later. While Select Other is open on the sheet layout, the sheet drops to peek (as under a tool panel:
  `_treeSheetShownHeight`) and the Select Other panel is drawn above it (move the slot above the tree overlay, or lift it by the sheet's height);
  closing it gives the sheet its height back.
- **Free sheet height** (answer 4, P-2): `assembly_tree_view.dart` `_sheetDragEnd` keeps the height the drag let go at (clamped peek..full); a
  fling (|v| > 700) goes to peek or full; the handle's tap toggles peek and the last free height. The host stores a height in dp (or a fraction of the
  space, for turning the phone) instead of `AssemblyTreeSheetHeight.half`; a picker that needs rows still lifts peek to at least the old half.
- **The rollback bar by long press on the phone** (P-10): on the sheet, a long press on the bar row starts the same drag the desktop has (`_dragOn`
  is desktop only today; allow the bar row alone on the phone, with the list's edge scroll), dropping between feature rows rolls back; Roll back to
  here stays in the menu.

**Done when:** `part_screen_test`: in the Part lens a sub-assembly row lights every part below it and the root lights all (assert
`highlightedInstanceKeys`); a palette test without lime; Select Other on a 390 x 844 phone with the sheet open is hit-testable above the sheet and
the sheet is at peek, then back; a sheet drag released between heights stays there, a fling goes to full; a long-press drag of the bar on the phone
rolls back. Analyze and the whole suite pass. **Don't touch:** the contract, VR.

#### E3. Flutter: a way out of the sketch picker, Edit Mate as a phone panel, Rename file... opens at once (DIDSA-CAD `client/`)

**Build:**
- **Picker Cancel** (general comment: stuck in Extrude's "select a sketch" with no sketch; Esc did nothing). The tree's picker banner
  (`assembly_tree_view.dart` `_pickerBanner`) has no button; the only ways out are Esc and Back (`_cancelActiveMode`). Add **Cancel** to the banner
  for every picker (calls `_cancelActiveMode`), and when the part has no eligible sketch (once its check has answered), the banner says "No sketch with a closed
  profile in this part" with **New sketch** (starts a sketch, the pending tool cancelled) and Cancel. Every sketch picker's eligible set is
  `_treePickableSketchIds`; each set starts empty before its check answers, so add a "checked" flag per picker rather than reading an empty set
  as "none". Esc: it is read from `HardwareKeyboard`
  (`keyboard_shortcuts.dart`), so a DeX window without key focus gets nothing; the owner says it worked later. Not reproducible headless; say so.
- **Edit Mate on the phone as a panel** (P-6): the phone opens a dialog that covers the viewport (`_openMateEdit`); the desktop has X4's docked
  panel (`_mateEditPanel`). Show the same panel content in the phone's bottom tool frame (`BottomToolPanelFrame`, as New Mate), so the viewport pans,
  orbits and shows the ghost. Save, Cancel, Back and the sheet-at-peek rule as other tools.
- **Rename file... opens at once** (P-11, its second half; carried **D7-2**): today the dialog waits for `exportNative()`, two folder listings and a
  read of every native file (`filesPlacing`, `rename_file.dart`), slow on SAF and server projects. Open the dialog at once; count "Used N×" from the
  session's tree model; fill "Also updates" when the read ends (a spinner line until then; Rename waits for it); list the folder once and read the
  files in parallel (or take candidates from `project_file_index.dart`). Take **D7-1** (drop renames of Parts gone from the session at Save),
  **D7-3** (a case-only rename), **D7-4** (store first, undo the name on failure) while there, a test each.

**Done when:** `part_screen_test`: Extrude on a part with no sketch shows the banner with New sketch and Cancel, Cancel leaves no picker, New sketch
opens the sketcher; Edit Mate on a 390 x 844 phone is a bottom panel and a pan in the viewport moves the camera while it is open; Rename file...'s
dialog is on screen before a slow fake folder answers, then lists the file. Analyze and the whole suite pass. **Don't touch:** the contract, VR.

#### E4. VR: vectors version 6 (DIDSA-VR)

**Build:** copy `vectors.json` v6 to `tests/fixtures/assembly_tree_vectors.json`; `occurrence_tree_model.gd` names (answer 1) and the Origin folder
under every part row in the World, PARTS and Room trees (answer 2; the BUILD tab's live part as now), read-only away from the table's part. Update
`tests/occurrence_tree_model.gd` (version 6) and the tree tests that assert names.

**Done when:** every vector case passes; `tree_c9` (or a new `tree_e4`) shows a part row with no features opening to Origin and three planes;
`tests/ci.sh` and `ci_render.sh` green. **Don't touch:** the BUILD tab's own planes.

### 15.2 Progress

| Chunk | State | PR | Model | Notes |
|---|---|---|---|---|
| (investigation) | DIDSA-CAD merged 7 Dec; DIDSA-VR open (green, merges cleanly with #114) | DIDSA-CAD #445, DIDSA-VR #113 | strongest | Mouse pan (and the mesh viewer's, Ctrl+arrow nudges) under the cursor; scroll-controlled phone sheets (through `showAdaptiveSheet`, and Move to...) stop below the status bar; VR H-5. Both merge before E2 |
| E1 | merged 8 Dec | #448 | strongest | Contract version 6: a row is named by its file first, the Part's name in round brackets when it differs (`bracket (Mount plate)`, numbered `bracket (Mount plate) <2>`; a group by its first usable file; the root `Rover (Part 1)`); every `part` row opens to an Origin folder (three default planes) before its features, read-only away from the live part (no bar actions, no eye; a picker locks them). Spec 3, 7, 8, 9 (the 102 changed cases listed), 10, 13; `reference.py`, `generate.py` (a `file_first` tree, eleven cases on existing kinds), `vectors.json` v6; Flutter model and tests adopt it (`AssemblyTreeNaming.withPartName`); `part_screen.dart` passes the files Rename file... moved this session (`AssemblyTreeModel.movedFiles`: the backend keeps the old `external_ref`, which would read `bracket (Left Bracket)` after the move); the strips, drawer and chips take the tree's labels |
| E2 | merged 8 Dec | #446 | mid-tier | The tree's selection lights the viewport in both lenses (`_treeHighlightKeys` lost its lens gate; the root row also lights the live part's own bodies, `PartViewport.highlightOwnBodies`); lime out of `kFaceHighlightPalette`; Select Other drawn above the phone sheet (sheet at peek meanwhile, locked); free sheet height (`AssemblyTreeSheetHeight.free` + `sheetFraction`); long-press drag of the rollback bar on the phone sheet |
| E3 | merged 8 Dec | #447 | strongest | Picker banner Cancel on every part-screen picker (`onPickerCancel` → `_cancelActiveMode`, which now also reaches the Surface sketch, Thicken, Knit, Solid from Surfaces, Offset Surface and Pattern / Mirror source pickers, so Back and Esc do too); "No sketch with a closed profile in this part" (Surface-type pickers: "No sketch in this part"; Revolve: "... or an open line ...") with New sketch, once the picker's check has answered (`_treeSketchPickerChecked`, one flag for the one open sketch picker, with a check number so an earlier check does not answer); Edit Mate on the phone is X4's panel in the bottom tool frame (sheet at peek, Back cancels it); Rename file... opens at once ("Used N×" from the tree, export and folder read together, the folder listed once, files read in parallel, Rename waits); D7-1, D7-2, D7-3, D7-4 done, a test each |
| E4 | open (green; review done) | DIDSA-VR #114 | mid-tier | VR on vectors v6 (184 cases, copied unchanged): file-first names, `Rover (Part 1)`, an Origin folder with three read-only planes under every part row in the World, Table PARTS and Room trees (`occurrence_tree_model.gd`, `occurrence_tree_view.gd`); a plane press selects nothing; the BUILD tab unchanged. `tree_e4` new; `tests/ci.sh` 7095, `ci_render.sh` 134, 0 failures. `/code-review high`: 0 important, 5 nits (below); medium: 1 nit, fixed |

**Contract version 7 (outside these chunks):** taken by the origin work, O3a of [`origin-scope.md`](origin-scope.md) (DIDSA-CAD #467, merged
15 Dec): the Origin folder holds the origin point and the three axes before the three planes (count 7), and the live input
`default_planes_hidden` became `origin_items_hidden`. Flutter is on 7; VR stays on 6 until the origin plan's O5a. A follow-up chunk that changes
the contract takes version 8.

### 15.3 Hand-off

**Next: the owner's round-3 device checks.** Every check owed below is gathered with ids in one checklist, "Assembly tree: device checks round 3",
<https://claude.ai/artifact/6rFF56bwDZ9GgWNSP2euHJ> (private to the owner): **D3-1 to D3-10** desktop (DeX), **P3-1 to P3-10** phone, **H3-1 to H3-6**
headset (after DIDSA-VR #113 and #114 merge), **R3-1 to R3-4** real storage or backend. The owner takes the filled sheet to a new session, which
records the results (as `device-check-findings-2026-12.md` section 5 did) and writes one follow-up chunk for what fails, with the nits below as sorted.

**The nits, sorted (owner, 8 Dec): no chunk of their own.** The follow-up chunk of round 3 takes the first group; the second waits for the checks named;
the third stays recorded.
1. **Take in the next follow-up** (small, and a user could notice):
   - **E4 VR Rename:** the box starts from the full `file (Part name)` label, so OK can write the bracket text into the Part's name; seed it from
     the Part's name, as E1 did in Flutter.
   - **E3 failed check reads as "none":** `_checkExtrudeEligibility` / `_checkRevolveEligibility` turn an error into "ineligible", so a network
     failure shows "No sketch ... in this part" with New sketch; say the check failed instead (they must report which).
   - **D9-2 (VR):** `restore_occurrence` retries without folder and place on any failure, so a lost reply can place the part twice; retry only on
     a refusal of the folder or place, not on a lost reply.
   - **D4+D5-3:** the undo entry of a folder edit, a transform or a delete is taken off the stack before its call; put it back when the call fails,
     as the move's entry already is.
   - **D6-1:** `_openGearScreenForEdit` rolls forward without a word; show the snackbar the add-feature path shows.
2. **Wait for the round-3 results:** the three plane rows built per part on every chevron press and Find keystroke (E1, E4; H3-6 and a large
   assembly on the phone); the sheet's 12 dp snap-to-peek / full and the 2/3 lift for pickers (E2; P3-2); long file-first names in narrow places,
   the phone sheet, the strips, the Pattern panel's chips (E1; D3-8, P3-9). Act only on what the checks show.
3. **Recorded, no action:** the rest of the list below, chiefly E3's file-rename corner cases (a gone Part's swap half, the spare-name moves, the
   batches of 8), E1's filter on plane names and the Assembly lens's Origin, E2's gates and session-only height, E4's older-backend fallback names,
   and the earlier carried items (D6-2 to D6-5, D8-1 to D8-3, D9-1 and D9-3 to D9-6, D4+D5-1, -2, -4, X4, X7, X8, X9, C6-2). They need unusual
   sequences, show nothing wrong on screen, or lose no data; a later chunk that touches the same code takes them by number.

**Owner device checks owed:** the investigation's fixes: a mouse pan on DeX follows the cursor; the component's More on a phone stays below the
status bar; on the headset, carry a room's tree by its handle, then move the console (the tree stays), minimise and restore the room. Each chunk
adds its own here.

**E2 device checks owed (phone, then DeX):** select a sub-assembly row in the Part lens: every part below it lights, and the root row lights the whole model including the live part's own bodies (the amber / cyan / magenta pick reads well on your body colours, no green); open Select Other with the tree sheet up: the list is on top and the sheet is at peek, and it comes back to its height when the list closes; drag the sheet to a height of your choosing and let go (it stays; a flick goes to peek or full; the handle toggles peek and that height); long-press the rollback bar row and drag it between features (the list should still scroll with a plain swipe, and the drag near the list's top or bottom edge should scroll it; none of this was run on a device).

**E3 device checks owed (phone, then DeX):** Extrude (and Revolve, Extrude Surface) in a part with no sketch: the banner says so, New sketch starts a sketch (pick its plane), Cancel leaves the picker; Cancel on a picker that has sketches; on DeX, Esc in the picker (it comes through `HardwareKeyboard` and needs the window's key focus: not reproducible headless, not changed); Edit Mate on the phone: the panel is across the bottom, the view pans and orbits above it and shows the ghost as a value changes, Save, Cancel and Back each end it and the tree sheet comes back to its height; Rename file... on a SAF folder and on a server project: the dialog is up at once, "Also updated" fills in after, Rename is off until then; a case-only rename (`bracket` to `Bracket`) on a case-insensitive file system (Windows, macOS, SAF), then Save. None of this was run on a device.

**E1 device checks owed (phone, then DeX):** a Part whose name differs from its file reads `file (Part name)` in the tree, the Edit Alone and focus strips, the selection list and the Pattern panel's chips; two placements read `<1>` and `<2>` after the bracket; a document saved as Rover shows `Rover (Part 1)`; a part row (not the one being edited), and a new component with no features, opens to Origin with XY, XZ, YZ; selecting one of those planes shows no Hide, no eye, and the viewport does not change. None of this was run on a device.

**E4 device checks owed (headset; from DIDSA-VR #114's report):** open a part row (a new component with no features included) in the World tree,
the Table PARTS tab and a room's tree: Origin with XY, XZ and YZ; a press on a plane does nothing; a Part named differently from its file reads
`file (Part)`, two placements `<1>` and `<2>` after the bracket; the root reads `Rover (Part 1)`. Not run: a headset, a live backend
(`e2e_assembly_tree.gd`), a room's tree in a running room (`tree_e4` covers the World and PARTS trees).

**H-5 (DIDSA-VR #113) as built:** the grab sets `top_level` (the tree stays the console's child, its selection kept); moving the console or dragging a
wall leaves it, carrying the room (and Bring to me, minimised or not) takes it along; minimise closes the tree, docked or carried. Its device check
is the first paragraph above, plus a wall drag and Bring to me.

**Nits carried:** (each chunk adds its own here.)
- E4 (DIDSA-VR, from its report: they were meant for the PR conversation but were not posted there): every chevron press and Find keystroke builds
  three plane rows per part (a possible hitch on a large assembly, not measured); a Find for `xy` or `plane` lists every part with its Origin open
  (as spec 13 asks, as in Flutter); the fallback for a backend without the tree endpoint still names rows by the Part's name alone; Rename seeds its
  box from the full display label, now with the bracket text (Flutter fixed the same in E1: seed from the Part's name). The stale `Rover <Part 1>`
  comment in `main.gd` was corrected on #113's branch.
- E2: the highlight is not drawn while a tool, a picker or Select Other owns it (a new gate, `_treeHighlightAllowed`; it was not gated before, only by lens). The root row's own-bodies light is only at the document root (not under Edit Alone or a focus-rooted tree, where the root row is another part's).
- E2: a sheet released within 12 dp of peek or full is that height; any other release is a free height, so a drag that returns to where it began leaves a free height equal to half's (the half snap is gone; `half` is still the host's default and what a picker lifts peek to).
- E2: a free height is lifted to half for a picker or multi-select when its fraction is under 2/3 (`kAssemblyTreeSheetHalfFraction`); where the sheet's own half is lower than 2/3 of the space (a short window, full less three rows) a free height just under 2/3 is "lifted" to a slightly lower half.
- E2: the sheet's free height is kept for the session only (not stored with the view preferences), and as a fraction of the space, so a turn of the phone keeps the proportion.
- E3: a sketch picker whose eligibility check failed (a network error on `getProfile`) reads as "none": the banner says "No sketch with a closed profile in this part" and offers New sketch. `_checkExtrudeEligibility` / `_checkRevolveEligibility` turn any error into "ineligible" (as before E3); a "could not check" note would need them to say which.
- E3: D7-4's undo puts the old name back only when the export had one; a Part with no stored name keeps the file's name if the `getPart` after it fails (the path does not change).
- E3 (review, fixed): D7-1 keeps a gone Part's rename when a kept rename moves onto its file (half of a swap); `applyFileRenames` compares names by key for the two-step choice (a chain differing only in case, pre-existing); a waiting case-only rename is "already its name"; `filesPlacing` reads at most 8 files at a time.
- E3 (medium review): a gone Part's file moved out of the way of a swap keeps the name it was given (the other half's old name) and nothing in the session writes it; the files that placed it point at it. Nothing on screen says so.
- E3 (medium review): the two-step choice compares name keys, so a rename onto another pending file's old name in the other native extension (`x.DIDSAprt` / `x.didsa`) also goes through spare names (more moves, no harm).
- E3 (medium review): `filesPlacing` reads in batches of 8 (a batch waits for its slowest file), not a pool of 8. `spare()` now compares keys too (no test: the moves run in list order, so the first spare is freed before a later move could want its name; not reproduced).
- E1: a filter on a default plane's name (`xy`, `plane`) lists every part row with its Origin open (spec 13: the non-live Origin's planes match as the live part's do); a filter for the live part's planes alone would need a token.
- E1: Edit Alone's and the focus-rooted tree's root row still read the Part's name alone (spec 3: `document_name` is passed only for a tree rooted at the document's root); the Edit Alone strip reads the file-first label (P-1).
- E1: the moved files (a waiting Rename file... and one Save moved) are kept for the screen only (a reopen reads the new `external_ref` anyway). A waiting rename that Save then fails to move still reads the new name.
- E1 (review, fixed): the moved files also name rows while a Rename file... waits for Save; the sketcher's tree copies them; a new document starts with none; another part's default planes keep the plane glyph; Rename's box starts from the Part's name, not the `file (Part name)` label.
- E1 (medium review, fixed): OK on Rename's unchanged box (the Part's name) renames the file to it when the file has another name; a sketcher tree rooted elsewhere copies the moved files; Rename's file fallback reads the moved file (no test: it needs a Part with a generated name whose file moved); the override prefill is trimmed; the moved files rename rows without a `merge` (no open key is pruned), and are handed to the model once per Save and per new document.
- E1 (review): in the Assembly lens the live part's row lists a read-only Origin whose planes read shown even when the Part lens hides one (the lens hides the live part's data; only the live part's own Origin carries `default_planes_hidden`).
- E1: the Flutter model gives a non-missing node without `resolved_part_id` `Component N` where the reference uses its file name (pre-existing; no vector case has such a node).

## Sources

- [What's New in SOLIDWORKS 2026 – Design](https://blogs.solidworks.com/products/solidworks/whats-new-in-solidworks-2026-design)
- [GoEngineer: SOLIDWORKS 2026 UI/UX](https://www.goengineer.com/blog/solidworks-2026-ui-ux-performance-and-imports-whats-new)
- [SOLIDWORKS FeatureManager Design Tree overview](https://help.solidworks.com/2022/English/SolidWorks/sldworks/c_featuremanager_design_tree.htm)
- [Onshape: Instances list](https://cad.onshape.com/help/Content/Assembly/instances_list.htm)
- [Onshape improvements, 18 Sep 2026](https://forum.onshape.com/discussion/31763/improvements-to-onshape-september-18-2026)
- [Shapr3D version history](https://www.shapr3d.com/content-library/brief-version-history)
- [Shapr3D Items Manager](https://support.shapr3d.com/hc/en-us/articles/7873936188956)
- [Shapr3D forum: resizable Items and History panels](https://discourse.shapr3d.com/t/make-items-panel-and-history-panel-resizable/28059)
