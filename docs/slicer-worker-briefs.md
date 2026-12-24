# Slicer and One server: worker briefs

Written 22 Dec 2026. **Method:** `docs/how-we-build.md`. **Scope:** `docs/slicer-scope.md`, `docs/slicer-ux-scope.md` (the plate), `docs/one-server-scope.md`.

## Progress

Base commit for the whole-plan review: DIDSA-CAD `e9ddca3` (22 Dec 2026, plan checked against it). DIDSA-VR `9635753` (23 Dec 2026, before H2).

| Session | Work | Model, effort | Why | Repos | Starts when | State |
|---|---|---|---|---|---|---|
| **A** | Orca inside the backend, and its API | Strongest, high | Native program, new image base, safety code, an API everyone else uses | DIDSA-CAD | Documents merged | Merged, #496 (23 Dec 2026) |
| **B1** | Slicer tile and screen, one part on the plate, save, About and credits | Strongest, high | New screen and a new 3D view | DIDSA-CAD | A merged | Merged, #500 (23 Dec 2026) |
| **B2** | Moving, turning and laying the part flat | Strongest, medium | Touch controls: feel and edge cases | DIDSA-CAD | B1 merged | Merged, #506 (23 Dec 2026) |
| **C1** | Warnings, and better ways up | Strongest, medium | Rules in one table, but judgement in the wording | DIDSA-CAD | B2 and D1 merged | Merged, #508 (23 Dec 2026) |
| **C2** | The print time slider | Strongest, high | Background slicing on a server other people use | DIDSA-CAD | C1 merged | Merged, #511 (23 Dec 2026) |
| **D2** | Several parts on the plate: copies, grids, Arrange, size, more plates | Strongest, high | Many parts, many states, undo across all of it | DIDSA-CAD | C2 merged | Merged, #513 (23 Dec 2026) |
| **D3** | Send to slicer from 3D modelling and the mesh viewer; Update; saved plates | Strongest, high | Touches `part_screen.dart` | DIDSA-CAD | D2 merged | Merged, #515 (23 Dec 2026) |
| **R2** | Review of the slicer so far as a whole (A to D3), its fixes, and the owner's change to the warping warning | Strongest, high | Problems between sessions, before more is built on it | DIDSA-CAD | D3 merged | Merged, #519 (23 Dec 2026) |
| **G1** | All settings, and your own printers and filaments | Strongest, high | More settings reach the slicer; limits and start code are safety | DIDSA-CAD | D3 and the stage review | Merged, #522 (23 Dec 2026) |
| **G2** | Layer preview | Mid-tier, high | One pure reader and one drawing, but big files | DIDSA-CAD | G1 merged | Merged, #525 (23 Dec 2026) |
| **G3** | AI profiles | Strongest, medium | Untrusted input; follows the AI Modelling pattern | DIDSA-CAD | G1 merged (after G2) | Merged, #529 (23 Dec 2026) |
| **F1** | Offline engine: Kiri inside the app, our own Ender profile, our own G-code check | Strongest, high | A web engine in a hidden view on three systems; safety code written twice | DIDSA-CAD | G1 merged | Merged, #526 (23 Dec 2026) |
| **F2** | The Slicer screen with no server | Strongest, medium | Mostly joining up what exists | DIDSA-CAD | F1 and G3 merged | Merged, #531 (24 Dec 2026) |
| **R3** | Review of the whole plan, its fixes, and the close | Strongest, high | Problems between sessions; the last look before the owner tests | Both | F2 merged | Merged, #533 (24 Dec 2026). DIDSA-VR needed nothing |
| **S1** | STEP, IGES and `.didsa` files in Add part (asked for by the owner after their first try) | Strongest, high | Files from outside on a small server; server and app | DIDSA-CAD | The plan closed | Merged, #537 (24 Dec 2026) |
| **S2** | Print an assembly as one object (decided by the owner) | Strongest, high | How two slicers take touching and overlapping solids | DIDSA-CAD | S1 merged | Merged, #542 (24 Dec 2026) |
| **S3** | Gaps to close, set by the user (asked for by the owner) | Strongest, high | One setting, but measured in the real slicer | DIDSA-CAD | S2 merged | Merged, #547 (24 Dec 2026) |
| **E** | One address, one key (server side) | Mid-tier, high | The design is settled and tried; it handles keys, so careful | DIDSA-CAD | A merged (both change the set-up files and `/health`) | Built, #498. What H needs: `docs/one-server-scope.md` section 4, "As built" |
| **D1** | Server side of Send to slicer: chosen bodies, Arrange, best way up, overlaps | Strongest, high | Reads CAD solids, adds to the shared API | DIDSA-CAD | A merged | Merged, #499 (23 Dec 2026) |
| **H1** | One server in DIDSA CAD: extras found by themselves, one key | Mid-tier, high | The rules are written out; keys and project addresses need care | DIDSA-CAD | E merged | Merged, #502 (23 Dec 2026) |
| **H2** | The same in DIDSA VR | Mid-tier, high | As H1 | DIDSA-VR | E merged | Merged, DIDSA-VR #134 (23 Dec 2026) |
| **H3** | Moving to one address: the store's permanent ID, and DIDSA CAD | Strongest, high | Could strand someone's unsent work | DIDSA-CAD | H1 merged | Merged, #505 (23 Dec 2026) |
| **H4** | The same in DIDSA VR | Strongest, high | As H3 | DIDSA-VR | H2 and H3 merged | Merged, DIDSA-VR #135 (23 Dec 2026) |
| **R1** | Review of One server as a whole, both repos, and its fixes | Strongest, high | Problems between sessions; keys and people's files | Both | H4 merged | Merged, #518 and DIDSA-VR #136 (23 Dec 2026) |

**E and D1 can run beside B1 and B2:** they share no code files. **None of these sessions touches `part_screen.dart`.**

**Owner, before A or during it:** print `BRACKET1.gcode` on the Ender. A poor print changes what A's defaults should be; it does not stop A starting. Results so far are under Hand-over.

## Facts every slicer worker needs

Measured on 22 Dec 2026 with OrcaSlicer 2.4.2 on Ubuntu 24.04, x86-64. Do not repeat this work.

**Downloads,** at `https://github.com/OrcaSlicer/OrcaSlicer/releases/download/v2.4.2/`. The checksums are of the files as downloaded that day, not published by the project.

| For | File | Bytes | sha256 |
|---|---|---|---|
| x86-64 | `OrcaSlicer_Linux_AppImage_Ubuntu2404_V2.4.2.AppImage` | 137759224 | `d12fb8c8eac1aecd2dfb6377acd48f994f8fa439ed5292fa532dd82880f029fd` |
| ARM | `OrcaSlicer_Linux_AppImage_Ubuntu2404_aarch64_V2.4.2.AppImage` | 135469576 | `e1a07275a25f176626c55a5df39e91bc4476d8c28ee4a3192ff758e29dd5c3ba` |

- Unpack with `--appimage-extract` (needs no FUSE): 380 MB, of which 256 MB is `resources/`. The program is `squashfs-root/bin/orca-slicer`; run it directly.
- It needs glibc 2.38 or later, and these Ubuntu 24.04 packages, which bring the rest: `libwebkit2gtk-4.1-0 libgtk-3-0t64 libglu1-mesa libegl1 libopengl0 libmspack0t64
  libsecret-1-0 libgstreamer-plugins-base1.0-0 libsoup-3.0-0 libsm6 libice6`. Check with `ldd`. It needs no screen.
- **ARM runs, under emulation only** (23 Dec 2026, qemu, Ubuntu 24.04 with the packages above): no missing libraries, and the bracket with supports came out at 2 h 40 and 19.3 g, the same as on a PC. It passed
  `gcode_check.py` and used about 290 MB, emulator included. Real ARM hardware, and its speed, are still untested. `bracket.stl` is centred on 0,0: move it to the middle of the plate first, or Orca exits with 206.
- **Docker works in a cloud session, but its daemon is not running:** start `dockerd` in the background first (tried 22 Dec 2026, x86-64 only). ARM can only be tried by CI, which runs on every push that
  changes `backend/`, with no PR needed.

**Running it**

```
orca-slicer --load-settings "machine.json;process.json" --load-filaments filament.json --arrange 0 --slice 0 --outputdir OUT part.stl
```

- It writes `OUT/plate_1.gcode` and `OUT/result.json` (`return_code`, `error_string`, and a `warning_message` for each plate).
- **Profiles must be flattened first.** One that still has `inherits` fails with -51. `backend/app/slicer/profiles.py` does it.
- **Placing a part:** move and turn the mesh itself, in plate millimetres with the front left corner at 0,0, and pass `--arrange 0`. It came out exactly where it was put, turned
  or not. Do not use Orca's placement list, `--rotate-x` or `--ensure-on-bed` (that combination crashed it).
- **Parts that overlap are not refused** when sent this way. We must check for that ourselves (stage 3).
- A part off the plate is refused: exit code 206 (`-50`) or 204. A mesh with holes stops it with a message naming the bad heights.
- **Overhangs:** `result.json` warns of a "floating cantilever" by itself, which is a cheap "supports needed" answer.
- Give it its own empty `HOME`. The largest test used 570 MB of memory.
- Time and weight are in the G-code: `estimated printing time (normal mode)`, `total filament used [g]`, `; total layer number`.

**What Orca does not protect you from**

- It accepts a 400 °C nozzle, and its printer profiles do not state a maximum temperature.
- It lists "Creality Generic PA-CF" at **290 °C** as suitable for the stock Ender-3 V2 Neo. Our own limits must remove filaments a printer cannot run.
- **About 40% of its printers cannot be fully checked.** Of 1,001 selectable printer and nozzle entries, 395 never say `G28` (home) in their start code and 277 never wait for the nozzle in
  plain G-code: they call macros stored in the printer. 538 are Klipper printers. 64 do not have their zero point in the corner.

**The Ender,** exact names: printer `Creality Ender-3 V2 Neo 0.4 nozzle`; print `0.20mm Standard @Creality Ender3V2Neo` (also `0.12mm Fine`, `0.16mm Optimal`, `0.24mm Draft`); filaments
`Creality Generic PLA` (220 / 60 °C, range 190 to 230) and `Creality Generic PETG` (255 / 80 °C, range 220 to 270).
Its speeds in mm/s: outer wall 25, inner wall 40, infill 50, solid infill 40, top 30, gaps 30, first layer 15, travel 150, and **supports 150**, far above the rest. One support came
out lumpy in the first print; damp filament or this speed, not known which.

**Found by A,** 23 Dec 2026:

