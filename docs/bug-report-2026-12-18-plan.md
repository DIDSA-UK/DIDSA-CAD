# Bug report of 2026-12-18: a saved assembly with the wrong geometry, and the save / AI-naming / settings UX around it

Source: the owner's report of 18 Dec 2026 (Flutter client, AI Modelling in Assembly mode, then Save As > Change Folder, Save All,
renaming the top-level assembly; reopened, the file had the geometry of a Part made earlier in the same backend session). Code
pointers were checked against `main` at `40fe8b4` (CAD) / `6b6c31b` (VR). Line numbers drift, so search for the named symbol.

**What is and is not verified.** The root cause below comes from reading the code. It was **not** reproduced end to end (that
needs an AI provider and the real app). Every step in the chain was checked in the source, and each one is cheap to confirm with a
widget test (W1 says which). The owner's answers (end of this file) point to steps 4 and 5: Change Folder in Save As, then
**Cancel**, then Save All, which asked about unexpected, mostly generic names and wrote more files than expected.

## Summary

| # | Report | Root cause | Where it went |
|---|---|---|---|
| 1 | A saved file reopened with the geometry of an older Part | Save / Save All write **every Part in the backend session**, not only the open assembly's Parts. AI Modelling's Assembly mode never resets the session, so Parts from earlier runs are still there, unseen. Save All then asks for a file name for each of them, under titles that look like the open assembly's own Parts (every AI assembly Part is named "Assembly"). Nothing stops two Parts getting the same file in one Save All: the last write wins | **W1** |
| 2 | Each AI part's name is asked for twice (plan screen, then once per part as it is saved) | The plan screen's name sets only the Part's name. The file-name prompt proposes `PREFIX_NNN` from the type prefix and always opens. The assembly is always named "Assembly" and never offered on the plan screen | **W3** (`PREFIX_NNN` kept, with an optional project prefix and suffix) |
| 3 | Pixel overflow on the AI plan screen's "Assembly" field ("Create a new assembly file") | The dropdown sized itself to its widest item (`Insert into "<path>"`). The action-button row overflows on a phone too | **Fixed** (this branch) |
| 4 | Save All should offer Change Folder; so should the AI plan screen | Save All asks per Part with no folder choice; the AI screen's folder is fixed by whoever opened it | **W2** (Save All, in place), **W6** (Save all as copies to another folder; Save As: copy and open, or copy and continue), **W3** (AI) |
| 5 | Settings you may want mid-project (cloud storage server, ...) are only on the home screen | Neither File menu has a Settings entry; the cloud-storage message says "File > Exit, then Storage on the home screen" | **W4** |
| 6 | (found here) The VR client's save also writes every Part in the session | Same rule as 1, but the collision cannot happen there (`project_save.gd` `auto_path` makes names unique) | **W5** (small, optional) |

## 1. How a saved file got an older Part's geometry

The chain, step by step (Flutter client unless said otherwise):

1. **The backend session collects Parts across AI runs.** Multi-body mode resets the document at the start of every run
   (`ai_modelling_screen.dart` `_generate`: `startNewDocument()` then `createPart`). Assembly mode never does:
   `_runPartCycle` calls `createPart(entry.name)` per part and `_runAssemblyCycle` calls `createPart('Assembly')`, all added to
   whatever is already there. After "multi-body, then multi-part assembly, then another assembly with a different prompt", the
   backend holds the last multi-body Part, every part of every assembly run, and one Part named **"Assembly"** per run.
2. **The backend's root is the wrong Part.** `Document.add_part` (`backend/app/document/models.py`) makes the first Part added
   since the last reset the root. After step 1 that is the last multi-body "AI Modelling Part", not the new assembly. A full
   export (`GET /export/native` with no `part_id`) carries that root, and so does every `importNative` of it.
3. **"Open Assembly" opens the live session, not the saved file.** `_openAssembly` pushes `PartScreen(initialPartId: <assembly>,
   initialRelativePathByPartId: <this run's files>)`; `PartScreen._loadPart` only calls `getPart`. The screen shows the new
   assembly's tree, so the older Parts are invisible, but they are still in the backend session.
