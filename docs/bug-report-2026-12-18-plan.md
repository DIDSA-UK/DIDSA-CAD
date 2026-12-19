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

## W1. Save writes only the open project (Flutter; the data-loss bug; done, see "W1 as built")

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

### W1 as built (18 Dec 2026, this branch, in the investigating session)

- **`save_all.dart`:** `projectPartIds` (the root plus everything placed under it, at any depth, safe against cycles),
  `onlyProjectParts` (the payload cut down to those Parts, with a given root and no legacy top-level `hidden_feature_ids`),
  `findSharedFile` (two Part ids whose files would be the same one, compared by `nativeBaseNameKey`).
- **`AssemblyDocumentClient.saveAll`** throws a `StorageException` naming both Parts when `findSharedFile` finds a pair. It
  throws before importing or writing anything. `_onSaveAllPressed` catches it and shows the message.
- **`_onSaveAllPressed`** prompts for and saves the root's tree only. The prompt gets `reservedPaths` (the names other project
  Parts already have in this run). **`showRelativePathPromptDialog(reservedPaths:)`** refuses such a name: an error, and Save
  is disabled.
- **`_saveFocusedPart`:** auto-naming and writing cover the root's tree and the focused Part only.
- **`_saveFocusedPartAs`:**
  - Change Folder no longer sets `_projectRoot`; the picked folder is only where this Save As writes.
  - `newPath == currentPath` is a plain Save only in the same folder (`persistedKey`).
  - A sub-component in another folder is always "Save a copy".
  - The root branch writes the root's tree only.
- **AI `_openAssembly`** (now async): `exportNative()`, then `importNative(onlyProjectParts(session,
  projectPartIds(session, assembly), rootPartId: assembly))`, then the push as before. Ids do not change, so the path map is
  still right. An `ApiException` shows a snackbar and still opens.
- **Departures from W1 above:**
  - Item 1 trims the live session instead of reopening from disk. `openAssembly` hangs in widget tests (real `FileCache`; see
    the note in `ai_modelling_screen_orchestration_test.dart`). Both give the same session, and the trim keeps the ids, so
    nothing else changes.
  - Item 2 (a fresh document when a run starts) was **not done**. The trim makes it unnecessary for saving, and it would need
    an "unsaved model" question. Until a reset happens, the backend holds the earlier runs, which only matters for memory.
- **Tests** (each failed on the old code first):
  - `assembly_document_client_test.dart`: the helpers (+4) and the refused shared file (+1);
  - `relative_path_dialog_test.dart`: a reserved name is refused (+1);
  - `part_screen_test.dart`, group "W1 (bug report 2026-12-18)" (+3): Save All neither asks about nor writes a stale Part;
    plain Save does not give it a file; Change Folder then Cancel in Save As keeps the folder (`_FolderRecordingStorage`
    records the folder of each write);
  - `ai_modelling_screen_orchestration_test.dart`: the end-to-end test checks that Open Assembly imports exactly the new
    tree, with the assembly as root.
- Whole `flutter test`: 5389 passed, 68 skipped; `flutter analyze` clean.
- **Not tested:** Save As of the root to another folder under the same name. It now takes the copy-and-reopen branch, whose
  reopen goes through `openAssembly` (the same widget-test hang). Nothing was run on a device or with a real AI provider.

#### Review of W1 (`/code-review high` on PR #483)

Five findings, all on this change, all fixed:
1. **Open Assembly dropped Parts the AI screen still refers to.** These are the stopped run's retry Part, the Undo banner's
   Part, and a multi-body result. They are now kept, outside the tree; Save never writes them. *Not tested: setting those ids
   needs a multi-body run in the same widget test.*
2. **An assembly no longer in the session emptied it.** This happens when it was reopened from its file under new ids. Now
   Open Assembly does nothing to the session and says to use File > Open.
3. **A second tap during the trim trimmed and opened twice.** The button is off while it runs (`_openingAssembly`).
4. **Plain Save left a never-written Part outside the tree marked unsaved for ever.** For example, a new component whose
   placement was then deleted. Save now drops such Parts from the unsaved sets. If one is placed again, it has no file, so the
   next Save writes it.
5. **Two project Parts already on one file made every Save All refuse.** Save All now asks for another name for the second
   one (with `reservedPaths`), and saves.