- **Left alone, Orca's command line uses the "Cool Plate" bed temperatures:** PETG got 60 °C on the Ender, not 80. The backend names the plate.
- **With several parts, one that is off the plate is left out without a word** and the rest are sliced. A part above or below the plate is dropped onto it. Some meshes with holes are sliced with no warning.
- **Many of its print settings have a brim width of 0,** so asking for a brim gives none; the backend then writes 5 mm. It does not refuse a brim or supports on an area the printer keeps clear; our file check does.
- **It takes a binary STL for text** when none of the 128 bytes after the header is over 127, which happens to plain boxes in some places. The backend writes files it cannot mistake.
- Of its printers, 989 have a size, a nozzle and a print setting. A test cube sliced and got past our check on 929: 300 `passed`, 629 `partial`. The other 60 answer with an error: Orca itself fails on 32, 18 print before they are hot (six re3D ones only with a filament that is not re3D's), 4 want 290 °C, and 6 have some other fault in Orca's own profile.

**Found by D1,** 23 Dec 2026:

- **Orca's Arrange cannot keep a part where it is,** always leaves 2 mm between parts, wants about 5 mm to spare round a large one, and treats each part as its convex hull. **On a round plate it put parts over the edge.**
  So ours does what Orca cannot, and whatever Orca answers that fails our checks. Ours needs as many plates as Orca for 60 brackets (4 of 15) and takes 1 s where Orca takes 0.2.
- **OpenCASCADE stops all other Python while it meshes,** so the meshing is a program of its own (`app/document/solid_mesher.py`): about 0.7 s and 100 MB for a gear, most of it starting up.
- Gears at 0.01 mm: 20 teeth 6,100 triangles, 60 teeth 9,800, helical 40 teeth 11,100, all closed.
- A part of 2 million triangles takes 3 s to outline, 10 s to arrange five of, and 31 s for ways up (on a PC). The limit for all three is 60 s (`SLICER_QUICK_LIMIT_S`), one at a time, beside the slicing queue.

**Built by B2,** 23 Dec 2026, for C1 and D2:

- **`PlatePart.placement`** (`part_placement.dart`) replaces the matrix that could be set: which way up (`tilt`, with its `Footprint`), the turn, and where the middle is. The height is worked out, so it always stands on the plate.
- **A matrix from `/slicer/arrange` or `/slicer/orient`:** take its rotation as the tilt, get the footprint with `part.model.footprint(tilt)`, put the part's middle where the matrix puts `foot.middle`, and hand it to `SlicerController._place` (one undo step).
- **A result belongs to where the parts stood when Slice was tapped,** and `supportsNeeded` to which way up they were.
- Overlap between parts, resizing and mirroring are not there. Lay flat takes `tilt` to be a pure rotation.

**Built by C1,** 23 Dec 2026, for C2, D2 and G:

- **`printWarnings()`** (`print_warnings.dart`) takes any settings, not only those on the screen, so the time slider can ask about each stop. The worst comes first. Every limit is in `WarningLimits`, at the top.
- **A profile's own settings never warn.** Rules compare with the profile, since 151 of 381 printers' own speeds ask for more plastic than their PLA allows, and 33 start on a layer over 65% or under 25% of the nozzle.
- **Orca slows down by itself** to the filament's largest flow: on the Ender with 0.2 mm layers, asking for 300 mm/s gives 150. Beyond that a higher speed changes only the outer lines, so C2's ladders gain almost nothing there.
- **`SliceRunner`** (`slice_runner.dart`) does one slice from sending the model to the result, and can be stopped at any moment. Use it for slices in the background. **`WaysUpSearch`** (`ways_up.dart`) shows how: one job at a time, and every job it does not
  hand over is dropped on the server.
- **An undo step can hold the supports setting** as well as where the parts stood, because choosing a way up can change both.
- **With several parts,** Best way up works on the selected one alone, and its result is not used as the plate's. D2 must then check for overlaps after a way up is chosen.
- **For G:** leaving supports out of small sideways holes, and keeping supports off the part itself, need new settings in the API. C1 did not add them.

**Built by C2,** 23 Dec 2026, for D2, G and F:

- **`time_ladder.dart`** is the whole ladder, with no network or state: `printLadder()` gives the stops, `stopTimes()` the times between the ones sliced, `stopFor()` a typed time. Along a ladder each setting moves one way only, so locks never put the times out of order.
- **`SliceAhead`** (`slice_ahead.dart`) slices the stops and keeps what is finished, up to 40 slices. `SlicerController._lookAhead()` tells it what is wanted, from `_notify()`: **every change of state must go through `_notify()`**, or the slider shows old times.
- **What a time belongs to** is everything but the four settings a ladder moves: printer, filament, quality, the other settings, and every part with where it stands. So several parts on one plate need nothing new (D2), and a new setting (G) makes the times start again by itself.
- **Parts of more than 400,000 triangles in the file (20 MB) are not sent until Slice is tapped** (`kMostSentUnasked`): sending them unasked could cost someone on mobile data.
- **A finished slice of what is on the screen is the result,** without a tap. Save then stands where Slice was, so it takes no tap for its first 0.6 s.
- **For F:** the ladder works offline as it is. A phone's own slicer needs a runner shaped like `SliceRunner`; whether it should slice ahead on battery is F's to decide.

**Built by D2,** 23 Dec 2026, for D3, G and F:

- **`SlicerController.openFile()` adds a part** to the plate shown, in free space, as one undo step. D3's "add to this plate" can use it as it is; "start a new plate" is `addPlate()` first. With no room the part waits beside the plate, and that plate is not sliced until it is
  dealt with.
- **`LoadedModel` is the model, `PlatePart` one copy of it.** The upload and its `model_id` belong to the model, so 50 copies are sent once. For **Update,** put another `LoadedModel` in each part with the old one, and work out its footprint for the tilt, size and side it has:
  `model.footprint(tilt, like: placement)`. `PlatePart.model` is final now, and undo keeps the parts themselves, so Update must also remember which model each had: add it to `PartState` in `plates.dart`.
- **For saved plates:** what a plate is made of is `PartState` (placement, name, link, kept) for each part of each `Plate`. A `Placement` is tilt, scale, mirrored, turn, x and y; its footprint is worked out again from the mesh. Links and names go across plates.
- **Every change to parts or plates goes through `_change()`** in the controller: one undo step, checks, empty plates dropped. A `Plate` holds its own result, job and problem. The settings are one set for all plates (UX-4), so a changed setting puts every plate's result out of date.
- **`ground.dart`** has our own overlap check on real outlines. It says "overlap" from 0.02 mm, the server from 0.05 to 0.1. Over 20,000 triangles it uses a grid of 0.1 mm or more, so a detailed part may be red a little early, never late.
- **For F:** `plate_layout.dart` finds free places, grids and full plates in the app, with no server. A simple offline Arrange is `FreeSpace.nearest()` for one part after another, largest first.
- **For G:** the server keeps parts on one plate only, so Arrange over all plates leaves other plates with kept parts alone.
- **`test/live/slicer_live_test.dart`** runs the app's own code against a real backend with Orca. Its first lines say how.

**Built by D3,** 23 Dec 2026, for G1, F and the review of the whole slicer:

- **What another screen sends** is an `IncomingBodies` or an `IncomingFile` (`incoming.dart`), given to `SlicerScreen(incoming:)`. The controller takes bodies with `addFromDesign()`; `openFile()` now also takes a unit and a `ModelPose` (which way is up, mirrored).
- **A part from a design has a `DesignLink`** (`design_link.dart`): body, fingerprint, matrix, and the token of its `OpenDesign`. The token is random and new each time 3D modelling opens a design, so ids that happen to be the same are never taken for it. **Since R2** it also has `file`, a hash of the design's id and where it is saved, so a design opened again is known (`OpenDesign.made()`). `checkDesign()` asks for
  fingerprints only, `updateFromDesign()` swaps the model in as one undo step.
- **The plate saves itself** through `PrintStore` (`saved_prints.dart`): a folder per print, with `print.json` and each model once as STL. The json is written beside and renamed, so a kill leaves the old one or the new one. `kPrintVersion` is 1; a print of a newer version is skipped, counted
  and left alone.
- **For G1: whatever G1 lets the user set has to go into the saved print,** and an old print without it must still open. `_Setup.saved()` in the controller reads the printer, filament and settings; a printer, filament or quality the server does not have is replaced, that is said, and the saved print is left as it was until the user changes something (`_restore`).
  A custom printer's start code would be kept in the print: keep server addresses and keys out of it, which `slicer_saved_test` checks for the rest.
- **For F: a saved plate already opens with no server** (`SlicerController.offline`), from the setup saved with it. Parts can be moved; Slice, the pickers and slicing ahead are off. F can put its own slicer behind that state.
- **Send to slicer needs `slicer.send` and `slicer.model_files`** in `/health`.
- **Not built:** "From this project" in the + Add part menu (`slicer-ux-scope.md` section 3). Send to slicer from 3D modelling does the same from the other side.

**Built by G1,** 23 Dec 2026, for G2, G3 and F1:

- **Settings live in two tables.** The server's is `more_settings.py`: the name, where it goes in Orca, its range. The app's is `setting_table.dart`: what it is called and what it does, in our own words, its group, what it follows and what it was chosen for (part, quality or filament). The app shows only what is in both, so a new one goes into both.
  `client/test/live/slicer_live_test.dart` fails when they differ.
- **`SlicerController.settings` still has the usual eight, always, and any other only when the user set it.** `defaultFor`, `isChanged`, `checkSetting`, `setSetting` and `resetSetting` work for all of them. `editSetting()` in `setting_editors.dart` asks for a new value from any screen.
- **A printer or filament of the user's own** is a `MyPrinter` or `MyFilament` (`my_profiles.dart`), which cannot be made with a number out of its range. `PrinterDetails.own` and `Filament.own` hold it, and `.sent` is what goes to the server: an id, or the whole of it. **Never send `.id`.** It is saved inside the print.
- **For G3:** an AI's answer should end as a `MyPrinter` or `MyFilament` in the form (`MyPrinterForm(start:, isNew: true)`), as a file does. The user then sees every number, confirms, and the server is asked before it is kept (`tryMine`, `keepMine`). `readProfileFile()` is the strict reader. Nothing else should write to the store.
- **For F1:** the ceilings are in `my_profiles.dart` (`kHardestNozzleC`, `kHardestBedC`), and so are the ranges. An own printer's start and end code is only its base's id: an engine in the app needs its own code for it, or must refuse it. `gcode_check.py` now also follows chamber heaters, refuses `M568` and `M303`, and for a printer of the user's own checks every
  speed and where the maker's code goes: the app's own check has to do the same.
- **For G2:** an own printer's plate is in `PrinterDetails.outline` like any other. Lines can be of other widths than the profile's.
- **Orca crashes on an empty setting** in a filament, and stops at one in a process. The server drops them (R2), and nothing of the user's is ever text.
- **Not built:** "no supports in small sideways holes": Orca 2.4.2 has no setting that did it on the bracket. The yellow note on small holes: they cannot be found cheaply from triangles. "Hole size" is there.

**Built by G2,** 23 Dec 2026, for G3, F1 and F2:

- **`gcode_layers.dart`** reads a print file for drawing, in its own isolate, and checks nothing. It knows Orca's `;LAYER_CHANGE` and `;TYPE:`, and `; CHANGE_LAYER` and `; FEATURE:` of Bambu printers. A file with no marks gets a layer for each height, and lines of a
  kind it does not know are "Other": **for F2,** Kiri's file opens in it as it is, with one colour until its type comments are added to `_kinds`.
- **`layer_view.dart`** is the state and the drawing (flat lines on the canvas, so it needs no GPU), `layer_controls.dart` the slider and legend. `PlateView(layers:)` draws them on the same plate.
- **`SlicerController.showLayers()`** and `fetchFile()` share one fetch for each result (`_printFile`), kept until the screen closes. An offline engine's file needs to reach `_printFile`.
- **Measured** on a PC with a 114 MB file of nine brackets (333 layers): read in about 1 s, kept in 17.5 MB, under 45 MB of memory while reading. Nothing is thinned below 5 million points (`kMostPoints`).

**Built by G3,** 23 Dec 2026, for F2 and the review of the whole plan:

- **Ask an AI** is below the settings (tune this print), and under My printers and My filaments. Out: a zip (**Share with AI**), or straight to the AI set up in the app. Back: a file, a paste, or the reply itself. All go through `readAiAnswer()` and `checkAnswer()` (`ai_answer.dart`).
- **The answer** is `{"didsa_slicer_answer": 1, "task": "tune" | "filament" | "printer", "for": {"printer", "filament"}, "changes": [{"name", "to", "why"}]}`, with talk round it if need be. Any other field, a name twice, another printer or filament, or one value that cannot be, and all of it is refused with the reasons.
- **An AI never sends** a name, a base, start or end code: the first two are the user's, the last is the base printer's. "why" is shown as one line of plain text, and is not kept.
- **Tuning** ends in the print's own settings, not in a `MyFilament`: most of what it changes is about the part. `trySettings()` slices them and changes nothing; `useTrial()` sets them, and that slice is then the result. The filament's part can also be kept as a filament, in the form.
- **A printer or a filament** ends in G1's form, unconfirmed. Only the form writes to the store.
- **What goes out** (`ai_request.dart`, `ai_about_print.dart`) is shown whole first. **The 3D model goes only if the user turns it on, each time** (the owner, 23 Dec 2026: design data may be sensitive), and only in the zip; pictures can be turned off. Sizes, volume and overhangs always go. It has no part or file name; what the user typed, and the names of their own profiles, are searched for keys, addresses and paths (`whatMustNotGo`).
- **For F2:** the button is hidden when `offline` is set. `trySettings()` slices on the server through `SliceRunner`, so an offline engine needs its own way in there. An answer checked against the server's settings may name some the offline engine does not have: `checkSettings()` goes by `allSettings`.

**Built by F1,** 23 Dec 2026, for F2 (all in `client/lib/slicer/offline/`; nothing in the app uses it yet but the credits):

- **One call:** `OfflineSlicer().slice(EngineRun(onProgress:), printer:, filament:, quality:, settings:, parts:, folder:)`. A part is an STL file and the 12 numbers of its matrix, as in a `SliceJob`. It gives an `OfflineSlice`: the same `SliceResult` as the server's, the checked file in `folder` (yours to copy or delete), and `notes`. **Show the notes:** the first is always
  "Offline profile, not yet tested on a printer" (`kNotYetPrinted`). `run.stop()` really stops it; the call then throws `SliceStopped`.
- **Errors are `SlicerApiException`s,** with the server's codes, so `slicer_api.dart` already has words for them. New: `no_offline_engine`, when the system has no web view (its message says what to do).
- **What to offer:** `kOfflineSlicer` (a `SlicerInfo` for the credits), `kOfflinePrinters` and `offlinePrinter(id)`, `offlineFilaments(printer)`, `offlineDefaults(printer, filament, quality)`. The ids start with `offline-`, so a saved print made with the server's printer is never taken for ours. An own printer: `whyNotOffline(mine)` is the reason to show, or null; then `offlineOwnPrinter(mine)`.
- **Settings it cannot follow are refused with a message,** never dropped. `kNotOffline` lists them with what happens instead: check the user's settings against it **before** slicing and ask whether to reset them. An own filament's are told in the notes.
- **You must check that parts do not overlap** (`FreeSpace` does): the offline slicer checks the plate's edges, the height, and that each part is closed and stands on the plate, not what is between them.
- **One run at a time,** and none while the server slices for the same screen. Each opens a web view of its own and closes it. Time limit 15 minutes, a million triangles (30 s and about 660 MB on this computer; never tried on a phone).
- **For the layer preview:** it reads the offline file as it is, in colours: the file has `;LAYER_CHANGE`, `;Z:` and `;TYPE:` as Orca writes them, but **every wall is "Outer wall"**: the engine does not say which is which.
- **The app has no other web view, and must not get one without care:** on Android every web view of the app is cut off from the network (`OfflineEngineSeal.kt`).
- **Tips and edges thinner than a line are left out,** as every slicer does, and a note says how much. A part that would be missing altogether, or on some layers, is refused.
- **To change the engine:** `tools/offline_engine/build.mjs`; it stops at any licence it does not know. CI rebuilds it and compares.

**Built by F2,** 24 Dec 2026, for the review of the whole plan:

- **One interface, two slicers:** `OfflineSlicerApi implements SlicerApi` (`client/lib/slicer/offline/offline_api.dart`), so `SliceRunner`, `SliceAhead`, `trySettings()` and the forms are the same for both. It keeps the queue: one run at a time, first what somebody waits for. `SlicerController(offlineApi:)` left out means "server only", as in the older tests.
- **`onDevice` says which one works.** Only `_switchTo` changes it: it stops every run, drops every result and forgets the server's model ids. It happens by itself only when the screen starts and nothing is sliced; otherwise `offersDevice` (server gone) or `serverIsBack` puts a button on the screen.
- **Never swapped:** a printer the app does not have is `kOnlyOnServer` in `offline` (with a plate) or in `setupProblem` (without). `lostWith(printer)` names the settings that would go, before they go. The offline choice is remembered apart from the server's.
- **Slicing ahead** without a server is only the stop chosen; on a PC on mains power (`mains_power.dart`), and when it was quick, the others too.
- **Ask an AI is shown offline:** it needed nothing of its own. `checkSettings` refuses a setting the engine does not have.
- **Not there without a server:** parts straight from a design, Best way up, the printer code to look at.
- **`lookForServer()` or `start()`:** the first only asks, and says `serverIsBack` when something is sliced or being sliced here. The second changes over, so only a button that says so may call it.
- **Seen in CI, not from F2:** the sealed-page test could fail to *begin* on Windows, when the number of its TCP port is reserved there for datagrams. R3: it picks another number, and first makes sure that both listeners hear.
- **Android in CI:** a new emulator ended the app now and then (Play services restarted), or left the test waiting for ever (the system's theme changed, and Android made the app's screen anew). `.github/quiet_android_emulator.sh` lets it settle first; `android_test_log.sh` prints the reason when a test fails. The engine's test then passed 16 times of 16.
- **The same change of theme** started the whole app anew, on any screen (another wallpaper, for instance). Fixed by R3, see "The rest of the plan"; never tried on a phone.

**Built by S2,** 24 Dec 2026, for whoever works on the plate next:

- **Never give a slicer several solids as loose meshes in one model.** Orca copes, the offline one leaves areas out in silence. `backend/app/document/solid_joiner.py` joins them and checks the result; the reasons and figures are in `slicer-ux-scope.md` section 10.
- `PlatePart.source` is a `DesignSource`: a `DesignLink` (one body) or a `JoinedLink` (several, each with its fingerprint and place). `newsFrom` says what is newer; `subject` is the same for parts made of the same bodies; `turnedBetween` keeps the way up in an Update.
- `PlaceAs` (`place_as.dart`) is the choice of three, one widget for both dialogs.
- A saved part has `joined` where a single body has `source`. `kPrintVersion` is still 1, so that an older app opens it: a new version would hide the whole print from it.
- The server keeps the exact solid beside each model it made of one, `<id>.brep`, as long as the model.
- `backend/tests/data/slicer/joined/`: joined shapes for a slicer to be tried with. `test_slicer_join.py` has how they were made.

**Built by S3,** 24 Dec 2026, for whoever adds a setting next:

- **"Close gaps up to"** is `closed_gap_mm`, by the size of the whole gap. What was measured is in `slicer-ux-scope.md` section 10, "Which gaps are closed".
- **A setting about the part that the slicer in use lacks is no longer lost.** It waits in the print (`_elsewhere` in the controller, `elsewhere` in `print.json`) and is used again as soon as a slicer has it: from the server to the offline slicer and back, or on an older server. This goes for every setting with `SettingFor.part`, not only this one.
  The notice says so each time, and the user can forget them there. A new print starts without them. An older app passes over the field, and loses it when it saves.
- `SettingAbout.detail` is a longer explanation, shown where the setting is changed and given to an AI, but not in the list.
- Do not run two `flutter test` at once in one folder: they delete each other's `build/unit_test_assets` and hang.

**Ready-made pieces:** `backend/tests/data/slicer/bracket.stl` is the test bracket (60 x 40 x 40 mm, 1,070 triangles, has an overhang). `backend/install_orca.sh` installs Orca on an Ubuntu 24.04 cloud session. Supports off: 1 h 38, 15.2 g.
Supports on: 2 h 40, 19.3 g.

## Agreed between sessions: the slicer API

A builds it, B1 and later sessions use it. Change it here first, in the same PR. All of it needs the usual key. It is not tied to a document or an `X-Document-Session`.
Built by A, with the additions it needed marked **(A)**.
Every `id` is safe to put in an address as it is (Orca's own names have spaces, dots and `@`), and stays the same after a restart, because the app saves it.

| Request | Answer |
|---|---|
| `GET /slicer/info` | `{available, engine: "OrcaSlicer", version, licence, source_url}`. `available: false` when Orca is not installed; every other `/slicer` address then answers 503. |
| `GET /slicer/printers` | `[{id, maker, name, nozzle_mm, checked}]`. `checked: false` means its start code hides steps we cannot check: it does not home or wait for the nozzle itself, or it also calls a macro (509 of 989) **(A)**. |
| `GET /slicer/printers/{id}` | `{id, maker, name, nozzle_mm, outline: [[x,y]...], excluded: [[[x,y]...]...], height_mm, max_nozzle_c, max_bed_c, limits_confirmed, qualities: [{id, name, layer_height_mm}], default_quality}` |
| `GET /slicer/printers/{id}/filaments` | `[{id, name, type, nozzle_low_c, nozzle_high_c}]`, only those within the printer's limits |
| `GET /slicer/defaults?printer=&filament=&quality=` | `{settings: {...every setting below}, wall_line_mm, filament_g_cm3, max_flow_mm3_s, max_speed_mm_s}`. `max_flow_mm3_s` is the most plastic a second the filament's profile allows **(C1)**, `max_speed_mm_s` the highest speed `POST /slicer/jobs` takes for this printer **(C2)**. Either can be null, and an older server leaves it out. |
| `POST /slicer/models` | Body: a raw STL in millimetres. Answer: `{model_id, triangles, size_mm: [x,y,z], closed}`. Kept in a temporary folder for an hour after last use. 404 afterwards: send it again. Up to 200 MB (about 4 million triangles), otherwise `too_large`. Text STL is read too **(A)**. |
| `POST /slicer/jobs` | `{printer, filament, quality, settings, items: [{model_id, matrix}]}` gives `{job_id}`. `matrix`: 12 numbers, the first three rows of a 4x4, row by row, from model to plate millimetres. The part must stand on the plate (lowest point at 0, within 0.05 mm) **(A)**: Orca would drop it there by itself. Settings left out take their defaults. Up to 50 parts. **(C2)** It answers at once: where the parts stand is checked in the job, so `off_plate`, `too_tall`, `overlap` and a part that does not stand on the plate now come from `GET /slicer/jobs/{id}`. `background: true`: see below. |
| `POST /slicer/jobs/{id}/hurry` | **(C2)** Turns a background job into an ordinary one, whether it is waiting or running. 204, also when it already is one or has finished. `queue_full` when 10 ordinary jobs wait. |
| `GET /slicer/jobs/{id}` | `{state: queued\|running\|done\|failed\|cancelled, error, result}`. `result`: `{seconds, grams, filament_mm, layers, gcode_bytes, supports_needed, check: passed\|partial}`. `partial` also comes from some printers with `checked: true` whose own code moves beside the plate **(A)**. |
| `GET /slicer/jobs/{id}/gcode` | The file |
| `DELETE /slicer/jobs/{id}` | Cancels it if it is waiting or running, and deletes its files. Answers 204. A cancelled job still answers `cancelled` for an hour; a finished one is then `unknown_job` **(A)**. |

**Added by D1:**

| Request | Answer |
|---|---|
| `POST /document/parts/{part_id}/slicer-models` | Uses the `X-Document-Session`, like the rest of `/document`. Body: `{bodies: [{occurrence_path: [], body_id}]}`, or `{}` for every solid. Answer, in the order asked: `[{occurrence_path, body_id, name, fingerprint, model_id, triangles, size_mm, closed}]`. Each body is its own model in millimetres, placed as in the assembly. `fingerprint` changes when the solid's shape does and not when it is only moved: the app compares it to offer **Update**. Bodies hidden in the 3D view are sent too, as in every export. Up to 200 at once. An unknown part answers as `/document` always does, with plain text in `detail`. |
| `POST /slicer/arrange` | `{printer, gap_mm, items: [{model_id, matrix, keep}]}` gives `{items: [{plate, matrix}]}`, in the order asked, `plate` from 0. `keep: true` parts stay exactly where they are, on plate 0; if they overlap or are off the plate, that is the answer. The others are set down on the plate. `gap_mm` 0 to 100, 2 if left out. Up to 200 parts. Parts turn only about the upright axis, if at all. A part too big for any plate answers `off_plate`. |
| `POST /slicer/orient` | `{printer, model_id}` gives `{candidates: [{matrix, note}]}`: up to 4 ways up worth trying, best guess first, each standing in the middle of the plate. It does not slice them: the app does, and compares the times. `note` is a few words for the user. The list is empty when no way up fits. |

**Added by D3:**

| Request | Answer |
|---|---|
| `GET /slicer/models/{id}` | The model as binary STL, in millimetres: how the app gets the shape of a body to draw it. 404 `model_expired` when it has gone. Asking counts as use. `/health` lists `slicer.model_files` when the server has it; without that the app does not offer Send to slicer. |
| `POST /document/parts/{part_id}/slicer-models` | Each answer now also has `matrix`, 12 numbers as elsewhere: where the assembly puts the body, already in the model. The app needs it so that **Update** keeps a part the same way up when its component was turned in the design meanwhile. An older server leaves it out. With `fingerprints_only: true` in the request no models are made, and the answers have only `occurrence_path`, `body_id`, `name`, `matrix` and `fingerprint`: for looking whether a design has changed. |

**Added by S1: files.** `/health` lists `slicer.files`, also on a server without Orca. Reading a file may take minutes on a small server, longer than some connections last (a Cloudflare tunnel gives up after 100 s), so it is a job. No document, session or project is touched.

| Request | Answer |
|---|---|
| `POST /slicer/files?kind=step\|iges\|didsa` | Body: the file, up to 100 MB. A `.didsa` assembly is one document with every part in it, as the app sends to open it. Answer: `{file_id}`. At most 4 files at a time for all apps together, then `queue_full`; they are read one by one. |
| `GET /slicer/files/{id}` | `{state, error, result}`, as for a job. `result`: `{solids: [{name, hidden, model_id, triangles, size_mm, closed}], missing: [...], left_out}`. Each solid is a model of its own in millimetres, placed as in the file, and kept as long as any model. `name` may be empty: the app has the file's. `hidden` only comes from `.didsa`. `missing` names files that the assembly places and that were not in it. `left_out`: how many products or bodies have surfaces, or a solid too faulty to mesh, which are not in `solids`. |
| `DELETE /slicer/files/{id}` | Stops it. 204 |

`GET /slicer/models/{id}` gives the shape, on a server without Orca too. Limits: 200 solids, 200 MB of triangles together, `SLICER_FILE_LIMIT_S` (300 s), `SLICER_MEMORY_LIMIT_MB` and never over half of the computer's memory.
New error code: `files_missing`. Others: `not_solid` (only surfaces), `bad_model` (damaged, cut short, or a `.didsa` of another version), `too_large`, `timed_out`.

**Added by S2: one object.** `/health` lists `slicer.join`, also on a server without Orca.
`POST /slicer/join` with `{models: [model_id, ...]}`, 2 to 200 of them, answers `{file_id}`, to be asked about and stopped as a file is (`/slicer/files/{id}`; it counts as one of the 4). `result` has one entry in `solids`, the whole, with an empty name, and `pieces`: how many it falls into that do not touch.
Only for models that the server itself made of solids, by `/slicer/files` or `slicer-models`, each where it stood there. An uploaded mesh is `not_solid`, one that is gone `model_expired`, both with `field` `models[i]`. Others: `too_large`, `timed_out`, and new, `not_joined`: the result was not the shape of the parts, so there is none.

**Added by C1:** error code `empty_layer`: a height with nothing in it to print, which supports may fill. It was `slicer_failed` before.

**Added by C2: slicing ahead.** `background: true` on `POST /slicer/jobs` is for slices nobody has asked for yet. Such a job runs only when no ordinary one waits; it is stopped, and later started afresh, when one arrives. At most 8 wait per server, for all apps
together; the next gets `queue_full`, which the app keeps to itself and tries again later. `/health` lists `slicer.background` when the server knows the field. **Without that, never send it:** an older server ignores the field and runs the job as an ordinary one.

**Error codes added by D1:** `overlap` (`field` is one part, the message names both), `not_solid` (a surface body, `field` is `bodies[0]`), `unknown_body`.
Overlap is judged on the real outlines from above: always refused at 0.1 mm, never below 0.05. `/health` lists `slicer.send` when these three are there.

**Added by G1: all settings.** `/health` lists `slicer.settings`. `GET /slicer/defaults` also answers `more`: `{name: {value, low, high}}` for a number and `{name: {value, choices: [...]}}` for a word, for every setting of the table below that this printer and
filament have. `value` is what the profile comes to. **Send only those the user set.** One that is left out follows the profile; those marked "follows" then also change in proportion to the setting named. An older app does not see `more`, and nothing
changes for it. One whose profile says something our names have no word for is not offered.

`top_layers` and `bottom_layers` also have `at_least` and `least_mm`: the slicer lays as many layers as make up that thickness, and never fewer than `at_least` (none if that is 0). `value` is for the profile's own layer height. Once sent, the number is exact.

| Name | Range or words | In Orca, and what to know |
|---|---|---|
| `outer_wall_speed_mm_s`, `inner_wall_speed_mm_s`, `solid_infill_speed_mm_s`, `top_speed_mm_s` | 1 to the printer's fastest | Follow `speed_mm_s` |
| `support_speed_mm_s`, `bridge_speed_mm_s`, `first_layer_speed_mm_s`, `travel_speed_mm_s` | the same | The first layer's infill changes with its walls |
| `acceleration_mm_s2` | 50 to the printer's highest | `default_acceleration`; walls and top change in proportion, the first layer and travel do not |
| `outer_wall_acceleration_mm_s2` | the same | Follows `acceleration_mm_s2` |
| `first_layer_acceleration_mm_s2` | the same | |
| `first_layer_height_mm` | 0.04 to 0.8 of the nozzle | |
| `outer_wall_line_mm`, `inner_wall_line_mm`, `infill_line_mm`, `top_line_mm`, `first_layer_line_mm` | 0.5 to 2 times the nozzle, and wider than the layer is thick | The two walls change what `walls` comes to in mm: the mean of the two |
| `top_layers`, `bottom_layers` | 0 to 50, whole | Exactly this many: the profile's least thickness is then dropped |
| `infill_pattern` | `grid`, `gyroid`, `cubic`, `adaptive_cubic`, `crosshatch`, `honeycomb`, `honeycomb_3d`, `triangles`, `lines`, `rectilinear`, `aligned_rectilinear`, `concentric`, `lightning` | |
| `infill_overlap_percent` | 0 to 60 | |
| `seam` | `aligned`, `aligned_back`, `back`, `nearest`, `random` | |
| `wall_order` | `inner_first`, `outer_first`, `inner_outer_inner` | |
| `top_smoothing` | `off`, `last`, `top`, `all` | Ironing |
| `hole_size_mm`, `outer_size_mm` | -1 to 1 | Across: 0.2 makes a hole 0.2 mm wider, or the part 0.2 mm wider. Orca counts from each side, so half of it |
| `closed_gap_mm` **(S3)** | 0 to 1 | `slice_closing_radius`, which counts from each side, so half of it. Gaps between the walls of one part narrower than this are filled. 0 is a value: none. Usually 0.098 |
| `first_layer_shrink_mm` | 0 to 1 | On each side |
| `support_shape` | `tree`, `normal` | |
| `support_from_plate_only` | `off`, `on` | |
| `support_angle_deg` | 1 to 89 | |
| `support_gap_mm`, `support_gap_below_mm` | 0 to 2 | Between a support and what it holds up, and what it stands on |
| `support_side_gap_mm` | 0 to 5 | |
| `brim_width_mm`, `brim_gap_mm` | 0.4 to 30, 0 to 2 | The width counts when `bed_grip` is `on`; Orca picks its own for `auto` |
| `skirt_loops`, `skirt_distance_mm` | 0 to 10 whole, 0 to 20 | Left out by itself where there is no room, as before |
| `fan_percent`, `fan_low_percent`, `bridge_fan_percent` | 0 to 100 | On quick layers, on slow ones, on bridges. If only one of the first two is sent the other gives way; both, and the low one higher, is `out_of_range` |
| `fan_off_layers`, `layer_time_s` | 0 to 100 whole, 0 to 300 | |
| `retraction_mm`, `retraction_speed_mm_s`, `lift_mm` | 0 to 15, 1 to 200, 0 to 5 | The speed is for both ways |
| `flow_percent` | 70 to 130 | |

**Nothing that holds a program, a path or free text is a setting,** in any request.

**Added by G1: printers and filaments of the user's own.** `/health` lists `slicer.custom`. The server keeps none: they are sent whole each time. Wherever a request has `printer` or `filament` (`/slicer/jobs`, `/slicer/arrange`, `/slicer/orient` and the three below), it may be an id or an
object. **A field that is not listed is refused,** and so is one that is missing from a printer. An error's `field` is `printer.width_mm`, `filament.nozzle_c` and so on. Names stay in the app.

| Object | Fields |
|---|---|
| A printer | `base` (the id of one of the server's), `shape` (`rectangle`, `round`), `width_mm`, `depth_mm` (for `round` left out: the width is the diameter), `height_mm`, `zero` (`corner`, `centre`), `nozzle_mm`, `max_nozzle_c`, `max_bed_c`, `max_speed_mm_s`, `max_acceleration_mm_s2`, `confirmed` (must be `true`: the user has confirmed the size and the temperatures) |
| A filament | `base` (the id of one this printer can use), and any of: `nozzle_c`, `first_layer_nozzle_c`, `bed_c`, `first_layer_bed_c`, `nozzle_low_c`, `nozzle_high_c`, `density_g_cm3`, `max_flow_mm3_s`, `flow_percent`, `fan_percent`, `fan_low_percent`, `bridge_fan_percent`, `fan_off_layers`, `layer_time_s`, `retraction_mm`, `retraction_speed_mm_s`, `lift_mm` |

**The ceiling** is `HARDEST_...` in `backend/app/slicer/limits.py`: 300 °C nozzle, 120 °C bed, 80 °C chamber. Nothing raises it, and every limit of every printer is checked against it when it is made. Ranges: sides and height 50 to 1000 mm, nozzle 0.1 to 1.2 mm, speed 10 to 1000 mm/s, acceleration 50 to 50000 mm/s².
**Start and end code** is the base's. On a plate unlike the base's (another size, shape, zero point or less height) its moves must stay on the user's plate, unlike a printer of Orca's own, whose code may use a chute beside it: if they do not, the file is `unsafe_gcode` and the message says to choose another base. Another nozzle size than the base's scales the line widths and layer heights.

| Request | Answer |
|---|---|
| `POST /slicer/printer` | `{printer}` gives what `GET /slicer/printers/{id}` gives. `id` is empty for one of the user's own |
| `POST /slicer/filaments` | `{printer}` gives what `GET /slicer/printers/{id}/filaments` gives |
| `POST /slicer/defaults` | `{printer, filament, quality}` gives what `GET /slicer/defaults` gives |
| `GET /slicer/printers/{id}/code` | `{start, end}`, the maker's own code as text, to be shown |

`GET /slicer/printers/{id}` also answers `max_speed_mm_s` and `max_acceleration_mm_s2`, for filling in the form. The file check now also refuses `M568` and `M303`, follows `M141`, `M191` and Klipper's chamber heater (80 °C at most, off at the end), and for a printer of the user's own checks the speed of every move.

**Errors:** `{detail: {code, message, field}}`, with a message a person can read. Codes: `unknown_printer`, `unknown_filament`, `unknown_setting`, `out_of_range`, `over_temperature`, `off_plate`, `too_tall`,
`mesh_open`, `too_large`, `model_expired`, `slicer_failed`, `unsafe_gcode`, `timed_out`. **Added (A):** `not_installed` (503), `queue_full` (503), `unknown_quality`, `unknown_job`, `bad_model` (not a usable STL),
`bad_request`, `not_ready` (G-code asked for before it is done). `field` is a setting's name, `printer`, `filament`, `quality`, or a part as `items[0]`. `too_large` also means too much memory.

**Settings.** Our names, never Orca's, in the API and in saved files:

| Name | Values | In Orca |
|---|---|---|
| `layer_height_mm` | number | `layer_height`; the first layer keeps the profile's |
| `speed_mm_s` | number | `sparse_infill_speed`; the outer wall, inner wall, solid infill, top and gap speeds change in proportion. First layer, bridges, travel **and supports** stay at the profile's. |
| `walls` | 1 to 10 | `wall_loops`. The app shows millimetres: `walls` x `wall_line_mm`. |
| `infill_percent` | 0 to 100 | `sparse_infill_density` |
| `nozzle_c`, `bed_c` | number | The nozzle and plate temperatures, keeping the profile's first-layer difference |
| `supports` | `off`, `on` | `enable_support`, with `support_type` `tree(auto)` |
| `bed_grip` | `off`, `auto`, `on` | `brim_type`; confirm Orca's own values for it |

## Agreed between sessions: how an app finds the extras

H1 and H2 both follow this, and H3 builds on it. `docs/one-server-scope.md` section 4, "As built", says what the server answers.

1. **What is saved wins.** An address the app already has for an extra, typed or found earlier, is never changed or replaced by itself. Server projects are remembered by the store's address: swapping `http://pi:8200` for
   `http://pi:8000/store` would make the same project look like another and strand unsent changes. Moving over is H3: a button, which changes the address and keeps the name
   (`docs/one-server-scope.md` section 5, "As built").
2. **Nothing saved for an extra, and `/health` lists it in `services`:** its address is the server's own address plus the path. For the relay and hub, `http` becomes `ws` and `https` becomes `wss`. The old `project_store` and `session_hub` fields,
   which are complete addresses, are used only when no path is listed, or when they are at the server's own scheme, host and port. (Changed by R1: they came first, which gave a new app an address its one key does not open.)
3. **The key:** an extra's own key if one is saved. Otherwise the server's key, **but only when the extra is at the server's own scheme, host and port. The server's key is never sent anywhere else.**
   The server's key typed for an extra at the server's own address is not saved as that extra's: it would stay behind when the server's key changes (R1).
4. **A path that is not `/` plus letters, digits, dashes or underscores is ignored.** So is anything that is not text.
5. **Refused with 401:** say that this extra has a key of its own, and where to type it. Do not ask again in a loop.
6. **An older server has no `services`:** everything works as it does today. An extra that has been switched off, or a server that does not answer, never deletes a saved address, key or project.
7. **The pairing code stays version 1** and carries the server's address and key. The extras (`p`, `h`, `r` and their keys) are added only when they were typed by hand or their address is not the server's own. A headset that already knows the
   server keeps the extras it has when the code does not mention them.

---

## Brief A: Orca inside the backend

**Goal.** The CAD backend can slice a model with OrcaSlicer, safely, through the API above. **Not yours:** anything in `client/`; meshing CAD bodies (stage 3); overlapping parts;
the time slider.

**Read:** this file's Facts and API sections. `docs/slicer-scope.md` sections 5 ("On the server") and 7. `backend/Dockerfile`. `backend/app/document/jobs.py`, as an example of the
house style only: it refuses a second job, yours queues.

**Build**

1. **Image** (`backend/Dockerfile`): move to `mambaorg/micromamba:2-ubuntu24.04`. Add Orca in its own build stage, choosing the file by architecture and checking the sha256. Build argument
   `WITH_SLICER`, default 1; with 0 neither Orca nor its libraries are in the image. Leave out resources slicing does not need, and say in the PR how big the image is before and after.
   Include Orca's licence text and a note of the exact source release. Put the download, check and unpack in one script under `backend/` that the Dockerfile runs and that also works by itself on an
   Ubuntu 24.04 cloud session: B1 and B2 need a real Orca to test against.
2. **Package** `backend/app/slicer/`, with `router.py` added in `backend/app/main.py`. Find Orca by the `ORCA_SLICER_DIR` variable, set in the image. Add `slicer` to `/health`'s `api_features`
   **only when it is installed** (`API_FEATURES` in `main.py`).
3. **Profiles:** move `tools/slicer_spike/flatten_profiles.py` in and build the lists for the API. Reading every maker's files is slow, so do it once, when first asked. Some profiles have an
   empty `printable_area` point; do not fall over.
4. **Our limits:** a small table of printers with confirmed maximum temperatures. The Ender's come from Creality's own specification; cite it. For any other printer use 260 °C nozzle and
   110 °C bed with `limits_confirmed: false`. Beside it, one small table of **our own changes to a profile**, applied after flattening and empty for now: the first print may tell us to
   change the Ender's PLA temperature or its support speed, and that should be a one-line edit.
5. **Before slicing:** known settings only, right type and range, temperatures within limits, every part inside the outline and height and out of excluded areas, mesh closed. Never pass a
   client's text to Orca as a setting name, a path or G-code.
6. **Running:** one job at a time, others wait in a queue of up to 10. Its own temporary folder and `HOME`. Time limit 5 minutes and memory limit 1.5 GB, both set by environment variables. Measure
   memory actually used: Orca reserves far more address space than it uses, so `RLIMIT_AS` would kill good jobs. Cancel and time-out must stop the whole process group.
7. **After slicing:** move `tools/slicer_spike/gcode_check.py` in and extend it for arcs (`G2`, `G3`) and for plates whose zero is in the middle.
   It treats `G90` / `G91` as changing the extruder too, which is right for Marlin but not for Klipper, where only `M82` / `M83` do; over half of Orca's entries are Klipper. A real failure gives `unsafe_gcode` and no file.
   Start code that relies on printer macros gives `check: partial`, not a failure, but temperatures and movement are still checked.
8. **CI** (`.github/workflows/backend-verify.yml`): slice for real inside the image on both platforms. These tests belong in the `core` leg. Set `DIDSA_REQUIRE_SLICER=1` there, so a missing Orca **fails** the tests instead
   of skipping them. This is the first time Orca runs on ARM.
9. **Tidy up:** the bracket goes to `backend/tests/data/slicer/`; delete `tools/slicer_spike/` and its lines in `REUSE.toml` and `LICENSING.md`. In `docs/backend-setup.md`, say what the slicer adds and how
   to build without it. The Termux route simply has no slicer for now.

**Tests** (`backend/tests/test_slicer_*.py`)

- Without Orca, using a stand-in program: every error code; queueing; cancel; time-out leaves no process behind; a crash is reported and the next job still runs; files are gone after delete and
  after an hour; no key is refused; `/health` with and without it.
- The checker: the bracket passes; 400 °C, printing before heating, leaving the plate, a heater left on, an arc that bulges off the plate, a macro start.
- With Orca: the bracket within 3% of the times and weights above, supports off and on; every setting in the table changes the G-code; PETG; a part turned 30 degrees lands where it was put;
  PA-CF is not offered for the Ender.

**Done when:** the whole CAD suite passes in the new image on both platforms; CI slices the bracket on both; the PR gives the image size and the slicing time on ARM.

**Say you could not verify:** the owner's Raspberry Pi, and any print.

**Reviews:** `high`, then `medium`. Ask the reviewer to look hardest at steps 5, 6 and 7.

---

## Brief B1: the Slicer screen

**Goal.** From the home screen: open a model file, see it on the printer's plate, slice it on the server, save the G-code. **Not yours:** moving or turning the part (B2), the time slider and
coloured warnings (C), sending from 3D modelling (D), slicing without a server.

**Read:** the API section above. `docs/slicer-scope.md` section 6, from the start through "The main screen". `docs/slicer-ux-scope.md` sections 1, 2 and 8, and look at `docs/slicer-ux/phone.png` and
`desk.png`. `docs/flutter-widget-test-lessons.md`. In the code: `client/lib/home/home_screen.dart` (`_tiles`, `HomeTile`); `client/lib/mesh_viewer/mesh_data.dart` (`DecodedMesh`,
`decodeStl` and the others); `mesh_viewer_render.dart` (`buildMeshViewerNodes`, `applySceneLighting`); in `mesh_viewer_screen.dart` only `_MeshViewerViewport`;
`client/lib/layout/layout_mode.dart` (`LayoutModeScope`).

**Build,** all new code in `client/lib/slicer/`

1. **Tile** "Slicer", beside Mesh tools, never locked. It says "Full slicer" when the server's `api_features` has `slicer`. Otherwise it says "Needs a server" and opens the screen, which
   explains why. (Offline slicing arrives in stage 4.) `HomeStatusController._probeServer` (`client/lib/home/home_status.dart`) already reads `/health` and throws the body away: take `api_features` from there into
   `HomeStatus`, and add it to `==` or the tile will not update. The home screen has three styles, so check the extra tile in each.
2. **`slicer_api.dart`:** its own small client. Do not add to `document_api_client.dart`.
3. **`slicer_controller.dart`:** the state, with no widgets: printer, filament, quality, settings, the part, the job, the result. Any change after slicing marks the result **out of date** and turns
   Save off. Late answers from an earlier request are ignored.
4. **`plate_view.dart`:** the plate from `outline`, `excluded` and `height_mm`, a 10 mm grid, which side is the front, and the part in the middle, sitting on it. Orbit and zoom. B2 adds dragging
   and stage 3 more parts, so hold a **list** of parts with a matrix each, and keep drawing apart from the sums.
5. **The screen,** laid out as in the pictures, without the slider: printer and filament always at the top; temperature, speed, layer height, wall thickness, infill, supports, bed grip; the result
   (time, **finish time**, grams, cost) at the bottom beside **Slice**, then **Save**. PC layout through `LayoutModeScope`. Leave a clear place for the slider.
   - **Finish time (owner):** "2 h 40, done about 19:20 if you start now", kept up to date while the screen is open and shown again after Save. The Ender's own "Remain" figure was badly wrong, so say to go by ours.
   - **Cost:** nothing in the API gives a price. Ask once for the price of a kilogram of each filament, remember it, and leave cost out until there is one.
6. **Choosing a printer:** a searchable list, the Ender first. Show "Not tested by us" for all but printers the owner has confirmed, and "We can't fully check this printer's file" when
   `checked` is false. Remember the choice and the settings.
7. **Opening a file:** STL, OBJ, PLY, glTF. Send the **full** mesh, never one thinned by `maxTriangles`. glTF is in metres and Y-up; the others are taken as millimetres. If the size looks wrong
   (under 1 mm, or over a metre), ask whether it is metres, inches or millimetres.
8. **Supports** says "Needed" when a slice reports `supports_needed`, with one tap to turn them on.
9. **Save:** a file the printer's card can read, ending `.gcode`, with a short name of letters, digits and dashes. Also Share (`_exportMesh` in `mesh_viewer_screen.dart` shows how the app does it). Tell the user to watch the first print with any new printer or filament.
10. **About and credits,** reached from home settings (`HomeSettingsScreen`) and from a small line in the slicer, "Slicing by OrcaSlicer" (`/slicer/info`). It lists OrcaSlicer with its licence and source link, DIDSA's own licences,
    and Flutter's `showLicensePage` for the rest.

**Never copy Orca's setting descriptions or profiles into `client/`.** Write our own words. That includes tests: `bracket.stl` and real answers saved from `/slicer` belong to the AGPL side, so client tests build their own small
shapes and made-up printers. Lists fetched from the server are used as they arrive, never saved into the app's source.

**Tests** (`client/test/slicer_*_test.dart`): the controller (out of date, late answers, every error code gives a readable message, an expired model is sent again by itself); the plate for square, round and
excluded-area outlines; the full mesh is sent; units; wall thickness in mm to `walls` and back; the tile with a server, with an older server and with none; small phone and PC layouts without
overflow; About lists OrcaSlicer.

**Done when:** the bracket goes from the tile to a saved `.gcode` against a real backend with Orca. Run that yourself on the Linux build, and put screenshots at phone and PC size in the PR.
(The build needs `libgtk-3-dev`, which a cloud session does not have; Orca comes from A's script.)

**Say you could not verify:** a real phone or Windows, touch feel, a print.

**Reviews:** `high`, then `medium`.

---

## Brief B2: moving and turning the part

**Goal.** The user can put the one part where and how they want it. **Not yours:** more than one part, copies, Arrange, resizing (D).

**Read:** `docs/slicer-ux-scope.md` sections 1, 4 and 7. The code in `client/lib/slicer/` from B1. For ray and ring sums: `client/lib/viewport3d/component_gizmo.dart` (`rayPlaneHit`),
`section_gizmo.dart` (`angleOnRotationPlane`), `mesh_hit_index.dart` (`MeshHitIndex`).

**Build**

1. **Select** by tapping the part; tap the plate or Done to leave. On a phone the bottom panel swaps to the part's tools (agreed by the owner). On a PC nothing swaps.
2. **Move:** drag it across the plate, always sitting on it, clicking into line with the middle. X and Y boxes, and Centre. A drag that starts off the part moves the view instead.
3. **Turn:** a ring that clicks every 15 degrees, any angle typed, -90 and +90.
4. **Lay flat:** tap a face and it goes on the plate. A curved or tiny face says it cannot be used.
5. **Tip over:** quarter turns forwards and sideways.
6. **Undo and redo** for all of it. One drag is one step.
7. **Checks while dragging:** off the plate, too tall, or in an excluded area turns the part red, stops Slice and offers **Fix** where there is one. Use the part's outline as seen from above, not
   its box, or a turned part is refused wrongly. Changing printer keeps the part where it is, measured from the middle of the plate, and runs the same checks.

**Tests:** the sums on their own (outline against square, round and excluded plates; lay flat from any direction; always on the plate after every tool); gestures with a mouse and with touch;
undo; the panel swap; the matrix sent matches what is drawn.

**Done when:** a part moved, tipped and turned in the app comes out in the G-code at that place, within 0.5 mm, against a real backend.

**Say you could not verify:** touch feel on a real phone.

**Reviews:** `high`, then `medium`.

---

## Brief C1: warnings, and better ways up

**Goal.** The user knows before printing what is likely to go wrong and what it costs, with a one-tap fix where there is one. **Not yours:** the time slider (C2), several parts (D2).

**Read:** `docs/slicer-scope.md` sections 6 ("Warnings") and 7. "First print" in the Hand-over. The code in `client/lib/slicer/`. "Added by D1" above for `/slicer/orient`.

**Build**

1. **One pure file of rules**, `print_warnings.dart`: settings, printer, filament, the part's size and the slice's answer in; a list of warnings out, each with a level (yellow, orange, red), words, what it costs, and a fix if there is one.
   **Every limit sits in one table at the top**, each with where it came from, marked provisional. The owner will correct them from real prints. Do not invent a source: "our guess" is an honest one.
2. **The rules:** layers thick or fine for the nozzle; few walls or little infill; much faster than this profile; more plastic per second than the filament's profile allows; nozzle outside the filament's stated range; supports needed but off;
   tall and narrow with no brim; a wall thinner than the nozzle if it can be told cheaply (else leave it out and say so); ABS, ASA, nylon or PC on an open printer (say it only when we know the printer is open, otherwise "if your printer is open").
   Where a rule needs a figure the server has and does not send (the filament's largest flow), add it to `/slicer/defaults` as a new field, and cope without it.
3. **Showing them:** the worst one beside the result, the rest a tap away. A word and an icon as well as the colour. The settings that cause one are marked where they are.
4. **Red asks before saving:** "Print anyway". Blocked stays blocked, as today.
5. **Best way up:** a button that asks `/slicer/orient`, slices each answer, and shows them side by side: time, plastic, supports or not. Picking one is one undo step. Only when `/health` lists `slicer.send`.
6. `slicer_screen_test` checks eight sizes for overflow: add the messages there. `test/support/fake_slicer.dart` is a made-up server.
7. The words follow section 6: "likely", never "will". No warning at all on the profile's own settings for a plain box, or people learn to ignore them.

**Tests:** each rule just inside and just outside its limit; the Ender's own defaults with the bracket give only "supports needed"; missing figures never crash or warn; fixes clear their warning; ways up with 0, 1 and 4 answers, cancelled half way, and
with the queue full.

**Done when:** against a real backend, the bracket warns with supports off, stops warning with them on, and Best way up finds one that prints faster than 2 h 40 or says there is none.

**Say you could not verify:** whether the limits are right. Only prints can tell.

**Reviews:** `high`, then `medium`.

---

## Brief C2: the print time slider

**Goal.** Drag one slider, or type a time, and the settings follow, with real times. **Not yours:** the warnings' limits (C1).

**Read:** `docs/slicer-scope.md` section 6, "The print time slider". The code in `client/lib/slicer/`, C1's rules first (the slider goes at the top of `_panel` in `slicer_screen.dart`, where B1 left a comment). `backend/app/slicer/jobs.py`.

**From C1:** `printWarnings()` (`print_warnings.dart`) takes any settings, so ask it about each stop. `SliceRunner` (`slice_runner.dart`) runs one slice; `WaysUpSearch` (`ways_up.dart`) shows how to stop and drop them. On the Ender at 0.2 mm layers the infill
stops getting faster at about 150 mm/s. Speed is red from 2.5 times the profile's, so a ladder's ordinary stops stay below that: only the last may be red. Supports are never changed by a ladder.

**Build**

1. **Four ladders** (Balanced, Looks, Strength, Least plastic) of about eight stops from finest to fastest, in one pure file: each stop is a set of changes to the profile's own settings, so it works for any printer. The table in section 6 says what
   saves time and what does not. The middle is the profile exactly as it is.
2. **Real times.** Stops are sliced in the background, the nearest first, and kept for as long as nothing else changes. Until then a stop shows "about", worked out from the ones already sliced. A big part (its first slice took over 10 s) slices only
   the stop chosen.
3. **The queue must stay free for people.** It holds 10 jobs, one running at a time, for everybody. Add `background: true` to `POST /slicer/jobs`: such a job runs only when nothing else waits, gives way (stopped and tried again later) when a normal
   one arrives, and at most 8 may wait per server. Slicing the same thing the user then asks for must not be done twice. An older server has no such field: then slice only the stop chosen. Check that first. **(Corrected by C2:** by its code, it does not answer `bad_request` but ignores the field, so the app looks for `slicer.background` in `/health`.)
4. **Answer `POST /slicer/jobs` at once.** Today the server checks every triangle first (10.7 s for 4 million, on a PC), and if the connection drops meanwhile the app never learns the job's id and cannot stop it. Check the model inside the job
   instead; the same error codes then come from the job. The app already reads errors from both places: confirm it.
5. **The track is coloured** by C1's worst warning at each stop, with a mark as well as a colour.
6. **Locks:** typing or changing a setting by hand locks it, shown with a padlock; the slider works round it. Tap the padlock to hand it back. If everything is locked, the slider says so.
7. **Type a target time:** picks the nearest stop, and says so when it cannot be reached.
8. Temperature is not moved by any ladder in this version. The scope allows it "only if the flow needs it": leave it out, and say so.
9. Leaving the screen, or changing the part, stops what is being sliced ahead.

**Tests:** every stop of every ladder is inside the server's limits for the Ender, for a 0.2 and a 0.8 mm nozzle, and for a fast printer; times go down along each ladder for the bracket and the cube (a real-Orca test in `backend/tests`, marked like
A's); locks; targets out of reach; late answers for an old part ignored; two apps at once, where the normal job goes first.

**Done when:** against a real backend, the bracket's slider shows eight real times without holding up a slice asked for by a second app.

**Say you could not verify:** how long this takes on a Pi, and prints at any stop but the middle.

**Reviews:** `high`, then `medium`.

---

## Brief D1: the server side of Send to slicer

**Goal.** The server can turn chosen CAD bodies into models, arrange several parts, suggest ways up, and refuse overlapping parts, through the API marked "Added by D1". **Not yours:** anything in `client/`; the
time slider; more than one plate in one job (the app sends one job for each plate).

**Read:** this file's Facts and API sections. `docs/slicer-ux-scope.md` sections 4 to 7, 9 and 10. All of `backend/app/slicer/`. In `backend/app/document/router.py` only `_export_bodies_or_400`, `_merged_body_mesh_data`,
`_walk_assembly_export_bodies` and `_assembly_export_bodies_or_400`; in `mesh.py`, `tessellate_shape` and `MeshQuality`.

**Build**

1. **Bodies to models.** A new small module with its own router under `/document`, so it gets the document session; add only the lines `router.py` or `main.py` needs. Reuse `_assembly_export_bodies_or_400`, whose `sources` gives
   each body's occurrence path and id. Only solids. Mesh finely enough for printing: no more than about 0.01 mm from the true shape on a 60 mm part, and say in the PR what a gear costs in triangles and time.
2. **Fingerprint** from the solid in its own place, before the assembly moves it. The same solid must give the same answer after a restart.
3. **Hand the mesh to `Slicer.add_model`** without a trip through the client. CAD work must not wait for it, nor it for a running slice.
4. **Overlap check** in `Slicer.prepare`: two parts whose outlines seen from above overlap by more than 0.05 mm are refused with `overlap`. Use the real outline, not its box or hull, or parts that nest are refused wrongly.
5. **Arrange** with Orca, positions only, no slicing (0.1 s for 60 parts here). Two traps are in the UX scope section 10: in its placement list only the first copy is absolute, and there is no field for turning. Try whether it
   respects parts that must stay put; nobody has. If it does not, place the rest with a simple packer of our own on the real outlines. Everything it answers must pass the overlap and plate checks before it is sent.
   Round plates and excluded areas included.
6. **Ways up:** Orca's own choice, plus the largest flat faces of the part. Drop near duplicates and any that do not fit the printer.
7. These three must not sit in the slicing queue behind a five-minute job, and must still have a time limit, a memory limit and the process-group stop A built.

**Tests:** a box, a gear and an assembly with a moved and a patterned part, each landing in the G-code where the CAD says; a hidden body, a surface body, an unknown body; two documents open in two sessions; the fingerprint after a move,
an edit and a restart; overlapping, touching and nested parts; arranging copies, kept parts, a round plate, an excluded area, too many for one plate; ways up for the bracket (Orca stood it on end).

**Done when:** two bodies of a real assembly are sent, arranged and sliced through the API, and the G-code is within 0.1 mm of where it should be. CI is green on both platforms.

**Say you could not verify:** a Raspberry Pi, and any print.

**Reviews:** `high`, then `medium`. Ask the reviewer to look hardest at steps 1, 4 and 5.

---

## Brief E: one address, one key (server side)

**Goal.** A short `.env`, copied from a tracked example, starts the server, extras are optional, and everything is reached at one address with one key. **Not yours:** either app, or moving existing projects to a new address.

**Read:** `docs/one-server-scope.md` sections 2, 4, 5, 7, 8 and 9 (stage 1 only). `docker-compose.example.yml`. `docs/backend-setup.md` up to the Android part. In `backend/app/main.py`, only the `/health` route.

**Build**

1. **Front door:** a pinned official Caddy image, for x86-64 and ARM, on port 8000. `caddy validate` (2.10.0) accepts this; uploads of 200 MB must get through it:

   ```
   {
   	admin off
   	auto_https off
   }

   :8000 {
   	handle_path /store/* {
   		reverse_proxy project-store:8200
   	}
   	handle_path /sessions/* {
   		reverse_proxy session-hub:8300
   	}
   	handle_path /browser/* {
   		reverse_proxy browser-relay:8100
   	}
   	handle {
   		reverse_proxy cad-backend:8000
   	}
   }
   ```

   The CAD backend must keep every path it has now. Browser pages and live sessions use WebSockets, which must stay open.
   **The old start command must still work.** `docs/backend-setup.md` tells people to run `up -d --build cad-backend`, which starts only that service, so nothing would answer on port 8000 any more. Making
   `cad-backend` depend on the front door should fix it (not tried).
2. **Extras, one switch each, in a tracked `.env.example`** (owner). None on by default. Its core, to which you add a comment on how to make a key, and commented-out lines for `PROJECT_STORE_ROOT`, separate keys
   and `WITH_SLICER=0`:

   ```
   CAD_API_KEY=pick-a-long-random-key

   # Extras: remove the # to turn one on, then start the server again.
   #DIDSA_STORAGE=on
   #DIDSA_SESSIONS=on
   #DIDSA_BROWSER=on

   # Leave these two as they are.
   COMPOSE_FILE=docker-compose.example.yml
   COMPOSE_PROFILES=storage-on,sessions-on,browser-on
   ```

   - In the compose file: `profiles: ["storage-${DIDSA_STORAGE:-off}"]`, and the same for the others. Tried with `docker compose config` on a stand-in file.
   - **Not** a commented-out `COMPOSE_PROFILES` line for each extra: with two of them uncommented, only the last counts and the other extra silently stays off.
   - Keep the `DIDSA_` prefix. Variables set in the shell win over `.env`, and `BROWSER` is often set on Linux.
   - Only `on` works. Make the start-up check or the guide catch `yes`, `true` and `1`, so storage is never off without a word.
   - `.gitignore` ignores `.env.*`: add `!.env.example`, and nothing else. New root files (this one, the Caddy file) also need adding to `REUSE.toml`.
   - **Do not rename the compose file** to `compose.yaml`: Compose would then prefer it over a `docker-compose.yml` of the owner's own.
3. **One key:** each extra's key falls back to `CAD_API_KEY`. A set-up with four keys starts exactly as before. The file must not refuse to start because an unused key is missing.
4. **Old ports stay open** (8100, 8200, 8300) for devices that already use them.
5. **`/health`** gains `"services": {"store": "/store", ...}`, listing only what is on. The compose file passes the backend the same `DIDSA_` switches; without them the field is `{}`, so a phone server, which
   has no front door, never advertises a path that does not exist. `project_store` and the hub's field do not change. **Never put a path in the old
   fields:** today's app would save it as a complete address.
6. **Guides:** `docs/backend-setup.md`: copy `.env.example` to `.env`, set the key, `docker compose up -d --build`. Upgrade notes whose **first line** says to add `DIDSA_STORAGE=on` and the `COMPOSE_PROFILES` line, or storage will not
   start. Someone running their own copy of the compose file gets none of this until they move to the tracked one; say so. The other services' READMEs where they
   mention keys.

**Tests:** `docker compose config` for: one key and no extras; each extra; all of them; `.env.example` as it stands; four keys; a key missing altogether, which is refused; and that `up cad-backend` alone brings the front door with it. A new CI job that starts the stack with storage and sessions and checks, through
port 8000: CAD answers, a file saved and read back is identical, a wrong key is refused, a WebSocket opens, and CAD still answers with the store stopped. Backend tests for `services`.

**Done when:** that CI job passes, and a set-up made from today's example with four keys still works.

**Say you could not verify:** the owner's Raspberry Pi, a tunnel, HTTPS, the apps, a long live session with voice.

**Reviews:** `high` (it handles keys), then `medium`.

---

## Brief H1: one server in DIDSA CAD

**Goal.** Someone who types one address and one key reaches storage too, and pairs a headset with the same two things. **Not yours:** moving existing projects to a new address (H3), the VR app, switching extras on from the app.

**Read:** "How an app finds the extras" above. `docs/one-server-scope.md` sections 4, 5 and 7. In `client/lib/`: `config.dart`, `home/server_screen.dart`, `home/storage_screen.dart`, `home/home_status.dart`, all of `vr_pairing/`.
`docs/vr-headset-pairing.md`, "The code's contents". `docs/flutter-widget-test-lessons.md`.

**Build**

1. **One small pure file** for the rules above (address, key, what `/health` said), used everywhere, with no widgets.
2. **Server screen:** after Connect, a line for each extra: "Storage: on", "Live sessions: on", "VR browser: on", or "off on this server". Say nothing about them for an older server.
3. **Storage** is used straight away when found, with nothing to type. A found address is then saved, so that rule 1 protects it. Separate addresses and keys, today's fields, go under **Advanced**, still editable and shown open when
   something typed is in use.
4. **Pairing:** rule 7. Replace the words "not the CAD key". Update `docs/vr-headset-pairing.md`.
5. B1 is also teaching `HomeStatusController` to read `/health`, for the slicer. Bring `main` in often and keep one reader, not two.

**Tests:** every rule above, the key rule hardest (other host, other port, `http` against `https`, a user name in the address); an existing install with `http://pi:8200` and unsent changes is left exactly as it was after connecting to a new server; an
older server; an extra switched off later; the pairing code before and after; both layouts.

**Done when:** against the real stack (`docker compose`, storage on) a fresh app reaches storage with one address and one key, and an app set up for port 8200 still syncs there.

**Say you could not verify:** a real phone, a Pi, a tunnel.

**Reviews:** `high` (keys, and people's projects), then `medium`.

---

## Brief H2: one server in DIDSA VR

**Goal.** A headset given one address and one key can open projects, join and host sessions, and browse. **Not yours:** moving existing projects to a new address (H3), the DIDSA CAD app.

**Read:** in DIDSA-CAD, "How an app finds the extras" above and `docs/one-server-scope.md` sections 4, 5 and 7. In DIDSA-VR: `docs/servers.md`; `scripts/landing/` `server_store.gd`, `server_probe.gd`, `server_address.gd`, `pairing_payload.gd`, and
the Servers page in `launcher_window.gd` (search for `_form`); in `scripts/cloud/cloud_manager.gd`, `scripts/session/session_manager.gd` and `scripts/browser_window.gd` only where an address or key is set; `tests/README.md`.

**Build**

1. **One small file** for the rules above, used by all three extras. Today's hub lookup (`session_hub` in `/health`) goes through it.
2. **Servers page:** one address and key. What was found is shown beside the server ("Storage on, Live sessions on"). Today's Relay, Hub and Store forms move behind **Advanced**.
3. **Projects:** the folder of local copies is named after the store's address (`scripts/cloud/cloud_paths.gd`). A headset with a saved store must go on using the same folder, whatever the server says.
4. **Pairing:** a code with only an address and key is complete. Pairing again with a known server keeps the extras it has (rule 7).
5. Update `docs/servers.md` and `docs/server-projects.md`.

**Tests:** every rule above, the key rule hardest; an existing `servers.cfg` with a store on port 8200 keeps its folder and unsent changes; an older server; re-pairing; the page's new layout. Add them to `tests/run_all.sh` and `tests/README.md`.

**Done when:** against the real stack (DIDSA-CAD's `docker compose`, storage and sessions on) one address and key opens a project and hosts a session, in a live-backend test. If CI cannot run that stack, run it yourself and say so.

**Say you could not verify:** a headset, a tunnel, a Pi.

**Reviews:** `high`, then `medium`.

---

## Brief H3: moving to one address, in DIDSA CAD

**Goal.** Someone whose app uses `http://pi:8200` presses one button and it uses `http://pi:8000/store`, with every project, local copy and unsent change exactly as before. **Not yours:** DIDSA VR (H4).

**The design, changed by the manager on 23 Dec 2026** from "carry the local copies over" (`one-server-scope` section 5). A project is remembered as `server:<address>|<name>` (`ServerProjectRoot.persistedKey`), and at least six places key on it: sync
state, queued saves, "mine" copies, the file cache, remembered tree rows, recent projects. Copying all of that is where work gets lost. So **nothing is copied or renamed:** the store keeps the address it was first known by as its **name**, and only the address
the app **connects** to changes. If you find this cannot work, stop and tell the manager before building anything else.

**Read:** `docs/one-server-scope.md` section 5; "How an app finds the extras" above; `client/lib/server_extras.dart`, `config.dart`, `storage/project_root.dart`, `storage/server/remote_storage_service.dart` (where an address is read: `_settings`, `rootFor`, the root check),
`sync_state.dart`, `home/storage_screen.dart`; `project-store/app/api.py` `/health` and `store.py` `__init__`.

**Build**

1. **The store's `/health` gains two fields:** `store_id`, made once and kept in its database; and `instance`, random at each start and never saved. The same `instance` at two addresses proves they reach the same running store. The same `store_id` alone does not: a copied
   data folder has it too.
2. **The app remembers** each store's `store_id` when it talks to it, beside its name and its connect address. An install from before has only an address: that is both, until it moves.
3. **"Use the server's address",** on the Storage screen, when the saved store address is not the server's own and `/health` lists a store there. It asks both addresses. The same `instance`: switch. A different one: say it is another store and change nothing. The old address
   does not answer but the `store_id` it had is the same: ask first, saying what is known. No ID (an older store): do not offer it.
4. **Afterwards** everything sent and fetched goes to the new address, with the key rule of `ApiConfig.keyFor` for that address. Unsent changes go too. A way back: the old address can be typed again and is the same store.
5. **Typing an address by hand** whose `store_id` is one the app knows: say it is the same store, and do the same thing. Otherwise today's behaviour, unchanged.
6. **The pairing code** carries the connect address. Write down in `docs/vr-headset-pairing.md` and `docs/one-server-scope.md` what H4 needs.

**Tests:** before and after a move, with unsent changes, a "mine" copy, a clash, a half-finished large upload and the project open: every one still there, and sent once. Killed at every step of the move (before, between and after each save of a setting). Two stores with the same project
name. A copied store (same `store_id`, another `instance`). An older store. Offline during the move. A second project on the same store. Moving back. An app that never moves behaves exactly as today: run the whole storage suite.

**Done when:** against the real stack, an app on port 8200 with unsent changes moves to the one address, sends them, and another app sees them.

**Say you could not verify:** a real phone, a Pi, a tunnel.

**Reviews:** `high`, fix, then a second full `high`, fix, then `medium` on the last fixes. Ask each for ways to lose or duplicate a file.

---

## Brief H4: moving to one address, in DIDSA VR

**Goal.** As H3, on the headset: one button changes where it connects, and every local copy and unsent change stays where it is. **Not yours:** DIDSA CAD.

**Read:** `docs/one-server-scope.md` section 5, "As built (stage 4)", above all "What DIDSA VR needs"; DIDSA-CAD's `client/lib/storage/server/store_mover.dart` for the rules (both apps are Apache-2.0). In DIDSA-VR: `scripts/cloud/cloud_paths.gd`, `cloud_manager.gd`, `cloud_state.gd`;
`scripts/landing/server_store.gd`, `server_extras.gd`; `main.gd` only where `store_url` is; `docs/server-projects.md`.

**From H3, learnt in its reviews:** build the list of unsent work kept in other folders **first**: it made the rest simple, because no rare case then hides anything. Hand it over by copying the unsent files into the project in use, never by renaming a folder, and drop their base versions unless it is proved to be the same store (version 1
in two stores is not the same file). "Mine" copies are not unsent changes: leave them where they are. Two tables, address to name and name to ID; a name's ID never changes.

**Build**

1. **Name and address apart.** `mirror_dir`, `state_dir`, `host_folder` and `CloudState.store_url` go on using the store's **name** (the address it was first known by). Only `CloudStoreClient` gets the address. Nothing on the headset is moved, copied or renamed: people have the folder in Documents open on a PC.
2. **The table** of address to name and ID, kept beside `servers.cfg`'s entries and written before the address changes.
3. **"Use the server's address"** in the server's Advanced part, with H3's rules: the same `instance` moves, the same ID alone asks, anything else changes nothing. Look for unsent changes under the new address first, in every folder on the headset, not only those of projects the store lists.
4. **Two ways round it to close:** pairing again with a code that has a new `p`, and typing or removing a store by hand (after **Remove store** the headset takes up the server's own `/store` at once, which today looks like another store). Both go through the same check.
5. **An open project** is not moved under the user: ask to close it, or show that nothing it holds depends on the address.

**Tests:** as H3's list, on the headset's own files: unsent saves, "mine" copies, a clash, a half-finished large upload, a project with changes made by hand in the Documents folder; stopped between every two writes; two stores with the same project name; a copied store; an older
store; pairing again; Remove store. A headset that never moves behaves exactly as today: the whole cloud suite.

**Done when:** in a live test against the real stack, a headset on port 8200 with unsent changes moves, sends them once, and a second client sees them.

**Say you could not verify:** a headset, a tunnel, a Pi.

**Reviews:** `high`, fix, then a second full `high`, fix, then `medium` on the last fixes. Ask each for ways to lose or duplicate a file.

---

## Brief D2: several parts on the plate

**Goal.** A plate with several parts and copies, arranged by hand or by one button, on as many plates as it takes. **Not yours:** taking parts from the 3D design, saved plates (D3).

**Read:** `docs/slicer-ux-scope.md` sections 2 to 7. "Built by B2" and "Found by D1" under the Facts, and "Added by D1" in the API. The code in `client/lib/slicer/`.

**From C2** (more under "Built by C2"): what a time belongs to already includes every part and where it stands, but it was never tried with more than one part. Every change of state goes through `_notify()` in `SlicerController`, or the slider shows old times. `off_plate`, `too_tall` and `overlap` now come from the job, not from `POST /slicer/jobs`.
On a small phone with large text little of the settings strip shows: do not make that worse, and better it if it is cheap.

**Build**

1. **Add part** (a file) puts it in free space without moving the others; with none free it waits beside the plate, "Not on the plate". A parts list: on a PC to the left, on a phone a sheet. Rename, remove, tap to select. `openFile` today replaces the part and clears undo: both change.
2. **Copies:** how many, a grid (across, back, gap), or fill the plate. Ghosts until accepted, red where they do not fit, and the button says how many will be added. Copies stay linked (size, tip, lay flat) until **Make separate**. One model is uploaded once.
3. **Arrange:** `/slicer/arrange`, one undo step. **Keep here** pins a part. Kept parts that overlap come back as `overlap`: say which.
4. **More plates** when they do not fit: tabs, each with its own result, Save and file name. **One slice at a time from one app.** A change on one plate leaves the other plates' results alone.
5. **Overlap while dragging,** on the real outlines, both parts red, **Fix** separates them. The server refuses from 0.1 mm: the app must never pass what it refuses. Clicking into line with other parts too.
6. **Size:** percent or millimetres, all ways together, and mirror. Lay flat, footprints and the ways-up search take the tilt to be a pure rotation (B2): check each. Shrink to fit.
7. **What C1 and C2 built must follow:** warnings name the part; best way up checks the new way up for overlap; the slider slices the plate shown. More than 50 parts on a plate is refused by the server: say so before.
8. The words for many copies: "If one comes loose it can spoil the others."

**Tests:** overlap against the server's own answers on the same shapes (a live test with random placements: never "fine" here and refused there); undo across every tool with several parts and plates; linked copies; 50 and 51 parts; plates with results of different ages; a round plate; a plate with an area to keep clear.
Drawing 50 brackets must stay smooth: measure it.

**Done when:** against a real backend, 10 brackets and a second part are arranged on to the plates they need, one is pinned, and each plate's file has its parts within 0.5 mm of where they are drawn.

**Say you could not verify:** touch, and speed on a phone.

**Reviews:** `high`, then `medium`.

---

## Brief D3: Send to slicer

**Goal.** From a design or a mesh to the plate in two taps, and back again when the design changes. **`part_screen.dart` is yours alone:** nothing else that touches it runs beside you, so keep what you add there small, and in files of its own.

**Read:** `docs/slicer-scope.md` section 6, "Ways in". `docs/slicer-ux-scope.md` section 3. "Added by D1" in the API. `client/lib/viewport3d/part_screen.dart` only around `_exportPart` (search for it) and `delete_body_panel.dart`, `move_body_panel.dart` for how bodies are chosen.
`client/lib/mesh_viewer/mesh_viewer_screen.dart`. The code in `client/lib/slicer/`.

**Build**

1. **3D modelling: Send to slicer...** beside Export, shown when `/health` lists `slicer.send`, for a part and for an assembly (placed parts too). Choose solids by tapping or from a list, all shown ones ticked. **Hidden bodies are listed but not ticked** (the owner has been asked). Then the Slicer screen; if the plate has parts, ask **Add to this plate** or **Start a new plate**.
2. **Each body is its own part on the plate,** named as D1 names it. Parts sent together from an assembly keep their places against each other only if the user asks ("Keep together", off at first), since most are printed apart.
3. **Mesh viewer: Send to slicer...** sends the **original file** with the same up-axis, mirror and scale as shown, never the thinned one.
4. **Update:** when the Slicer screen opens or comes back, ask again for parts sent from a design that is still open, and compare `fingerprint`. Changed: "Newer version" and **Update**, which keeps place, turn, size and copies. Say so if it no longer fits. A body that has gone: say so, change nothing.
   The part remembers which design, which body and which `X-Document-Session`; another design with the same ids must never be taken for it.
5. **Saved plates:** the plate saves itself on the device as it is changed: models (once each), placements, printer, filament, settings. **Recent prints** on the Slicer screen lists them: open, rename, delete, with a limit on how many and how much space, and a way to free it. A plate that cannot be read is skipped, not fatal.
   Models are kept with the plate, so it opens with no server.
6. Nothing in a saved plate names a server address or a key.

**Tests:** assembly parts placed twice; a hidden body; surfaces refused in words; Update after an edit, after only moving, after deleting the body, and with another design open; a saved plate from a newer version of the app; killed while saving; the mesh viewer's file against the shown one for every axis and mirror choice.

**Done when:** against a real backend, two bodies of an assembly go to the plate, one is edited and updated in place, and the plate comes back after the app is restarted. The whole client suite passes: `part_screen_test.dart` above all.

**Say you could not verify:** a phone.

**Reviews:** `high`, then `medium`.

---

## Brief G1: all settings, and your own printers and filaments

**Goal.** Everything worth changing can be changed, found and put back, and a printer Orca does not know can be used safely. **Not yours:** AI (G3), layers (G2).

**Read:** `docs/slicer-scope.md` sections 6 (above "The print time slider"), 7 and 8. The API and its settings above. `backend/app/slicer/settings.py`, `limits.py`, `profiles.py`, `gcode_check.py`. The code in `client/lib/slicer/`.

**Build**

1. **About 40 more settings, under our own names,** added to the API table first. Choose them by what people change: separate speeds (outer wall, inner wall, top, supports, first layer, travel), line widths, top and bottom layers, infill pattern, seam, cooling, retraction, acceleration, support style, **support from the plate only**, a gap under
   supports, **no supports in small sideways holes** if Orca has it, first layer height, XY and hole size corrections, brim width, skirt. Each has a type, a range the server enforces and a plain sentence of help **in our own words** (Orca's descriptions are AGPL and must not go in the app).
   **Nothing that holds a program or a path is ever a setting:** no start, end or layer code, no post-processing.
2. **All settings:** searchable, grouped, a mark on each changed one and a way back. The slider and locks (C2) go on working: a setting the ladder does not know is left alone.
3. **My printers and My filaments:** "based on X, with these changes", kept on the device, sent whole with each job. A printer: size, shape, height, nozzle, zero point, highest temperatures and speeds. **The user must confirm the size and the temperatures.** The server checks them against its own hard ceiling and never above it. Start and end code
   comes from the base printer and is shown, not edited.
4. **Export and import** of both as a small file: checked the same way, unknown fields refused, never a key or an address in it.
5. **The hole that came out 4.99 for 5.2:** a "Hole size" setting, and a yellow note on small holes if they can be found cheaply. Else leave the note out and say so.
6. `gcode_check.py` must know a custom printer's limits, not its base's.
7. **From the review (R2):** an empty setting in any profile crashes Orca whatever the part, so a user's printer or filament must never be written with one, nor an import. The G-code check does not follow `M568` or chamber heaters: make it do so, or refuse files with them, before printers of the user's own can have either.

**Tests:** every setting reaches the G-code (real Orca, one job each way); every range refused just outside; text that tries to be more than a number; a custom printer smaller than its base refuses a part that fits the base; 400 C refused by every route; imports that lie.

**Done when:** a made-up 300 x 300 printer slices the bracket at its far corner, the file passes our check, and the same part is refused on the Ender.

**Reviews:** `high` (safety), then `medium`.

---

## Brief G2: layer preview

**Goal.** After slicing, look through the print layer by layer. `docs/slicer-ux-scope.md` section 8.

**Read:** that section. `client/lib/slicer/plate_view.dart`, `slicer_controller.dart` (`fetchFile`), `backend/app/slicer/gcode_check.py` for which commands appear (read it, do not copy it: the licences differ).

**Build:** a pure reader (G0 to G3, absolute and relative E, `G92`, layer marks, Orca's line-type comments) that runs off the main thread and copes with files of 100 MB by keeping what it draws within a limit. Layers drawn on the same plate, coloured by kind of line with a legend, one slider down the side, and up/down buttons. **Back to plate** at the top. Travel
moves off at first. The file is fetched once and used for Save too. A line it cannot read is skipped and counted, never fatal.

**Tests:** the bracket's own layer count, height and outline; arcs; a cut-off file; a printer with relative E; a file with no layer marks. Measure time and memory on a big file.

**Done when:** against a real backend the bracket shows 200 layers, and its supports are told apart from its walls.

**Say you could not verify:** speed on a phone. **Reviews:** `high`, then `medium`.

---

## Brief G3: AI profiles

**Goal.** Share a small bundle with an AI, or ask the one already set up in the app, and get back a checked set of changes. **Tuning first, then new printers.**

**Read:** `docs/slicer-scope.md` section 8, "The AI route". `client/lib/ai/ai_plan_bundle.dart`, `ai_plan_detection.dart`, `ai_provider.dart`, for the pattern to follow. G1's settings and custom printers.

**Build**

1. **Share with AI:** the zip of section 8, with every setting it may change from G1's own list. Nothing about the server, no key, no file path.
2. **Import profile:** one `slicer_profile.json`, read as untrusted: known settings only, G1's checks and the server's. Shows "changed from, to, why", slices it as a test, and saves only when the user agrees. The reason is shown as plain text.
3. **Direct,** when a provider is set up: the same request and the same checks. The user sees what is sent before it goes.
4. **A new printer:** the size and the highest temperatures are typed or confirmed by the user, whatever the AI says. No start or end code from an AI in this version: it comes from the base printer. Say so in the scope.

**Tests:** answers with prose round the file, unknown settings, values out of range, programs hidden in text, huge files, the wrong printer; a provider that fails half way.

**Done when:** a made-up answer tunes the bracket's profile, is shown, test-sliced against a real backend and saved, and a bad one is refused with a reason.

**Say you could not verify:** answers from a real AI. **Reviews:** `high`, then `medium`.

---

## Brief F1: the offline engine

**Goal.** Inside the app, with no server: a model and our settings in, checked G-code, time and grams out. **Not yours:** the screen (F2). **Everything here is marked "Not yet tested on a printer" until the owner has printed with it.**

**Read:** `docs/slicer-scope.md` sections 4, 5, 7, 9 and 10. `backend/app/slicer/gcode_check.py` for **what** is checked: the app's own check is written afresh from section 7, because no code goes from `backend/` to `client/`. `client/lib/slicer/slice_runner.dart` and `slicer_api.dart` for the shape to fit.

**Known, 23 Dec 2026:** the app has no web view of any kind. Kiri:Moto (`GridSpace/grid-apps`, MIT) is not on npm; the scope was tested with 4.7.0. It hung on supports until its worker threads were on, "tree supports" does nothing, and its stock Ender profile lays down 131% of the plastic.

**First, half a day at most: can it run?** Build the engine alone from one pinned commit, by a script in `tools/` that can be run again, and load it in a hidden web view from files inside the app (no network, no local server if it can be avoided). Compare the ways (a web view plugin for Android, iOS and Windows; anything else you find) by licence, size, upkeep and whether
worker threads work. **If no way works on Android and Windows, stop and tell the manager:** the scope's other offline choice is "Open in another slicer".

**Then build**

1. **The bundle** and its notices: every package inside it, with its licence, in `NOTICE` and on the About screen. Nothing AGPL or GPL may be in it; the script fails if there is. No fonts, printers or pictures it does not need.
2. **The view is a sealed box:** no network at all, no access to files, only messages in and out, its answers read as untrusted. It is closed after each job. A time limit, a memory limit where there is one, and Cancel that really stops it.
3. **Our own Ender-3 V2 Neo profile,** PLA and PETG, from the maker's published figures and our first print, not copied from Orca, Prusa, Cura or Kiri. Start: home, level, heat, as in section 9. Settings under our own names; those Kiri cannot do are reported as not available, never dropped without a word.
4. **Flow:** measure the plastic in a solid layer against the ideal at three layer heights and correct it to within 2%. Compare the bracket with Orca's: outline, weight, time.
5. **Our own check of the G-code** before anything is offered for saving, with section 7's rules, and tests as strict as the server's: too hot, never homes, outside the plate, heaters left on, cut off half way.

**Tests:** in headless Chromium in CI: the bracket with and without supports, 10 random solids, a mesh with holes, 300,000 triangles, cancel, the time limit. The web view itself: whatever CI can do on Windows, Linux and Android, and say what it could not.

**Done when:** the Linux or Windows app slices the bracket with the network off, the file passes our check, and its outline is within 0.1 mm of Orca's.

6. **From G1:** the app's ceilings and ranges are in `client/lib/slicer/my_profiles.dart`. Our own check must also cover chamber heaters, `M568`, `M303`, every speed and where the start code goes. A printer of the user's own carries only its base's id, so offline it is refused with a plain message unless its base is ours.
7. **G2 (layer preview) runs at the same time** and owns `plate_view.dart`, `slicer_controller.dart` and `slicer_screen.dart`: do not change them. Its G-code reader is for drawing, yours is for safety: keep them apart.

**Say you could not verify:** a phone, an iPhone, any print.

**Reviews:** `high` (safety, and untrusted code), then `medium`.

---

## Brief F2: the Slicer screen with no server

**Goal.** The same screen, saying **Offline slicer**, when no server is connected.

**Read:** `docs/slicer-scope.md` section 5, "Which one is used"; `docs/slicer-ux-scope.md` section 9; "Built by D2" for the arranger; F1's code and the code in `client/lib/slicer/`.

**Build**

1. **Which one:** the server's when connected, else offline, always said on the screen and in the credits line. Losing the server in the middle offers the offline one; it never switches by itself with a result on the screen.
2. **Printers and filaments offline:** ours only. If the chosen printer is only on the server, say so, never swap it for a similar one.
3. **The plate offline:** our own arranger (`FreeSpace.nearest()`, largest first), several parts joined as one model. No Best way up; say it needs a server.
4. **The slider:** the same ladders. Slice ahead only the stop chosen, unless the device is on mains power and quick.
5. **"Offline profile, not yet tested on a printer"** beside the result until the owner says otherwise, and the first-print reminder to watch it.
6. The home tile: "Offline slicer" instead of "Needs a server".
7. **The layer preview** (G2) for an offline file: it has to reach `SlicerController._printFile`. F1's file has Orca's line types, so nothing to add to `_kinds`, but every wall is "Outer wall": do not let the legend claim more.
8. **Read "Built by F1" and "Built by G3"** under the facts. From F1: check the user's settings against `kNotOffline` before slicing and ask whether to reset them, check that parts do not overlap, show the notes, one run at a time, no other web view in the app.
9. **Ask an AI stays hidden offline** in this version, unless its `trySettings()` comes along with little work; then an answer may name only settings the offline engine has. Say which in the scope.

**Tests:** connect and lose the server at each moment; a saved plate made with a server, opened without one; settings the offline engine does not have; the credits line names the engine that made **this** file.

**Done when:** with the server off, a file goes from the tile to a saved, checked `.gcode` on the Linux or Windows build, and with it on nothing has changed.

**Reviews:** `high`, then `medium`.

---

## Brief R1: One server, reviewed as a whole

**Goal.** Sessions E, H1, H2, H3 and H4 each reviewed only their own change. Find what is wrong **between** them, fix it, and say what the scope promised and what is there. `docs/how-we-build.md` section 7.

**Read:** `docs/one-server-scope.md`; the briefs E and H1 to H4 and "How an app finds the extras" above; the PRs' own texts (DIDSA-CAD #498, #502, #505; DIDSA-VR #134, #135).

**Do**

1. **`/code-review high`** on each repo as one change, this plan's files only: DIDSA-CAD from `e9ddca3` to `main` (`front-door/`, `docker-compose.example.yml`, `.env.example`, `backend/app/main.py`, `project-store/`, `session-hub/`, `browser-relay/`, and in `client/lib/`: `config.dart`, `server_extras.dart`, `home/`, `storage/`, `vr_pairing/`); DIDSA-VR from `9635753` to `main`.
   Look hardest at: the same rule written in Dart and in GDScript (where an extra is, which key goes where, is it the same store); what a pairing code made by one app does in the other, before and after a move; `/health` of the store, the hub and the backend as each app reads it.
2. **Already known, to fix in DIDSA CAD:** when another `store_id` answers at the address in use, stop sending and keep nothing from it, say why, and go on when the user confirms or the right store is back. DIDSA VR does this (`scripts/cloud/cloud_project.gd` `_ask_which`, `scripts/landing/store_settings.gd`): asked at the start of a sync, right before the queue is sent, right before a commit, and before a
   download is kept; no answer means wait; no `store_id` means as before. The same test as there: one project, file name and version number in both stores.
3. **Both apps on one real stack:** a CAD app and a headset on port 8200 with unsent changes each; one moves, then the other, in both orders; then the headset pairs again with the code the app makes. Nothing lost, nothing sent twice.
4. **Line by line against the scope and the owner's decisions** (OS-2, OS-3, stages 1 to 4): built, built differently (then the scope says so), or missing. Each "Done when". Write it under "Whole-plan review" as "One server", with what was never tested or only on a computer.
5. Fix the important findings, one PR for each repo you change. Then `/code-review medium` on each.

**Not yours:** the folder of local copies on the headset (a known limit, older than this plan: roadmap), anything in `client/lib/slicer/` or `part_screen.dart` (D3 is working there).

---

## Brief R2: the slicer so far, reviewed as a whole

**Goal.** Sessions A, B1, B2, C1, C2, D1, D2 and D3 each reviewed only their own change. Find what is wrong between them, before G1 builds on it. `docs/how-we-build.md` section 7.

**Read:** `docs/slicer-scope.md`, `docs/slicer-ux-scope.md`, the Facts above, and the PRs' own texts.

**Do**

1. **The owner's change to the warping warning** (UX-8). No printer of theirs has a box round it, and printing ABS and the like without one must be allowed. So `warping()` in `client/lib/slicer/print_warnings.dart` is never red: a small part gives **yellow,** a large one **orange,** on every printer. The text recommends an enclosed printer, says small parts usually suffer less, and says what
   helps without one (bed grip, no moving air). Judge the size by the longest side of the footprint of the largest part; the limit is our guess, in `WarningLimits`, marked as one. `openPrinters` goes. Bed grip off with such a plastic: offer to turn it on.
2. **`/code-review high`** on the slicer as one change, from `e9ddca3` to `main`: `backend/app/slicer/`, `client/lib/slicer/`, and only this plan's lines in `part_screen.dart`, `home/` and the rest. Look hardest at: undo across plates, copies, Update and settings; a result shown for something that has since changed; what is saved and opened again; many parts on a slow server; the
   G-code check, for anything it lets through.
3. **The whole way through on a real backend with Orca:** a design, Send to slicer, two parts, copies, the time slider, slice, Save, save the plate, close, open it, change the design, Update, slice again. On the Linux build, with pictures at phone and PC size.
4. **Line by line against both scopes and the owner's decisions** (S-, UX-): built, built differently (then the scope says so), or missing. Write it under "Whole-plan review" as "The slicer, A to D3", with what was never tested or only on a computer.
5. Fix the important findings in one PR, then `/code-review medium` on it.

**Not yours:** new features (G1 to G3, F1, F2), and the server's start and storage (R1).

---

## Brief R3: the whole plan, reviewed

**Goal.** Everything is merged. Find what is wrong **between** the sessions, fix what matters, and leave the documents true. `docs/how-we-build.md` section 7. R1 (One server) and R2 (the slicer, A to D3) looked at their halves: do not do those again, only what later sessions did to them.

**Read:** `docs/slicer-scope.md`, `docs/slicer-ux-scope.md`, "Whole-plan review" below, "Built by" G1, G2, G3, F1 and F2 above, the texts of PRs #522, #525, #526, #529 and #531. `docs/one-server-scope.md` only under OS-6 and its "Done when".

**A. The code as one change**

1. **`/code-review high`** in DIDSA-CAD from R2's merge (#519) to `main`, on this plan's files: `backend/app/slicer/`, `client/lib/slicer/`, `client/offline_engine/`, `client/assets/offline_engine/page.html`, the runners, `tools/offline_engine/`, the workflows. In DIDSA-VR: only check that nothing merged since #136 touches this plan, and that the store and front door it calls are as it expects.
2. **Look hardest at**
   - The same rule in two places: limits and ranges in `backend/app/slicer/limits.py` and `my_profiles.dart`; first-layer and fan rules in `settings.py`, `more_settings.py` and `tunedNumbers` (`ai_review_screen.dart`); the two G-code checks, for a danger that one refuses and the other lets through.
   - The change between server and offline (`_switchTo`, `lookForServer`, `lostWith`) together with undo, saved plates, Update, slicing ahead, an own printer, the layer preview, and an AI tuning on its way (`useTrial()`).
   - A result, a warning, grams or credits shown for something that has since changed, or that the other slicer made.
3. **What no review has read:** F1 after `c3ccb3c` (the page's own lock, the WebRTC switch on Windows), G3's two switches in `ai_ask_screen.dart`, F2 from `52ef835` on.

**B. Known points: fix, or say why not**

1. **A change of theme or wallpaper colours on a phone probably starts the app anew and loses unsaved work.** Android calls it "assets paths" (`80000000`), and `configChanges` in the manifest does not name it. Make it happen on an emulator in CI, then fix it in the smallest way, and say what the fix does on older Androids. If it cannot be fixed, say what is lost and put it to the owner. This is the whole app's, so touch nothing else there.
2. **If Android ends the web view's process while slicing** (little memory), the whole app probably closes: F2 reports that `webview_flutter_android` does not handle `onRenderProcessGone`. Check it, and if so handle it so that the slice fails with a message.
3. The sealed-page test picks another port when its number cannot be had for datagrams. **It must not become easier to pass.**
4. Slicer tests that wait a number of steps instead of by the clock (about ten).
5. `DIDSA_PORT`, and the guide on memory limits for a Raspberry Pi (`one-server-scope.md`, under OS-6). The owner's own override file, which puts the front door on port 8001 of its home address, must go on working unchanged.
6. Can the live slicer test run in CI, or at least a comparison of the server's and the app's tables of settings and limits? If it is cheap, do it.

**C. Against the scopes, line by line.** Every decision (S-, UX-) and every "Done when": built, built differently (then the scope says so), or missing. Under "Whole-plan review", as "The rest of the plan", with what was never tested, or only on a computer.

**D. The close**

1. One PR for each repo that changes, its important findings fixed, then `/code-review medium` on the fixes.
2. `docs/roadmap.md` says what is there now ("Slicer" and "One server" still say that nothing, or half, is built), and names what is left for later.
3. **The owner's list of checks,** a new section "For the owner to check" in this file: short, plain, in the order that finds the most first, each with what to do and what should happen. Building and installing the APK (each CI build is probably signed with a new key, so it may not install over the old app, and removing that deletes what is only on the phone:
   say how to be safe) and the headset's update; the first slice on the Pi and its time; a print from the server's slicer, then from the offline one; the phone (touch, speed, layer preview, offline slicing time); the headset through the one address, its browser too; Windows; Ask an AI with a real one. The owner is not a programmer.

**Not yours:** new features. The questions for the owner stay as they are, unless a finding answers one.

**Say you could not verify:** a phone, a headset, the Pi, any print, a real AI.

---

## Brief S1: STEP, IGES and .didsa files on the plate

**Asked for by the owner, 24 Dec 2026,** after the first try on their phone: Add part refuses the CAD app's own files. One session, server and app.

**Goal.** **Add part** opens STEP, IGES and `.didsa` files when a server is connected, meshed as finely as Send to slicer does.

**Read:** `docs/slicer-ux-scope.md` section 3. `backend/app/document/slicer_models.py` and `solid_mesher.py` (the fine mesher: 0.01 to 0.03 mm, in a process of its own). `convert_to_mesh`, `resolve_import` and the native import in `backend/app/document/router.py` (search, never read it whole). `client/lib/slicer/slicer_part.dart` (`kSlicerFileTypes`), `openFile` in `slicer_controller.dart`,
`send_from_design.dart`, `client/lib/mesh_viewer/send_mesh.dart` and `brep_convert.dart`.

**Build**

1. **STEP and IGES.** The server reads the file, finds its solids and answers with one slicer model for each, with a name and size, as `slicer-models` does. Reuse the fine mesher. Nothing is kept but the usual hour of a slicer model, and no document or session is touched. Units come from the file: never ask for them.
2. **`.didsa`.** The same, from the solids of the file. **It must not disturb a design that is open in 3D modelling,** here or on another device, nor be written to any project: if it needs a document session, one of its own that is always closed again. A file whose assembly needs other files that are not there says which.
3. **Choosing.** One solid goes straight on the plate. Several: a list with names and sizes, hidden ones not ticked (UX-9), and "all as they stand" for an assembly, which keeps them where they are to each other if that is little work; say in the scope if not. Placing, copies, undo and saved plates as for any part. A saved plate keeps the mesh, so it opens without a server.
4. **Mesh tools:** Send to slicer for a STEP or IGES file uses the fine way too. Today it sends the viewer's mesh, up to 0.5 mm off. The up axis and mirror chosen there still count.
5. **Words.** With no server, or offline: "STEP, IGES and DIDSA files need a DIDSA server", before anything is read. An older server, without the feature in `/health`: say that the server needs an update. A file with only surfaces: "has no solid to print", never an empty plate. The list of what can be opened is right in every message and in the scope.
6. **No Update** for these: they are files, not the open design. Say in the list that Send to slicer in 3D modelling keeps that link.

**Take care**

- **The file is not to be trusted,** and the owner's server is a Raspberry Pi: a limit on size and triangles, a time limit, one at a time, in a process that can be ended, cancel from the app, and other work on the server goes on meanwhile. A crash in the reader must not end the server.
- Android's file dialog greys out files when given a list of extensions: pick any, then check, as elsewhere in the app.
- Add the request to "Agreed between sessions: the slicer API", in the same PR.
- The offline slicer slices what such a file gave once it is on the plate. It must not lose the part when the app changes over.

**Tests:** a STEP and an IGES box and one with several solids, inches and metres; a cylinder within the tolerance; surfaces only; broken, cut off and huge files; a `.didsa` part and assembly, with a hidden body and with a missing file; a design open at the same time stays as it was; cancel; an old server; no server. The live slicer test in CI gets one STEP and one `.didsa` file, sliced by the real Orca.

**Done when:** in the Linux app against a real server, a STEP file and a `.didsa` file go from Add part to a checked `.gcode`, and a cylinder from STEP is within 0.03 mm of true by both ways in (Add part and Mesh tools).

**Not yours:** 3MF, JT, DXF, new export formats, `part_screen.dart`.

**Say you could not verify:** a phone, the Pi and its speed, any print. **Reviews:** `high`, then `medium`.

---

## Brief S2: print an assembly as one object

**Decided by the owner, 24 Dec 2026:** "Yes, assemblies should have print as one object option." One session, mostly the app.

**Goal.** Several solids can go on the plate as **one object**, exactly as they stand to each other, heights included, both from **Add part** (S1's files) and from **Send to slicer** in 3D modelling.

**Read:** `docs/slicer-ux-scope.md` sections 3 and 10, "Added by D3" and "Added by S1" in this file, `file_solids_dialog.dart`, `send_from_design.dart`, `_addNew`, `addFromDesign`, `_openOnServer` and the Update functions in `slicer_controller.dart`, `design_link.dart`, `slicer_part.dart`, `saved_prints.dart`, all in `client/lib/slicer/`.

**Build**

1. **One choice of three** in both dialogs, in place of the Keep together switch, shown when two or more solids are ticked: **Separate parts** (as now, the default), **Side by side** (today's Keep together) and **One object** ("Printed in one piece, as it is put together. Parts that touch will be joined."). Work out the best words; they must make plain that moving parts will not move.
2. **One object is one part** on the plate, with the assembly's name: one mesh of all the solids, each where the assembly puts it. It moves, turns, lies flat, is resized, copied, saved and undone as any part, and slices with a server and offline.
3. **How the slicers take it, tried before it is built.** With the real Orca and with Kiri:Moto: solids that are apart, share a face, share only an edge, overlap, and lie one inside another (a pin in a hole with 0 and with 0.2 mm of room; a ball in a socket). Joined parts must come out as one piece with no wall missing, no gap left hollow by mistake and no plastic counted twice; room between parts must stay. If plain meshes put together do not do it, join the solids in the CAD engine on the server, and say what that costs in time. Write what you found in the scope.
4. **Update** for one object from Send to slicer: a newer version of any of its solids, or one that has moved in the assembly, shows "Newer version", and Update swaps the whole object where it stands. One that is gone from the design is said, not dropped without a word. Files from Add part have no Update, as in S1.
5. **Warnings.** Bits that float in the air or are held by nothing are likely now: the print warnings and supports must count for them as for any part. Too much detail for one model is refused in words.
6. **Saved prints:** old ones open as before. One with one object must not be damaged by an app that does not know it, as far as the format allows; say what happens.

**Tests:** the shapes of point 3, by volume of plastic and by layers, one with each slicer in the live tests in CI; both ways in; hidden solids; a part placed several times, mirrored and turned; Update after a change, a move and a removal; undo, copies, saving and opening; an old saved print.

**Done when:** in the Linux app against a real server, an assembly of at least three parts, some touching, goes both from a `.didsa` file and from Send to slicer to checked `.gcode` as one object with its true height, and the offline slicer slices the same object.

**Not yours:** settings or a filament for each solid of an object, cutting an object apart again, 3MF, DIDSA VR.

**Say you could not verify:** a phone, the Pi and its speed, any print. **Reviews:** `high`, then `medium`.

---

## Brief S3: gaps to close, set by the user

**Asked for by the owner, 24 Dec 2026:** "Can we make the gap closed variable by user? It will give option of fusing or not." One small session, server and app.

**Goal.** A setting, **Close gaps up to** (mm): gaps between walls narrower than this are filled when slicing, wider ones stay. 0 leaves every gap that is in the design; a larger number fuses parts that are a little apart.

**Read:** `docs/slicer-ux-scope.md` section 10 (what S2 found), "Added by S2" in this file, `backend/app/slicer/more_settings.py`, `client/lib/slicer/setting_table.dart` (group size, beside Hole size), `client/lib/slicer/place_as.dart`, `client/lib/slicer/offline/offline_settings.dart` and `offline_profiles.dart`.

**Build**

1. **Try first, with the real Orca:** its `slice_closing_radius` (not yet in this repo; usually 0.049, on each side, so gaps up to about 0.1 mm). Measure in the G-code which gaps between two boxes, and round a pin in a hole, are closed at 0, the usual value and larger ones: 0.05, 0.1, 0.2, 0.3 and 0.5 mm. Find out whether 0 is taken, how far up it is sound, whether anything else in Orca still joins two bodies at 0, and what a large value does to narrow slots, engraved letters and small holes.
2. **The setting,** by the size of the whole gap, not Orca's radius, in the settings table on both sides, with the profile's own value as the usual one. A range that point 1 shows to be sound. It is in All settings, in "Ask an AI"'s list, in saved prints and in the user's own profiles, as every setting is.
3. **Words.** Plain help: that it is for the whole plate; that it also fills narrow slots and letters; that it works sideways, not between layers (a gap above another part depends on the layer height); and that 0 does not promise that parts move, since plastic spreads: about 0.3 mm of room is usual, more for some printers. Never claim that a hinge will work.
4. **From One object:** a line that points to the setting, where the choice is made or on the part, whichever is simpler.
5. **Offline slicer:** it closes no gaps. If it can be done soundly there with what the engine has, do it; if not, the setting is not offered offline and the app says so, as for other settings only the server has. A print changed over must not lose the value.
6. An older server does not offer it, and nothing fails.

**Tests:** the table above as tests with the real Orca (two sizes at least, closed and open); the setting's way through table, API, saved prints and AI list; an older server; the offline slicer.

**Done when:** one object made of two boxes 0.2 mm apart comes out of the real Orca as two pieces with the setting at 0 and as one with it at 0.3, set from the app.

**Not yours:** a warning for narrow gaps, the joining on the server (it stays at 0.002 mm), a setting for each part.

**Say you could not verify:** a phone, the Pi, any print, any hinge. **Reviews:** `high`, then `medium` if anything important was fixed.

---

## Not yet briefed

The manager writes these when what they wait for is known.

| Session | Work | Waiting for |
|---|---|---|
| **T** | Orca on the phone server (Termux), as an optional download | A merged, then a try on the owner's phone: does Android stop it, memory beside the CAD backend, speed. It needs glibc 2.38, so Debian 13; an older Debian in Termux may need redoing. Its packages on Debian are not tried. |
| **Later** | OctoPrint and Klipper, Bambu Lab, VR, 3MF, "How did it go?", a countdown for a running print, settings for each part, managing the server from the app (put off, `one-server-scope` section 10) | The owner asking for them |

## Hand-over

**Written 23 Dec 2026, 23:00 UTC, by the first manager for the second.** The first one had grown long; nothing was wrong.

**A new manager reads:** this section, the Progress table, "Whole-plan review" below, `how-we-build.md` sections 5 to 8, and briefs F1, F2 and G3. The rest of this file and the scopes only when something needs them.

**The owner's instruction, 23 Dec 2026, still in force:** the manager runs the rest without them. Workers **merge their own PR** once both reviews are done, the fixes are in and CI is green on the latest commit. The manager starts the following sessions, carries on after a usage limit resets, and reviews the whole implementation at the end.
What needs the owner goes in the list below and stops nothing else. The manager opens and merges documents-only PRs of its own.

**In flight**

| Session | State |
|---|---|
| **F1** #526 and **G3** #529 | Merged 23 Dec 2026 and checked by the manager |
| **F2** #531 | Merged 24 Dec 2026 and checked by the manager |
| **R3** #533 | Merged 24 Dec 2026 and checked by the manager |

**Next, in this order**

**The plan is closed, 24 Dec 2026.** The hourly check is deleted. Since then the owner has begun to test, and **S1**, STEP, IGES and `.didsa` files, came from that (its brief is above; merged as #537), and so did **S2**, an assembly as one object (merged as #542), and **S3**, gaps to close (merged as #547). What is left is the owner's: "For the owner to check" and the questions below. Whoever takes up what they report starts there, and with "Left for later" in `roadmap.md`.

**Left by earlier reviews, small:** shading overhangs, turning the view when a warning is tapped and recent files under Add part are not built; a full queue is shown as a refusal when Slice is tapped; no Update after reopening for a single file on a phone, or for a part sent before the design's first save; two desktop windows on one server project can overwrite each other's
unsent record; the headset's folder of local copies (roadmap); ports 8100, 8200 and 8300 stay open until the owner's devices have moved (OS-3).

**The owner's own server** (Raspberry Pi) moved to the tracked compose file on 23 Dec 2026, with storage, the VR browser and the slicer on and live sessions off, on another port than 8000 through an override file (still fine; `DIDSA_PORT` now does the same). `/health` is right. **Not yet reported:** the apps against it, the first slice on a Pi and its time, the storage's move to the one address. It ran `2d8e75f`, from before G1, when last seen.

**The owner still has to do, no hurry:** delete the branch `claude/slicer-f1-size` (sessions may not; never merge it, it takes out the CI workflows). Update the headset before or together with the phone app. Then the checks nobody else can do: "For the owner to check" below.

**Learned the hard way**

- Workers stop at "waiting for CI", and at the five-hour usage limit: after a reset, look at each and send a short message to go on. Read the red jobs first, so that the message says what is wrong.
- A documents merge while a worker is about to merge costs it another CI run: hold it back.
- After merging `main` into a documents branch, look for conflict markers before committing. #523 took some to `main`.
- Say who a message is for: a worker's review once reported to the manager instead of to the worker.
- Never read what a worker says as done: check the PR, its last commit and CI.

**Questions for the owner** (each has a working answer, so nobody waits):

| Question | What we do meanwhile |
|---|---|
| Are the warnings' limits fair (C1)? Most are our guesses: `WarningLimits`, at the top of `client/lib/slicer/print_warnings.dart`. Speed warns from 1.3 times the profile's, and is red from 2.5 times. | One table, marked provisional |
| Are the slider's steps right (C2)? Three slower, the printer's own in the middle, four faster; never more than twice its own speed. Only prints can tell: `_ladders` in `client/lib/slicer/time_ladder.dart`. | Keep them |
| Do 15 degree steps, and the pull towards the middle (up to 3 mm), feel right in the hand (B2)? Needs your phone. | Keep them |
| Is 300 °C for the nozzle and 120 °C for the plate the right ceiling for a printer of your own (G1)? Nobody can go above it, whatever they type. A higher one lets very hot plastics be printed on a printer made for them. | Keep it: `HARDEST_...` in `backend/app/slicer/limits.py`, and `client/lib/slicer/my_profiles.dart` |
| Above 260 °C the form for a printer warns about nozzles with a plastic liner, but does not stop it (G1). Enough? | A warning, and the user confirms |
| Is there a printer of your own you would like to try it with (G1)? Only a made-up one was sliced, and nothing was printed. | Marked "Not tested by us" |
| Would you print the bracket from the offline slicer (F1)? Its settings are our own: PLA at 210 °C and 60, PETG at 235 and 75, 60 mm/s, outside walls 30. Until then everything it makes says "not yet tested on a printer". The owner is on holiday (said 23 Dec 2026) and will test later. | The label stays |
| Is the layer preview smooth on your phone, with a big print (G2)? Only a PC was measured. | Keep the limits: `kMostLinesShown` and `kMostLinesBelow` in `client/lib/slicer/layer_view.dart` |
| Which AI answers best (G3)? No real one was asked, because there was no key here. Try **Ask an AI** once with yours: does it answer in the shape asked for, and are its settings sensible? | The app refuses whatever is not in that shape, and says why |
| Is **Keep together** enough for an assembly file (S1)? It keeps parts side by side as they are in the file, but stands each on the plate. Printing an assembly in one piece, with its heights, would need parts that may touch each other. | **Owner, 24 Dec 2026:** no, there should be an option to print it as one object. Brief S2 |
| Are the limits for STEP, IGES and `.didsa` files fair (S1)? 100 MB, 200 solids, 200 MB of triangles, 5 minutes, half of the server's memory. Nobody has timed a big file on a Pi. | Keep them: `backend/app/slicer/files.py`, and `SLICER_FILE_LIMIT_S` |
| Do the words for **One object** make it plain enough that moving parts will not move (S2)? "Printed in one piece, as it is put together. Parts that touch will be joined: hinges, wheels and other moving parts will not move." | Keep them: `client/lib/slicer/place_as.dart` |
| Would you want a hinge printed in place to work (S2)? Parts more than 0.002 mm apart are kept apart, but Orca closes gaps below about 0.1 mm, and a printer usually needs 0.3 mm or more. | **Owner, 24 Dec 2026:** let the user set how wide a gap is closed, to fuse or not. Brief S3 |
| Do the words for **Close gaps up to** (S3) make it plain that 0 does not promise moving parts? "An open gap is no promise that parts will move, because plastic spreads: about 0.3 mm all round is usual, and some printers need more." | Keep them: `client/lib/slicer/setting_table.dart` |
| Should the usual value stay the printer's own, about 0.1 mm (S3)? Then a pin with less than that all round is fused unless you set it to 0. | Keep the profile's value, as for every setting |
| Up to 1 mm can be set (S3). Orca takes more, but then it fills slots and holes people mean to have. Enough? | 1 mm: `closed_gap_mm` in `backend/app/slicer/more_settings.py` |
| T: may we try Orca on your phone? It needs you and the phone. | Not started |
| **Yes, said the owner, 24 Dec 2026:** one lasting key for every phone app built on GitHub (R3). It is prepared: `docs/app-signing.md`. You make the key and give it to GitHub. | Builds are signed as before until then |

**Accepted by the owner, 23 Dec 2026, "pending further test feedback"** (as built; do not ask again, change them if testing says so): copies that do not fit go on more plates, 200 parts at most; sending to a plate with parts offers this plate, a new plate or a new print; the Slicer opens with the last plate; the order of the home
tiles; prices in £; the headset code still carries the old server's storage address and key after a change of server, with the warning; a session hub address the headset found stays until **Remove hub**; the Ender's limits of 260 °C and 100 °C, from a seller's sheet.


### First print: `BRACKET1.gcode`, 22 Dec 2026, stock Ender-3 V2 Neo, PLA

**It finished,** and the part is sound and the right size. From the owner's report, photos and calipers, 22 and 23 Dec 2026.

| Seen | What we take from it |
|---|---|
| The first try froze at 41 min. A new SD card got past that point. | Suspected faulty card, not proved. The file had no pause or bad commands. |
| Second try: at 1 h 03, within about two minutes of Orca's estimate | See the total, next line. |
| Total on the printer's clock: **2 h 29**. Orca said 2 h 40 | 11 minutes (7%) early. Good enough for a finish time, shown as "about". One print, so do not correct for it yet. |
| The base looked clean, with no lifting visible in the final photos | Bed grip (brim) was not needed for this part. |
| Outside sizes, measured / designed, in mm: 60.02 / 60, 40.07 / 40, height 40.08 / 40, lip 24.00 / 24, base thickness 6.00 / 6 | All within 0.1 mm. No size correction needed. |
| One screw hole: 4.99 / 5.2 | About 0.2 mm small. Usual for printed holes, and calipers read small holes low. Worth a hole setting or a warning later (session G); one hole is not enough to set a number. |
| Supports came off easily; the owner says the part looks good | Orca's support gap for this profile is right. Leave it alone. |
| Some variation between layers on the back wall. Heights read from a photo, give or take 1 mm: the clearest lines are at about 6, 12, 15, 26 and 36 mm | Most sit where the shape changes: top of the base (6), bottom and top of the hole (15, 25), underside of the lip (35). The one at 12 is where the nozzle was turned down by hand. Fainter ones at about 19, 21 and 28 have no such reason; damp filament is one candidate. A cosmetic effect, not a fault in the file. |
| Small scars on the outside of the back wall, below the hole | Probably from the support that stood there to hold up the roof of the 10 mm hole. A hole that small usually prints without one, so session C should look at leaving supports out of small sideways holes. |
| One support stood on the base, at the edge of a screw hole | Supports may land on the part and mark it. Orca can keep them to the plate only; consider it for C or All settings (G). |
| Bad stringing between the wall and the supports | **Do not judge stringing or surface finish from this print:** the filament is old and damp. The file does pull the filament back on every long move across that gap. |
| Nozzle lowered by hand from 220 to 210 °C at a height of about 12 mm | In the photos the heavy strings stop a little above there and only fine hairs carry on. Suggests cooler is better, but the gap also changes shape with height and the filament is damp. Do not change the default on this print alone. |
| One support lumpy near the bottom | Damp filament or the profile's 150 mm/s support speed: not known which. |
| The printer's own "Remain" said 3 h 14 when about 1 h 35 was expected | The app shows its own finish time (added to B1). |

**So:** A keeps the profile's defaults. Temperature and support speed wait for a print with dry filament.

## For the owner to check

In the order that finds the most first. Stop at anything that looks wrong and say what you saw: a photo or a screenshot helps. **Nothing here has been tried on your devices.**

**Before you start: a copy.** On the Pi, copy the storage folder somewhere else, as `docs/backend-setup.md` shows under "Upgrading to native format 2", step 1.

**1. Update the Pi.** In the `DIDSA-CAD` folder: `git pull`, then `docker compose up -d --build`. Your own override file stays as it is.
*Should happen:* it takes some minutes, then every part says Started. If it stops, `docker compose logs` says what to put right. Your address and port stay the same.

**2. Update the headset, before the phone or on the same day.** Build and install DIDSA VR the way you did last time (`docs/android-build.md` there), over the old app.
*Should happen:* your servers are still listed. An old headset app with a new phone app can choose the wrong storage address.

**3. Get the phone app.** On GitHub: **Actions**, "Client - build and test", **Run workflow**, on `main`, as you did on 10 December. When it is green (10 to 45 minutes) the file is under **Releases**, "Client debug build - main". Open it on the phone.

- **If Android installs it over the old app,** everything stays. Go on to 4.
- **If it says "App not installed"** or that it conflicts with another package, nothing is lost: the old app is untouched. Each build made on GitHub is probably signed with a new key, and Android then refuses to update. **Do not remove the old app yet.** Removing it deletes everything that is only inside it:
  - **Unsent changes** to projects on the server. Open **Storage** with the server on, and open each server project you changed and press **Sync now**: a clash is shown there, and has to be settled first.
  - **Server address and keys,** the AI key, and the settings. Write them down, or have them at hand.
  - **Recent prints, My printers and My filaments** in the slicer, if you already had a version with them. Share a printer or filament to a file first.
  - **Materials, gear presets and appearances** you added or changed: write them down. There is no way to save these to a file.
  - Projects in a folder **you chose** on the phone are not deleted. Copy that folder to a computer all the same.

  Then remove the old app, and install the new one.
- **To never meet this again,** set up one lasting key first, about 15 minutes: `docs/app-signing.md`. Do that **before** you build the app in this step, so that the old one has to go only once.

**4. Connect the phone.** **Server:** your address with its port, and your key. **Storage:** if it offers **Use the server's address**, press it.
*Should happen:* Server, Storage and **Slicer** are lit, and the Slicer tile says "Full slicer". Your projects are there, and one opens and saves.

**5. The first slice on the Pi.** Slicer, your Ender, PLA, the bracket. Note how long the slice takes.
*Should happen:* about 1 h 38 without supports, and a warning that they are needed. Slicing took 1 s on a PC; the Pi may need several. Tell us the time, and whether the app stays quick meanwhile.

**6. Print that file.** Supports on, dry filament, stay for the first few layers.
*Should happen:* as good as `BRACKET1.gcode`, in about 2 h 30. Then, when you like, one at a **fast** stop of the slider and one at a **red** one: were the times and warnings fair?

**7. The phone in your hand.** Move, turn and copy parts; Undo; **See layers**; a big model. Change the wallpaper or dark mode with something unsaved on the plate.
*Should happen:* dragging follows your finger, buttons are big enough, nothing jumps, and the unsaved work is still there after the wallpaper.

**8. The phone without a server.** Flight mode on, open the Slicer, slice the bracket. Note the time.
*Should happen:* it says "Offline slicer", and "not yet tested on a printer". Save works. If it takes minutes, the phone gets hot or the app closes, tell us which phone.

**9. Print the offline file.** Same part, same filament. **Stay with this one:** it is our own profile, and nobody has printed it.
*Should happen:* it levels, heats, draws one line at the front, and prints much like the other. Switch the printer off at once if the nozzle digs into the plate or goes outside it. Then we can remove "not yet tested".

**10. The headset through the one address.** On the phone, **Connect a VR headset**; on the headset, scan the code. Open a project, join a live session if you have them on, open the **Browser**.
*Should happen:* all of it works with that one code. The browser through the new address is the least tried.

**11. Send to slicer.** In 3D modelling, a part of yours, **Send to slicer...**. Then change the design, and go back to the plate.
*Should happen:* the part says "Newer version", and **Update** keeps it where it was.

**11a. One object.** The same with an assembly of a few parts: tick them, choose **One object**, slice. Then move one of them in the design, and go back to the plate.
*Should happen:* one part as tall as the assembly, with a warning if something in it hangs in the air; "Newer version" after the move, and **Update** swaps it. Tell us how long the Pi takes to join them.

**11b. Close gaps up to,** in All settings, with a server: two parts about 0.2 mm apart, sent as **One object**. Slice with it at 0, then at 0.3.
*Should happen:* at 0 the layers show two parts with a gap, at 0.3 one. Whether an open gap still moves once printed, only a print can tell.

**12. Ask an AI,** with your own AI: in the slicer, **Ask an AI**, "strong, looks don't matter".
*Should happen:* you see everything before it goes. The answer is a list, "from, to, why", tried in a slice before you accept it. If the app refuses the answer, send us what it said.

**13. Windows,** if you use it: open a file, slice with and without the server, save. Building it: `client/README.md`.
*Should happen:* as on the phone. Without WebView2 (some Windows 10) the offline slicer says so, and the server's works.

## Whole-plan review

### One server (R1, 23 Dec 2026)

Sessions E and H1 to H4 as one change, in both repos, with the real stack run on a cloud PC. The known gap and nine important findings were fixed; the PRs list them and what was left.

**Against `docs/one-server-scope.md`:**

| Promised | What is there |
|---|---|
| **OS-1** one key by default, separate ones possible | Built. Found and fixed: with `PROJECT_STORE_URL` set, a new app got an address its one key does not open. |
| **OS-2** no extra on by default, on any server | Built. |
| **OS-3** the old ports stay open until the owner's devices have moved | Built, and still open. To do when they have: take 8100, 8200 and 8300 out of the example. |
| **OS-6** all or nothing at the start, with help | Built here. A `.env` from before the switches now stops the start and asks about each extra. |
| Section 4: one address, `/health` `services`, WebSockets, off or down affects only itself | Built. Differently: an extra that is off answers 404 at port 8000. Fixed: both apps took the front door's 502 and 404 for the store's own answer. |
| Section 4: "the services themselves do not change" | Built differently: the hub counts wrong codes by the forwarded address, and the store's `/health` gained `store_id` and `instance`. |
| Section 5: nothing moves by itself; moving is a button that checks for the same store | Built, in both apps. Differently: only the address changes and nothing is copied (the manager's change of 23 Dec). |
| Section 5: another store at the address in use | DIDSA VR had it; DIDSA CAD has it now. |

**"Done when":**

| Stage | Met? |
|---|---|
| **1** the server starts from a copy of `.env.example`, and today's apps work unchanged | Yes in CI, on PC and ARM machines, a server with four keys updated in place included. **Not on the owner's server.** |
| **2** a fresh DIDSA CAD reaches storage with one address and key | Yes, the app's own code against the real stack. |
| **3** a headset paired once can open projects, join sessions and browse | Projects and sessions: yes, against the real stack. **Browsing: not tried through the front door from the headset app,** only the relay by itself in CI. |
| **4** a project with local copies moves and keeps its history | Yes. Both apps on one stack, unsent changes in each and one file changed in both, in both orders, then paired again with DIDSA CAD's code: nothing lost, nothing sent twice (`client/test/live/both_apps_live_test.dart`, by hand). |

**Never tested:** a real headset or phone; the owner's Pi and its speed; a tunnel and HTTPS; Docker Desktop on Windows; a long live session with voice; the headset's browser through the front door; an app killed between two writes.
**Known limits:** a store swapped in the instant between the check and the next request is not noticed. A restored copy of the same store at the same address has the same ID. A headset not updated with DIDSA-VR's half of R1 still prefers
`PROJECT_STORE_URL` over the front door.

### The slicer, A to D3 (session R2, 23 Dec 2026)

**How it was looked at:** `/code-review high` on the slicer as one change (`e9ddca3` to `main`; its second look did not finish, so the first pass's findings), a line by line reading against both scopes, and the whole route in the
real Linux app with a real backend and Orca, at PC and phone size: `docs/slicer-ux/built/whole-way-through.png`.

**Found and fixed:**

| What went wrong | Found by |
|---|---|
| Orca crashed on a filament with an empty setting in its profile, whatever the part. "Overture ABS Basic" has one and is offered for all 989 printers; 16 more have an empty colour | The real route |
| Orca failing or hanging on Arrange left nothing for our own packer to answer in | Review |
| The G-code check followed only one nozzle when the heaters are turned off, and could pass a file that calls a macro late | Review |
| A change made while another print was being read was lost | Review |
| A print could be deleted while it was being opened | Review |
| New print, or opening another one, threw the last change away without a word when its save was still under way and then failed | A test that failed now and then in CI |
| Parts sent to the slicer could land on another plate if the plate shown was changed or removed meanwhile, and were not taken at all after the app had been offline | Review |
| A saved print was replaced with another printer's setup after any error, not just when the server lacks the printer | Review |
| Shrink to fit, and a saved size, could go under the smallest size allowed | Review |
| That another printer was chosen, or that parts were left out, vanished as soon as a part was added: Send to slicer does that at once. Now `setupNotice` and `partsNotice` | Reviews of the fixes (`/code-review`, three times) |
| The size box said "of the original" for a part from a design | Scope |

**Added:** the owner's warping warning (UX-8), and Update after a design was closed and opened again.

**Against the scopes.** Stages 0 to 3 are built. Not built or different, each now in the scope: overhangs are not shaded; tapping a warning does not turn the view; ways up are tried when asked; no recent files under Add part.
The layer preview is stage 5 (G), "How did it go?" is later. **"Done when":** stage 0 is met for the laptop and the bracket. Stages 1 to 3 are **not met**: each needs a print by the owner from this app.

**Left, minor:** if the server's queue is full just as Slice is tapped, the refusal is shown though trying again works. The G-code check does not follow `M568` or a chamber heater. A setting changed while a print for another
printer is loading is written only with the next change. The printers that answer with an error (60 of 989, counted by session A; not counted again) show only Orca's error number.

**Never tested:** anything on a phone, on Windows or on a Pi; touch; a printed file from this app; mobile data; a real file dialog on Linux (a stand-in answered it). **Only on a computer:** speed, layouts, sending, saving, Update.

**For G, F and later sessions**

- `design.made(part.source)` says whether a part is from the open design. Do not compare tokens.
- `holdsPrint(id)` before deleting a print. `_change()` for every undo step, `_notify()` for every change of state.
- G2 and G3: a profile made by a user or by AI can have empty settings too. `Library.flatten()` mends only Orca's own filaments, so mend others the same way, or Orca crashes.
- A slice with the real Orca over every filament takes 75 s: worth doing after each update of Orca.

### The rest of the plan (R3, 24 Dec 2026)

G1, G2, G3, F1 and F2 as one change, together with what they did to the earlier halves. **How it was looked at:** `/code-review high` from R2's merge (`ef893c8`) to `main` on the plan's files; what no review had read (F1's last two changes, G3's two switches, F2's last) line by line; the two G-code
checks side by side; both scopes against the code; the live test with the real Orca. In DIDSA-VR nothing was merged since #136, and nothing it calls has changed.

**Found and fixed:**

| What went wrong | Where it came from |
|---|---|
| Offline, the first layer's plate could be heated far more than the user's own filament said, or heated though it was set to 0 | The server's rule and the app's were different. Now the same table of figures tests both |
| Going back to the server with parts on the plate replaced the filament, quality and settings remembered for the server with the stand-ins used offline | F2 on G1 |
| Offline, a small nozzle of the user's own was given the plastic flow of the usual one | F1 on G1 |
| "Supports needed", worked out by one slicer, stayed on the screen after changing to the other | F2 on C1 |
| "Newer version" and **Update** stayed after changing to offline, where Update can only fail | F2 on D3 |
| Offline, a slice somebody asked for waited behind one nobody had asked for | F2 on C2 |
| **Orca itself now and then crashes on a plate it slices well the next time:** about 1 in 100 here, with seven parts. The user was told that the model was at fault | The live test's third run in CI. The server now asks Orca once more, only when it gave no reason, in what is left of the time (`engine.run`), and logs it. Why Orca does it is not known |

**The two G-code checks** were compared rule by rule: no danger was found that the server's refuses and the app's lets through. The app's is the stricter: it takes only commands it knows. The app's also limits the plastic in each line and the acceleration; the server's does not.

**Android starting the app anew on another wallpaper or theme colour: made to happen, and fixed.** On the emulator in CI (Android 14) each change of colours ended the app's screen and made it again, so whatever was not saved was gone. The manifest's `configChanges` now names `assetsPaths`, and
nothing else changed. `.github/android_theme_test.sh` changes the colours twice under the real app in every run and fails if it starts anew. **Older Androids:** the name is new in Android 15's tools, but it is only a number to the system, and that number was honoured on 14. Before 12 the system does not take its
colours from the wallpaper, so the change hardly comes up. Neither was tried on anything but that emulator.

**Android ending the hidden page while it slices** (little memory) would have closed the whole app: the web view package does not answer that call. Now the page is let go of, and the slice ends with a message that says memory probably ran out. A test in CI crashes the page on purpose.

**Against `docs/slicer-scope.md`, the owner's decisions (section 11):**

| Decision | What is there |
|---|---|
| Orca on the server, Kiri offline; no server needed; no other service to run | Built. |
| No AGPL in the app | Built. The script that makes the offline engine stops at a licence it does not know. |
| The main screen: printer, filament, temperature, speed, infill, wall thickness, layer height, slider with a priority, warnings | Built, with supports and bed grip. One speed figure; the separate ones are in All settings. |
| A red job can be printed after "print anyway"; only unsafe or impossible is blocked | Built. |
| Type a target time; four priorities, starting on Balanced | Built. |
| The Pi or a laptop slices, and on the Pi fewer stops are sliced ahead | Built differently: it goes by how long the first slice took (10 s), not by the kind of machine. **Never run on the Pi.** |
| PLA first, then PETG | Built, both offline too. |
| Section 5: credit in the slicer, on an About screen and in the README | Built. The README's line was missing, and is there now. |
| Section 8: a dozen popular printers offline | **Missing, on purpose:** the Ender only, until it has printed well. Now in the scope and the roadmap. |
| Section 8: an AI's own start and end code, shown for approval | Built differently (G3): refused; the code is the base printer's. |

**Against `docs/slicer-ux-scope.md` (section 11):**

| Decision | What is there |
|---|---|
| **UX-1** the panel changes when a part is selected | Built. |
| **UX-2** never turns a part by itself | Built. Offline there is no best way up. |
| **UX-3** copies stay linked, with Make separate | Built. |
| **UX-4** one set of settings for the plate | Built. |
| **UX-5** several plates | Built (D2). |
| **UX-6** the whole plate waits for a part that is misplaced | Built, offline too. |
| **UX-7** Arrange asks: this plate, or all | Built. |
| **UX-8, UX-12** warping warning, orange above 100 mm, for every printer | Built. |
| **UX-9** hidden bodies are not ticked | Built. |
| **UX-10** 30 recent prints, 500 MB | Built. |
| **UX-11** parts up to 20 MB are sent and sliced at once, on mobile data too | Built. |
| **UX-13** a changed copy saved over the original counts as the design | Left as it is. |
| Sections 2 to 9 | Built, but for the list under "Not built, or built differently" there: overhangs not shaded, a tapped warning does not turn the view, ways up only when asked, no recent files. |

**OS-1 to OS-6:** as in R1's table above. OS-3 still waits for the owner's devices. New: `DIDSA_PORT`.

**"Done when":**

| Stage | Met? |
|---|---|
| **Slicer 0** the CAD tests pass, it slices on the Pi and on the laptop, the bracket is printed | Partly. The tests pass, and the bracket is printed, from a file made by hand and not by the app. **Nothing has been sliced on the Pi.** |
| **1** a file goes from the tile to a finished print | **No:** to a checked file, yes. Nothing printed. |
| **2** a normal, a fast and a red stop printed; times and warnings fair | **No:** needs the three prints. |
| **3** a part designed in DIDSA is printed without leaving the app | **No:** to a checked file, yes. |
| **4** slices with the server off, and its bracket is good enough beside Orca's | Half: it slices with no server, on Linux and Windows and an Android emulator in CI. As numbers its bracket is close to Orca's. **Not printed.** |
| **5** a typed-in printer gets a checked, usable profile | Checked: yes. **Usable: not known,** nothing was printed with one, and no real AI was asked. |
| **One server 1** the owner's server starts from `.env.example`, and today's apps work unchanged | Half: it started on the owner's Pi on 23 Dec 2026. No app has been pointed at it there. |
| **One server 2 to 4** | As R1 says: met against the real stack on a PC; a headset's browsing through the front door is not tried. |

**Never tested:** a phone, an iPhone, a headset, a print from the app (either slicer), slicing on the Pi, a real AI, mobile data, a PC on battery. **Only on a computer or an emulator:** speed, touch, the layer preview, slicing without a server, sending, saving, Update.

**Left, minor:** with supports on, changing "support angle" keeps what was known about supports until a slice without them. The full queue R2 names is still shown as a refusal.

**Now in CI:** the live slicer test, against the real server image (`client-slicer-live.yml`). It fails when the app's and the server's tables of settings, or their limits for own printers and filaments, differ.