4. **Save / Save All take every Part in the session.**
   - `_onSaveAllPressed` loops over `exportNative()`'s whole `parts` list. Every Part without a known path (all of the earlier
     runs' Parts) gets a `Save "<name>" as…` prompt, initial value the Part's name. One of them is titled **`Save "Assembly"
     as…`**: an older run's assembly, which looks exactly like the open one. Typing the new name you want for "the top-level
     assembly" there writes **the older assembly** to that file.
   - The prompt (`showRelativePathPromptDialog`) only checks the **disk** for clashes. It cannot see paths already given to other
     Parts in the same Save All. In a folder just switched to, nothing is on disk yet, so no warning shows. In
     `AssemblyDocumentClient.saveAll` the writes go in `_placedFirst` order: the open assembly's tree first, then the newly
     prompted Parts. So a stale Part given the same file name as the open assembly **overwrites the assembly's file after it
     was written**.
   - The other route, Save As > Change Folder with the **same file name**: `_saveFocusedPartAs` compares only the path
     (`newPath == currentPath`) and not the folder, so it falls into `_saveFocusedPart()`. That **silently** auto-names every
     stale Part (`_autoAssignPath(root, partName, ...)`: "Assembly.didsa", "Base plate.didsa", ...) and writes them all into the
     new folder, next to the real files. The folder then holds an `Assembly.didsa` that is an older run's assembly.
5. **Changing folder in Save As and cancelling leaves the session half-moved.** `_saveFocusedPartAs`'s `onRootChanged` sets
   `_projectRoot` at once. If the dialog is then cancelled, the session points at the new folder, while
   `_relativePathByPartId`, `_rootFileRoot` and the changed-on-disk stamps all describe the old one. The next Save All writes into
   the new folder without saying so.

Either route ends with a file named like the new assembly but holding an older Part's tree. That matches "it had the geometry of
a part I created a while ago in the same backend session". The owner's suspicion of Save All is right. The deeper fault is that
the client treats "the backend session" as "the project", and nothing on the AI side keeps those two the same.

**VR impact.** The VR client opens files with a full-replace import, so it does not collect stale Parts the same way. But the
backend has **one** document for every client. A headset paired to this session ("Connect a headset…") after step 3 gets the
backend's root (step 2), the old multi-body Part, not the assembly on the flat screen. W1 item 1 fixes that too, because the
session then really is the saved assembly. `scripts/project_save.gd` also saves every Part in the session; its names cannot
clash, so this only matters for tidiness (W5).

## 2. The fix that is in this branch

- **AI plan screen overflow** (`client/lib/ai/ai_modelling_screen.dart` `_buildManifestConfirm`): the "Assembly" dropdown is
  `isExpanded: true` and every item's text ellipsises. The Back / Confirm button row is an `OverflowBar`, so it wraps on a narrow
  screen or with large system text, instead of overflowing.
- **Test**: `ai_modelling_screen_orchestration_test.dart`, "the assembly-target dropdown fits a phone-width panel with a long
  file name" (360 px wide, one existing file with a long path, picks it). It **fails on the old code** (the dropdown overflows by
  1137 px in the test font, the button row by 223 px) and passes now. All 328 `test/ai_*_test.dart` tests pass; `flutter analyze`
  is clean on the changed files.
- **Not checked:** how it looks on a real phone. (The chat panel above the plan also overflowed vertically at 360 x 780 in the
  test font. The test uses a tall screen so it only checks width; whether the chat panel overflows on a real short screen was not
  looked at.)

## W1. Save writes only the open project (Flutter; the data-loss bug)

1. **"Open Assembly" opens the saved file.** In `_openAssembly`, every file of the run is already on disk. Open it the way
   File > Open does: `AssemblyDocumentClient.openAssembly(root, assemblyPath)` (a full-replace import of exactly that tree, root
   included), then push `PartScreen` with `opened.rootPartId`, `opened.relativePathByPartId` and the root. Use the composed route
   `PartScreen` already uses for an opened project (search `_openComposedProject` / `initialRelativePathByPartId`) so the
   changed-on-disk stamps and `_rootFileRoot` are seeded as for any opened file. This drops the stale Parts and makes the backend
   root the assembly (fixes the VR pairing case too). If the open fails (a reference not found), say so and fall back to today's
   push.