Tests: `part_screen_test.dart` +2 (findings 4 and 5) and `ai_modelling_screen_orchestration_test.dart` +2 (findings 2 and 3).
Each failed on the code before the fix.

#### Review of the fix commit (`/code-review medium` on `99a0960`)

Six findings, all fixed:
1. **The clash prompt could rename the root.** It took whichever Part came second, and the root then left its own file to the
   other Part: the original failure. The root now always keeps the file. (Test: the shared-file test now has the root second.)
2. **Dropping "outside the tree" marks lost edits to an already-saved component whose placement was deleted.** Save and Save
   All now also write a Part outside the tree that already has its own file and unsaved edits, in place (`_savablePartIds`).
   Only a Part with no file of its own loses its marks. *Not tested: it needs an edit inside a component in a widget test.*
3. **A root missing from the export made every other Part "outside" and cleared their marks.** `_savablePartIds` now returns
   null (no filtering) when the root is not in the export. *Not tested.*
4. **An export of an unexpected shape made Open Assembly refuse for good.** With no Parts read, it opens without the trim. (Test.)
5. **Open Assembly caught only `ApiException`.** Any error now shows the "without tidying" note and still opens.
6. **A name chosen in the clash prompt was the session's before its file was written.** It is now recorded only for a file
   Save All wrote or queued. *Not tested.*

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

**Built (18 Dec 2026).** Departures: no "Save all as copies…" link yet (W6); `saveAll` gained `knownPathsByPartId` so unchanged Parts' files are still stamped into references; a Part that shares a file with another (not the root) is a *new* row asking for another name; the dialog opens even when every row is unchanged (Save is then off).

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

**Built (18 Dec 2026).** All four items; the panel's file-name fields and the "Ask before saving each file" checkbox are in `ai_modelling_screen.dart`, tests in `ai_modelling_screen_orchestration_test.dart` and `ai_part_naming_test.dart`. Not run with a real AI provider or on a device.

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