2. **A fresh document when a new top-level Assembly-mode run starts** (from the tool chooser, `widget.existingPartId == null`,
   not "insert into an existing assembly"; that path already does a full-replace `openAssembly`). Do it the way `_generate` does,
   in `_confirmManifestAndGenerateAll` before the first `_runPartCycle`. Guard: if this screen made a model that was never saved
   (multi-body `_generatedPartId`, or an unsaved earlier orchestration), ask first (Save it in the editor / Discard / Cancel).
   Multi-body mode already discards silently today; give it the same question.
3. **The project is the root's tree.** A new pure helper in `client/lib/assembly/save_all.dart`:
   `Set<String> projectPartIds(Map payload, String rootPartId)` returns the root plus every Part reachable through
   occurrences' `resolved_part_id`, transitively, and is safe against cycles. Use it in:
   - `_onSaveAllPressed`: prompt for and save only those Parts (W2 replaces the prompts; until then the loop just skips the rest);
   - `_saveFocusedPart`: the `names` / auto-path / targets loops take only project Parts, plus the focused Part, which is always
     in the tree;
   - `_saveFocusedPartAs` (root branch): write only project Parts' entries of `_relativePathByPartId`.
   Parts outside the tree are never written or offered by any save (owner's answer 4).
4. **No two Parts on one file.** Two parts:
   - The Save All prompt (until W2) and `_autoAssignPath` treat paths already given in this run as taken. Compare them with
     `nativeBaseNameKey` / `findNativeNameCollision`, as the disk check does.
   - Belt and braces: `AssemblyDocumentClient.saveAll` refuses before writing anything if two part ids map to the same
     `nativeBaseNameKey`. It throws a `StorageException` naming both Parts. This alone would have stopped the overwrite.
5. **Save As and folders.**
   - `_saveFocusedPartAs`: `newPath == currentPath` is "just a Save" only when the folder is the same (compare
     `root.persistedKey` with `initialRoot.persistedKey`). Another folder with the same name takes the "new file" branch: write
     the project's files there, the reminted root, then reopen.
   - `onRootChanged` no longer sets `_projectRoot` at once. Keep the chosen root locally and commit it only after a successful
     write (as `_firstSaveIntoProject` already does for a first save).
6. **Tests** (`part_screen_test.dart` or `assembly_document_client_test.dart`, with the fakes those files already use). Each should
   **fail first** on `main`:
   - a session holding a root assembly, its two parts and an unrelated stale Part named "Assembly": Save All writes three files,
     and the stale Part is never prompted for or written;
   - `saveAll` with two ids on one path throws and writes nothing;
   - Save As to another folder with the same name writes into the new folder and reopens; Save As with Change Folder, then
     Cancel, leaves `_projectRoot` as it was;
   - `projectPartIds`: nested sub-assembly, a cycle, an occurrence with no `resolved_part_id`;
   - AI: after a run, `_openAssembly` imports the saved assembly (the fake document API sees `importNative` with that root).

## W2. Save All: save this assembly in place, in one dialog (Flutter UX)

Owner's answer 4: Save All and "save everything somewhere else" are two different functions. **Save All** overwrites the open
assembly's own files (the root and every Part it places, at any depth) to keep unsaved changes. Moving or copying to another
folder is **W6**. Today Save All is a prompt per un-named Part, with no indication of what will be written. Replace that with
one dialog (`client/lib/viewport3d/save_all_dialog.dart`, new):

- **Header:** "Save all in <folder display name>". There is no Change folder here; the dialog has a "Save all as copies…" link
  that opens W6. A session with no project folder yet asks for one first, as today (`_ensureProjectRoot`).
- **One row per project Part** (W1 `projectPartIds`, nothing else): the Part's name, its file name, and a status: *new* (no
  file yet), *changed*, *unchanged*, *changed on disk*. Fold `changedOnDisk` / S0-8 into the row instead of asking afterwards,
  with Overwrite / Keep theirs per row. Only *new* rows have an editable file name; a proposed name comes from the Part's name,
  unique against the disk **and** the other rows. Duplicate or invalid names show red on the row and disable Save. *Unchanged*
  rows are listed but not written ("N unchanged").
- **Buttons:** Cancel · Save N files. The summary snackbar names the folder.
- **Server projects:** the same dialog.
- The plain Save path (`_saveFocusedPart`) stays silent, as designed. It only gains W1's tree filter.

Tests: widget tests for the dialog (rows, unchanged rows not written, duplicate names disable Save, a changed-on-disk row's
choice), and one `part_screen_test` showing Save All goes through it.

## W3. AI Assembly mode: name once, choose the folder up front (Flutter UX)

1. **Folder on the plan screen.** The AI screen keeps its own `_projectRoot` (seeded from `widget.projectRoot`; all 10
   `widget.projectRoot` reads switch to it). The plan panel's first line: "Saving to: <folder>" plus **Change folder…**. A change
   reloads `_existingAssemblyFileOptions` and the existing-files summary sent to the model, and re-checks every proposed file
   name below. `_openAssembly` uses the new root.
2. **File names on the plan screen.** Owner's answer 3: keep the `PREFIX_NNN` style (`nextAvailablePartName`), and add two
   optional fields at the top of the plan panel, **File name prefix** and **File name suffix**, for project information
   (e.g. `P1234-` and `-A` give `P1234-PLATE_001-A.didsa`). Each part row shows a **File name** next to Name / Type prefix,
   computed live as prefix + `PREFIX_NNN` + suffix. The user can edit it; once edited, it stops following. The sequence is
   counted among existing files with the **same** affixes, and among the other rows: extend `nextAvailablePartName` with
   `fileNamePrefix` / `fileNameSuffix` parameters, with unit tests in `ai_part_naming_test.dart`. Remember the last-used affixes
   per project folder (shared preferences keyed by `root.persistedKey`). Add rows for the **top-level assembly** (Name and File
   name, default `ASSEMBLY_NNN` with the affixes; the Part is created with the typed Name, not "Assembly") and for each
   **sub-assembly** (today shown as read-only text). Invalid or duplicate names disable Confirm.
3. **No second prompt.** `_savePartAfterExecution`, the sub-assembly save and `_saveAssemblyAfterExecution` write straight to the
   confirmed file names. The per-part dialog opens only when the name has become taken since the plan was confirmed (a file
   appeared meanwhile), or when the user ticks "Ask before saving each file" on the plan screen (off by default). Insert-into-
   existing keeps its overwrite confirmation, shown once on the plan screen ("will update <file>").
4. Tests: in `ai_modelling_screen_orchestration_test.dart`, a two-part run with a prefix and suffix saves
   `<prefix>PLATE_001<suffix>.didsa` etc. and the assembly under its plan-screen file name with **no** dialog, and the assembly
   Part carries its typed name; a clash at save time opens the dialog; Change folder on the plan screen saves
   into the new folder.

## W4. Settings from the File menu, mid-project (Flutter UX)