**W4 as built (18 Dec 2026):** `viewport3d/session_settings_screen.dart` (new) is reached from File > Settings… (touch list before Exit via `PartToolbar.onSettings`; desktop `menu-file` and the end of `menu-options`). Cloud storage is read live by `RemoteStorageService` (from `ApiConfig` on every call), so no restart is needed; with a server project open the row asks first, and is refused while `statusOf(root).value.toSend > 0` (the refusal is at the row, not inside `StorageScreen`). "Project folder" is not in this screen (W6's "Save all as copies…" is in File). The stale "File > Exit, then Storage" message is now `StorageScreen` in `_onServerProjectsPressed` and `_onCopyToServerPressed`. Not verified: no device; how it reads on a phone.

## W5. VR: save only the open project (VR, small, optional)

`scripts/project_save.gd` `save()` writes every Part in `session.parts`, giving new ones `<name>.didsa`. Add the same
reachability rule as W1 (root plus Parts reachable through occurrences' `resolved_part_id`, cycle-safe). Report skipped Parts in
the result (`"outside"`) and in `ProjectSave.summary`, and do not write them. Test in the existing `project_save` headless test
(a session with an unreachable Part writes no file for it). Low priority: the VR client's own sessions come from a full-replace
import. This only matters when the shared backend document gained Parts from another client.

**W5 as built (18 Dec 2026, DIDSA-VR branch `claude/funny-wright-52byaa`):** `ProjectSave.save()` writes only the Parts reachable from the root; the others are in the result's `outside` and `summary()` counts them. No headset run.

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

**Built (18 Dec 2026).** Items 1 and 2 (`save_copies_dialog.dart`, `PartScreen._writeTreeCopy`, `_onSaveAllAsCopiesPressed`, `_saveRootCopyKeepingOriginal`). Departures: W3's `nextAvailablePartName` counts a sequence, so the copy names are prefix + original base name + suffix (`copyRelativePath`); Save As of the root starts on "Open the copy" (today's behaviour); components get automatic names there; no link in W2's dialog (no hook); "Open the copy" only tested as a request. Not run on a device.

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

W1 is done (above). The rest is four sessions. **A** and **B** can run side by side (different files). **C** after both, then
**D**. Every session starts from `main` once branch `claude/relaxed-hypatia-0oqwk3` is merged.

**Keeping tokens down** (every brief says this too):
- **Do not read `docs/status.md`:** it is about 270k tokens. Append your entry after reading only its end (`tail -30`).
- `part_screen.dart` is about 430k tokens. Never read it whole. Jump to the line numbers given (they are from this branch and
  drift a little after merges, so `grep -n` the symbol if a line is off), and read about 200 lines around each.
- Run only the named test files while working. Run the full `flutter test` once at the end, and keep only the last lines of its
  output (`2>&1 | tail -30`).
- No separate "as built" write-up: a status entry of at most 8 lines, plus a short note in this plan's section if you departed
  from it.

**Models and reviews:**

| Session | Contents | Model | Review of the PR / of the fix commit |
|---|---|---|---|
| A | W2: Save All dialog | Sonnet | `/code-review medium` / `low` |
| B | W3: AI naming and folder | Sonnet | `/code-review medium` / `low` |
| C | W6: Save all as copies, Save As choices | Opus (or Sonnet if you accept more review rounds) | `/code-review high` / `medium` |
| D | W4: File > Settings; W5: VR save rule | Sonnet (Haiku for W5 alone) | `/code-review medium` / `low` |

Tools: Flutter 3.47.9 via `DIDSA-VR/tools/setup_test_env.sh flutter`, then `source /opt/tools/env.sh`. Godot for W5:
`setup_test_env.sh godot`.

### Brief A: Save All saves this assembly in place, in one dialog (W2)

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client in client/. Read only docs/bug-report-2026-12-18-plan.md sections W2, "W1 as built" and
"Owner's answers". Do NOT read docs/status.md (270k tokens; tail -30 it to append your entry). Do NOT read part_screen.dart whole
(430k tokens): read ~200 lines around the lines below; grep -n the symbol if a line has drifted.

Task: replace Save All's per-Part name prompts with ONE dialog, new file client/lib/viewport3d/save_all_dialog.dart.
- Rows: the Parts PartScreen._savablePartIds(export) returns (the root's tree, plus an unplaced Part with its own file and
  unsaved edits; null means the root is not in the export: then every Part, as before). Keep _onSaveAllPressed's clash prompt
  (two Parts on one file: never rename the root; record a new name only once written), folded into the dialog's rows. Each row: Part name, file name, status:
  new (no entry in _relativePathByPartId, or _neverWrittenPartIds), changed (_unsavedPartIds), unchanged, changed on disk
  (AssemblyDocumentClient.changedOnDisk). Only "new" rows have an editable file name. The default is the Part name made unique
  against the folder listing AND the other rows; use the same rule as _autoAssignPath (part_screen.dart:17053). Validate with
  validateProjectRelativePath plus findNativeNameCollision against the other rows; an invalid or duplicate name shows red and
  disables Save. A changed-on-disk row gets Overwrite / Keep theirs (default Keep theirs).
- Header "Save all in <root.displayName>". No Change folder. Buttons: Cancel, "Save N files" (N = rows to write: new + changed +
  changed-on-disk rows set to Overwrite; unchanged rows are not written).
- Returns a result object: path per Part id for the rows to write, and the set of changed-on-disk paths to skip.
- Wire it into _onSaveAllPressed (part_screen.dart:17089). Keep the export, _applyPendingFileRenames and the rest. Call
  AssemblyDocumentClient.saveAll (client/lib/assembly/assembly_document_client.dart) with only the rows to write, and
  onChangedOnDisk answering from the dialog (skipChanged if any row is Keep theirs, else overwrite), so the old
  showChangedOnDiskDialog (lib/storage/server/sync_conflict_dialog.dart:106) no longer opens from Save All. Server projects
  (ServerProjectRoot): same dialog, no changed-on-disk status (changedOnDisk is always empty there).
- Tests: new test/save_all_dialog_test.dart (rows and statuses, a duplicate name disables Save, unchanged rows are not counted,
  Keep theirs). In test/part_screen_test.dart, update the tests that drive Save All. grep -n "Save All'" for the call sites, the
  group "Shared storage S0-8" (keys changed-on-disk-dialog / changed-skip / changed-overwrite / changed-cancel) and the group
  "W1 (bug report 2026-12-18)". Change them to drive the new dialog; keep what each one checks.
- Run: flutter analyze; flutter test test/save_all_dialog_test.dart test/part_screen_test.dart test/assembly_document_client_test.dart;
  then flutter test 2>&1 | tail -30.
Docs: a status entry of at most 8 lines at the end of docs/status.md, and one line under W2 in the plan saying it is built (and
any departure). Commit on your branch, push, open a PR. Say what you could not verify (no device run).
```

### Brief B: AI Assembly mode names once, with prefix/suffix, and chooses the folder up front (W3)

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client, client/lib/ai/ai_modelling_screen.dart (~48k tokens; reading the parts below is
enough). Read only docs/bug-report-2026-12-18-plan.md sections W3 and "Owner's answers". Do NOT read docs/status.md (tail -30
it to append your entry).

Task:
1. Folder: add a State field _projectRoot seeded from widget.projectRoot, and replace every widget.projectRoot read (lines 501,
   514, 527, 1086, 1504, 1591, 1740, 2484, 2863, 2957) with it. On the plan panel (_buildManifestConfirm, line 3422) add a first
   line "Saving to: <displayName>" and a "Change folder…" button: widget.storageService.pickOrCreateProjectRoot(), where a
   StorageException means cancelled. On change, call _loadExistingAssemblyFileOptions() (line 512) and refresh
   _availableComponentFilesSummary (line 505), then recompute the default file names.
2. Names: keep nextAvailablePartName's PREFIX_NNN (client/lib/ai/ai_part_naming.dart). Extend it with optional
   fileNamePrefix / fileNameSuffix: the sequence counts only existing names with the same affixes, and the result is
   prefix + PREFIX_NNN + suffix. Unit tests go in test/ai_part_naming_test.dart.
   - Plan panel: add "File name prefix" and "File name suffix" fields at the top. Remember them per folder in
     SharedPreferences, key 'ai_file_affixes:' + root.persistedKey.
   - _buildManifestPartRow (line 3545): add a File name field per part. The default is computed live from prefix, the type
     prefix and suffix, unique against the folder and the other rows; once the user edits it, it stops following.
   - Add rows for the top-level assembly (Name, default "Assembly", and File name, default ASSEMBLY_NNN with the affixes) and
     a File name per sub-assembly (manifest.subAssemblies; today they are read-only text).
   - Invalid or duplicate names disable Confirm.
   - _confirmManifestAndGenerateAll (line 1338) stores the confirmed file names, and the assembly name, in State.
3. No second prompt:
   - _savePartAfterExecution (1423), _saveSubAssemblyAfterExecution (2124) and _saveAssemblyAfterExecution (1677) save
     straight to the confirmed name.
   - The showRelativePathPromptDialog there opens only if the name is now taken on disk
     (findNativeNameCollision against storage.listNativeFiles), or if a new "Ask before saving each file" checkbox on the plan
     panel (default off) is ticked. Keep their cancel/retry handling for that case.
   - The assembly Part is created with the typed name: createPart('Assembly') at line 1875 becomes the confirmed name.
   - Insert-into-existing (_assemblyTargetRelativePath) keeps its file; show "will update <file>" on the plan panel.
4. Tests: test/ai_modelling_screen_orchestration_test.dart has 14 expectations of 'Save "…" as…' / 'Save assembly as…' dialogs
   (grep "as…'"). Update them: a normal run now opens no dialog, and files are named <prefix>PLATE_001<suffix>.didsa. Add tests:
   - the affixes, and a typed assembly name reaching createPart;
   - a clash at save time opens the dialog;
   - Change folder saves into the new folder (the fake storage keys files by path: record the root in writeFile as
     _FolderRecordingStorage does in test/part_screen_test.dart);
   - the checkbox brings the dialogs back.
- Run: flutter analyze; flutter test test/ai_*_test.dart; then flutter test 2>&1 | tail -30.
Docs: a status entry of at most 8 lines, and one line under W3 in the plan. Commit, push, open a PR. Say what you could not
verify (no real AI provider, no device).
```

### Brief C: Save all as copies (Pack and Go) and the two kinds of Save As (W6)

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client. Read only docs/bug-report-2026-12-18-plan.md sections W6, "W1 as built" and "Owner's
answers", plus the lines in the plan that say W2 and W3 are built. Do NOT read docs/status.md (tail -30 it). Do NOT read
part_screen.dart whole: work around _saveFocusedPartAs (~13027), _openComposedProject (~13451), _rootClientExtras / _extrasFor
(~12494), _onSaveAllPressed (~17089), _buildDesktopMenuBar (~31300); grep -n the symbol if a line has drifted.

Task:
1. File > "Save all as copies…" in the touch File list (client/lib/viewport3d/part_toolbar.dart, after 'Save All' at ~434: add
   an onSaveAllAsCopies callback the way onSaveAll is wired, part_screen.dart ~33991) and in the desktop menu-file. Also
   W2's dialog link, if Brief A left a hook for it. Dialog (new client/lib/viewport3d/save_copies_dialog.dart):
   - destination folder (storageService.pickOrCreateProjectRoot, local only), default the current folder;
   - file name prefix / suffix (use W3's affix naming helper);
   - one row per projectPartIds Part: name, original file, editable new name (default prefix + original base name + suffix),
     with clash checks against the destination listing and the other rows. A copy into the same folder must not overwrite an
     original: refuse a new name equal to any original file;
   - "After copying": Open the copy / Keep working on the original (default Keep).
2. Copying: one pass, whole tree.
   - Snapshot = _api.exportNative().
   - tree = onlyProjectParts(snapshot, projectPartIds(snapshot, rootId), rootPartId: rootId).
   - stamped = stampExternalRefs(documentPayload: tree, relativePathByPartId: newPaths).
   - copy = remintNativeIdentityWithMap(stamped) (client/lib/assembly/remint_identity.dart; it rewrites every string equal to an
     old id, so parents' ref_part_id / resolved_part_id follow, and also returns the old -> new id map).
   - _api.importNative(copy), then AssemblyDocumentClient.savePart(destRoot, newId, newPath, extras: root ? _rootClientExtras() :
     null) for every Part, children first.
   - Open the copy: _openComposedProject(destRoot, newRootPath). Keep the original: _api.importNative(snapshot), and leave every
     screen field (_relativePathByPartId, _projectRoot, dirty sets) unchanged.
   - Any failure after the copy import: re-import the snapshot, then report what was written.
3. Save As of the ROOT (_saveFocusedPartAs, isRootPart branch) offers the same two outcomes in its dialog. "Keep working on the
   original" writes the copy the same way (whole tree, reminted) and re-imports the snapshot, with the snackbar "Saved a copy as
   …". Sub-component Save As is unchanged.
4. Tests (test/part_screen_test.dart, a new group; reuse _FolderRecordingStorage and the "W1 (bug report 2026-12-18)" group's
   setup):
   - copy to another folder, Keep original: the files land in /fake/other with all-new ids, the root's occurrence ref_part_id
     equals the copied child's new id, external_refs are the new paths; afterwards the session is unchanged (the last import is
     the snapshot) and Save All still writes to /fake/project;
   - prefix/suffix names; a same-folder name equal to an original is refused;
   - a failed write (failOnWrite) restores the snapshot.
   "Open the copy" goes through openAssembly, which hangs in widget tests (see the note in
   test/ai_modelling_screen_orchestration_test.dart near "Gap-closure (`13-...md`'s own E-1)"): test only that the reopen is
   requested (for example, an injectable opener), and say so in the PR.
- Run: flutter analyze; flutter test test/part_screen_test.dart test/assembly_document_client_test.dart; then flutter test
  2>&1 | tail -30.
Docs: a status entry of at most 8 lines, and one line under W6 in the plan. Commit, push, open a PR. Say what you could not
verify.
```

### Brief D: File > Settings mid-project (W4) and the VR save rule (W5)

```
Two repos: DIDSA-UK/DIDSA-CAD (Flutter client) and DIDSA-UK/DIDSA-VR (Godot 4.7, GDScript). Read only
DIDSA-CAD docs/bug-report-2026-12-18-plan.md sections W4 and W5; for VR also DIDSA-VR CLAUDE.md and tests/README.md. Do NOT read
either repo's docs/status.md whole (tail -30 to append). Do NOT read part_screen.dart whole.

W4 (CAD):
- New client/lib/viewport3d/session_settings_screen.dart, a ListView of ListTiles that push the existing screens:
  - Cloud storage: StorageScreen (lib/home/storage_screen.dart; constructor takes httpClient, storageServiceFactory).
  - AI provider: AiProviderSettingsScreen (lib/ai/ai_provider_settings_screen.dart).
  - AI system prompt: AiSystemPromptSettingsScreen.
  - Sketcher: SketcherSettingsScreen.
  - Mesh viewer: MeshViewerSettingsScreen.
  - Controls: ControlsSettingsScreen.
  - Background, colour and scene: pass a callback to PartScreen._openSceneSettingsDialog (~12303).
  - Connect a headset: callback to _openHeadsetPairing (~19270).
  - The backend server, read-only: read ApiConfig.serverUrlPrefKey from SharedPreferences (lib/config.dart), with the text "To
    change it, Exit to the home screen."
- Cloud storage while a server project is open: check how RemoteStorageService (lib/storage/server/remote_storage_service.dart,
  isConfigured ~193) reads its settings, and make a change take effect without a restart. Refuse a change while
  remote.statusOf(root).value.toSend > 0 for the open ServerProjectRoot ("Send or discard the waiting saves first"), and warn
  (confirm dialog) while a server project is open.
- Menus:
  - Touch: "Settings…" in part_toolbar.dart's File list before 'Exit' (~466), via a new onSettings callback wired like onSaveAll
    (part_screen.dart ~33991).
  - Desktop: "Settings…" in _buildDesktopMenuBar's menu-file and at the end of menu-options (~31300).
- _onServerProjectsPressed (~17340): replace the "Set up cloud storage first: File > Exit, then Storage on the home screen."
  message with pushing StorageScreen.
- Tests:
  - test/part_screen_test.dart: the File > Settings… entry opens the screen.
  - The cloud-storage-not-set-up path opens StorageScreen.
  - A change with queued saves is refused; use a fake RemoteStorageService if one exists in test/ (grep "RemoteStorageService(").
- Run: flutter analyze; the touched test files; then flutter test 2>&1 | tail -30.

W5 (VR), scripts/project_save.gd save() (line 210):
- Before step 1, compute the Parts reachable from session.root_part_id through each part's occurrences' resolved_part_id
  (cycle-safe; a session with no root keeps every Part, as today).
- Only those get paths (the loops at ~227-239) and are written.
- The others go in a new result list "outside" (part ids), are counted in summary() (line 293) as "N part(s) not in this
  assembly were not saved", and are never written.
- Test: add a case to tests/project_save.gd (a session with one unreachable Part writes no file for it and reports it); it must
  fail first.
- Run tests/ci.sh with GODOT set.

Docs: a status entry in each repo (at most 8 lines), and a line under W4 and W5 in the plan. One branch and one PR per repo. Say
what you could not verify (no device, no headset).
```

## Follow-up checks after the workers (19 Dec 2026)

Done (cheap): the Save All dialog links to Save all as copies; a row whose file is missing from the folder is written; reads (Save All's
export, Save As's name lookup, Rename's count) no longer mark the focused Part unsaved. See `docs/status.md` "Follow-up checks of W2–W6".

Open, for the owner:
- (Decided 19 Dec: CAD's rule, done in VR.) VR (W5): a Part outside the open assembly keeps the document dirty after every save. Deleting a component in VR leaves its Part in the
  session, so from then on the app always reports unsaved changes. CAD (W1 review) treats such a Part as not ours and clears the mark.
- Not tested: W6 "Open the copy" end to end (`openAssembly` hangs in widget tests); W3's taller panel on a phone; the original bug's
  sequence against a real backend.
- W2 still trusts dirty marks for changed content: an edit that does not go through `_runGuarded` (or settles its mark away) is skipped by
  Save All. Comparing each Part's export with its file would remove the risk at the cost of an export per Part.


## Combined review (19 Dec 2026)

`/code-review high` of 497f443..a77c2e9 (W2, W3, W6, W4 and the follow-ups together): five findings, all fixed; see `docs/status.md`
"Code review (high) of W2–W6 and the follow-ups together". The owner decided the VR rule: Parts outside the assembly no longer keep the
VR document unsaved (DIDSA-VR branch `claude/relaxed-hypatia-0oqwk3`).
`/code-review medium` of that fix commit: four findings, all fixed (`docs/status.md` "Code review (medium) of that fix commit").