- **File > Settings…** in both menus: the touch `PartToolbar` File list and the desktop `menu-file`. It opens a session-settings
  screen (new, `client/lib/viewport3d/session_settings_screen.dart`) that reuses the existing screens and adds nothing new:
  - **Cloud storage** (the store part of `home/storage_screen.dart`: address, key, device name). Check that
    `RemoteStorageService` reads the new settings at once (`isConfigured => _settings()` suggests it does). While a server project
    is open, changing the store needs a warning, and is refused while saves are queued for it ("send or discard the waiting saves
    first").
  - **Project folder:** shows the current one, with "Save all as copies…" (W6) as the way to another folder.
  - **AI provider** and **AI system prompt** (`AiProviderSettingsScreen`, `AiSystemPromptSettingsScreen`), **Sketcher**,
    **Mesh viewer**, **Controls**, **Background, colour and scene**, **Connect a headset**.
  - **Backend server:** shown read-only ("Connected to <address>. To change it, Exit to the home screen.").
- The "Set up cloud storage first: File > Exit, then Storage on the home screen." message (`_onServerProjectsPressed`) opens the
  Cloud storage settings instead.
- Desktop: the Options menu keeps its entries; add "Settings…" at its end as well.
- Tests: the menu entry opens the screen; changing the store address with no server project open takes effect for File > Open >
  Cloud storage without a restart; with queued saves it is refused.

## W5. VR: save only the open project (VR, small, optional)

`scripts/project_save.gd` `save()` writes every Part in `session.parts`, giving new ones `<name>.didsa`. Add the same
reachability rule as W1 (root plus Parts reachable through occurrences' `resolved_part_id`, cycle-safe). Report skipped Parts in
the result (`"outside"`) and in `ProjectSave.summary`, and do not write them. Test in the existing `project_save` headless test
(a session with an unreachable Part writes no file for it). Low priority: the VR client's own sessions come from a full-replace
import. This only matters when the shared backend document gained Parts from another client.

## W6. Save all as copies (Pack and Go) and the two kinds of Save As (Flutter UX)

Owner's answers 2 and 4: like SOLIDWORKS, a copy can be **opened** (you carry on in the copy) or the original can be **kept
open** (you carry on in the original). And copying the whole assembly to another folder is its own function, the start of a
"Pack and Go" that may grow later.

1. **File > Save all as copies…** (both File menus, and the link in W2's dialog). A dialog:
   - **Destination folder** (the folder picker, local), default the current one.
   - **File name prefix / suffix** (same fields and meaning as W3's, applied to every copy; e.g. a `-rev2` suffix copied into the
     same folder).
   - One row per project Part (W1 `projectPartIds` only): Part name, original file, **new file name** (editable; default prefix +
     original name + suffix). Every row is copied in this first version. Leaving some Parts out, so the copy points at the
     original files, is a later Pack and Go step: it needs references across folders.
   - Clash check against the destination and the other rows, as in W2.
   - **After copying:** ( ) **Open the copy** · ( ) **Keep working on the original** (default: keep the original, the SOLIDWORKS
     "copy and continue").
   - **Identity:** the copies get **new ids**, so copy and original can meet in one assembly later. Remint the **whole tree in one
     payload**: take the full export, keep only project Parts, stamp `external_ref`s to the new paths (`stampExternalRefs`), then
     run `remintNativeIdentity` on that one payload (it rewrites every reference to an old id, including parents' `ref_part_id` /
     `resolved_part_id`, so the files stay consistent with each other). Import it (`importNative`), write each Part with
     `savePart` at its new path, then either **open the copy** (`_openComposedProject` on the new root file, as the root Save As
     does) or **re-import the original snapshot** taken at the start, which leaves the session as it was: same ids, still dirty
     if it was. If any write fails, re-import the original snapshot and report what was written.
2. **Save As of the root** gets the same choice: "Open the copy" (today's behaviour: reopen) or "Keep working on the original"
   (write the reminted copy and its components, re-import the snapshot, keep the session, show "Saved a copy as …"). Save As of a
   sub-component already keeps the original; leave it.
3. Save As's own Change Folder stays (one file). W1 item 5 has already fixed its folder handling.
4. Tests: copying a root with two parts and a nested sub-assembly into another folder writes four files whose ids are all new and
   whose references resolve (compose the new root file and check the tree); "keep original" leaves `_relativePathByPartId`,
   `_projectRoot` and the dirty state unchanged; "open the copy" opens the new root; prefix/suffix names; a failed write restores
   the session.

## Owner's answers (18 Dec 2026)

1. After Change Folder in Save As they **pressed Cancel** (Save All has no folder choice, so this was the way to change folder).
   Save All then asked about unexpected names, mostly generic, which they accepted, and the number of files written seemed too
   high. That matches steps 4 and 5 exactly: stale Parts written into the new folder under generic names.
2. Copy and open versus copy and continue: **both**, as in SOLIDWORKS → W6.
3. AI file names: **keep `PREFIX_NNN`**, with an optional **prefix and suffix** for project information → W3 item 2 (and W6 uses
   the same fields).
4. Parts not in the open assembly: **never** include them. Split the function in two: **Save All** (overwrite the open assembly's
   and its children's files to keep unsaved changes; W2) and **Save all as copies** (Pack and Go; W6).

## Original questions (answered above)

1. In the faulty run: after **Change Folder** in Save As, did you press **Save As** or **Cancel**? And in Save All, were you asked
   `Save "Assembly" as…` (or other names you did not expect)? Was that where you typed the new name? (Tells us which route in
   step 4 it was; the fix covers both.)
2. Save All > Change folder: should the project **move** (same Part ids; the old folder's files are left as they were) or be a
   **copy** with new ids, like Save As? *Default: move, same ids.*
3. AI file names: from the **name** you type ("Base plate.didsa") or the current **`PREFIX_NNN`** convention ("PLATE_001.didsa")?
   *Default: the name; the type prefix stays as a hint to the model.*
4. Parts not in the assembly: offer them in Save All, unticked (W2), or never show them? *Default: offer, unticked.*

## Worker session briefs

Order: **W1 first, alone** (it touches `part_screen.dart`, `save_all.dart`, `assembly_document_client.dart` and the AI screen).
Then **W2** and **W3** side by side (`part_screen.dart` versus `ai_modelling_screen.dart`). Then **W6** (after W2 and W3: it
reuses W2's row and clash logic and W3's prefix/suffix naming), then **W4** (`part_screen.dart` and `part_toolbar.dart`). **W5**
any time (VR repo). Each starts from `main` once this branch is merged. After each session,
its PR gets `/code-review high`, and the commit that fixes the review gets `/code-review medium`.

Size, to choose the model by: **W1 medium** (a 34k-line screen, a data-loss fix, needs careful tests); **W2 medium**; **W3
medium**; **W6 medium-large** (whole-tree remint, two outcomes, restoring the session on failure: a strong model); **W4
small-medium**; **W5 small**.

### Brief W1: Save writes only the open project

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client in client/. Read docs/status.md and docs/bug-report-2026-12-18-plan.md sections 1 and W1
(follow W1; write down any place you depart from it and why).

Bug: Save / Save All write every Part in the backend session, not just the open assembly's tree. After several AI Modelling runs
the session holds stale Parts (one named "Assembly" per run); Save All prompts for them and can give one the open assembly's file
name, overwriting it.

Do W1 items 1-6: (1) AiModellingScreen._openAssembly opens the saved assembly with AssemblyDocumentClient.openAssembly (full
replace) and pushes PartScreen as an opened project; (2) a fresh document at the start of a new top-level Assembly-mode run, asking
first if this screen holds an unsaved model; (3) projectPartIds() in save_all.dart, used by _onSaveAllPressed, _saveFocusedPart and
_saveFocusedPartAs; (4) no two Parts on one file (the prompt and _autoAssignPath see this run's paths; saveAll refuses duplicates
before writing anything); (5) Save As compares the folder too, and commits a changed folder only after a successful write; (6) the
tests listed, each failing first on main.
Run flutter analyze and the whole flutter test suite. Add a docs/status.md entry and a "W1 as built" section in the plan. Commit on
your branch, push, open a PR. Say in the PR what you could not verify (nothing was run on a device or with a real AI provider).
```

### Brief W2: Save All saves this assembly in place, in one dialog

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client. Read docs/bug-report-2026-12-18-plan.md sections W1 ("W1 as built" too), W2 and the
owner's answers. W1 must be merged first.

Task: replace Save All's per-Part prompts with one dialog (client/lib/viewport3d/save_all_dialog.dart) that saves the open
assembly and every Part it places, in place: header "Save all in <folder>" (no Change folder; a "Save all as copies…" link that
W6 will wire, hidden until then), one row per project Part only (name, file name editable for new rows, status
new/changed/unchanged/changed on disk with a per-row Overwrite / Keep theirs), unchanged rows not written, duplicate or invalid
names disable Save, Cancel / Save N files. Wire it into PartScreen._onSaveAllPressed; keep AssemblyDocumentClient.saveAll as the
writer (fold its onChangedOnDisk question into the rows). Tests as listed in W2. Run flutter analyze and the whole suite. Status
entry plus "W2 as built". Commit, push, open a PR, say what you could not verify.
```

### Brief W3: AI Assembly mode names once and chooses the folder up front

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client, client/lib/ai/ai_modelling_screen.dart. Read docs/bug-report-2026-12-18-plan.md section
W3 (and "W1 as built": W1 changed _openAssembly and the start of a run). W1 must be merged first.

Task: (1) the screen keeps its own project root, shown on the plan panel with Change folder… (reloads the existing-assembly options
and the files summary); (2) optional File name prefix / suffix fields on the plan panel (remembered per folder), and a File name on each part
row, the top-level assembly and each sub-assembly (default prefix + PREFIX_NNN + suffix, sequence counted among files with the
same affixes and the other rows; extend nextAvailablePartName; the assembly Part is created with its typed name, not
"Assembly"); (3) the per-part save dialog opens only on a clash at save time or when "Ask before saving each file" is ticked.
Tests as listed in W3. Run flutter analyze and the whole suite. Status entry plus "W3 as built". Commit, push, open a PR, say what
you could not verify (no real AI provider, no device).
```

### Brief W6: Save all as copies (Pack and Go) and the two kinds of Save As

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client. Read docs/bug-report-2026-12-18-plan.md sections W6 and the owner's answers, and "W1/W2/W3
as built". W2 and W3 must be merged first.

Task: (1) File > Save all as copies… (both File menus, and W2's dialog link): destination folder, file name prefix/suffix (W3's
naming), one row per project Part with an editable new name, clash checks, and "Open the copy" / "Keep working on the original"
(default keep). The copies get new ids by reminting the whole project tree in ONE payload (stampExternalRefs to the new paths,
then remintNativeIdentity), importing it, writing each Part with savePart, then opening the copy or re-importing the original
snapshot. A failed write restores the original snapshot. (2) Save As of the root offers the same two outcomes. Tests as listed in
W6, including a compose of the copied root file. Run flutter analyze and the whole suite. Status entry plus "W6 as built".
Commit, push, open a PR, say what you could not verify.
```

### Brief W4: File > Settings mid-project

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client. Read docs/bug-report-2026-12-18-plan.md section W4. W6 must be merged first (all touch
part_screen.dart).

Task: add File > Settings… to the touch PartToolbar File list and the desktop File menu (and at the end of Options). It opens
client/lib/viewport3d/session_settings_screen.dart, which links the existing screens: cloud storage (the store part of
home/storage_screen.dart; refuse a change while saves are queued for an open server project, warn while one is open), AI provider,
AI system prompt, sketcher, mesh viewer, controls, scene, connect a headset, and the backend address read-only. Make
_onServerProjectsPressed's "set up cloud storage first" open the cloud storage settings. Verify the store change takes effect
without a restart. Tests as listed in W4. Run flutter analyze and the whole suite. Status entry plus "W4 as built". Commit, push,
open a PR, say what you could not verify.
```

### Brief W5: VR saves only the open project

```
Repo DIDSA-UK/DIDSA-VR (Godot 4.7, GDScript). Read CLAUDE.md, tests/README.md and DIDSA-CAD
docs/bug-report-2026-12-18-plan.md section W5.

Task: scripts/project_save.gd save() writes only the root Part and Parts reachable from it through occurrences' resolved_part_id
(cycle-safe); others are reported as "outside" in the result and in ProjectSave.summary and not written. Add the case to the
existing project_save headless test (it must fail first). Run tests/ci.sh. Update docs/status.md. Commit, push, open a PR.
```
