# Slicer — feasibility and scope

**Status:** investigation done, nothing built. Written 22 Dec 2026. **Owner** marks what the owner asked for; **Recommendation** marks a proposal
that still needs a yes (section 11 lists them).

## 1. The idea

**Owner:** a new home-screen tile that turns a model into a file a 3D printer can run. Quick to print, with every setting available beneath the
surface: for getting ideas into the real world, not for becoming a pro at 3D printing.

- Profiles for the most popular printers built in; it works offline with stored printer and filament profiles.
- Any other printer or filament: type it in, send a zip to an AI of your choice, import the tailored profile that comes back.
- **Send to slicer...** from the 3D modelling area and from the mesh viewer, then pick the solid body.
- Built on an open-source slicer, with credit.
- First test printer: Creality Ender-3 V2 Neo.

## 2. Verdict

**Feasible, and nobody needs to write a slicing engine.** Build on **OrcaSlicer's engine** (libslic3r), run as a separate program on the device, with
our own screens in front of it.

| Question | Answer |
|---|---|
| Can we build on open-source slicer code? | Yes. The main ones are AGPL-3.0, the same licence as `backend/`. |
| Does the Ender-3 V2 Neo have a ready profile? | Yes, in both OrcaSlicer and PrusaSlicer. Both produced G-code for it in this investigation (not printed). |
| Offline on a phone? | Yes in principle: others already run this engine on Android. We have not run it on a phone. |
| Is the AI profile round trip practical? | Yes, if the AI returns only settings and the app checks them. The engines do not protect the printer (section 7). |
| Biggest risk | Building and maintaining the engine for Android and Windows. That is why stage 0 is only that. |
| iPhone / iPad | Not with the engine inside the app. It would need a server to slice (section 5). |

## 3. The market

- **The family tree:** Slic3r > PrusaSlicer > Bambu Studio > OrcaSlicer. "Built on Prusa technology" is true of all of them. A June 2026 Fabbaloo
  article argues this family now dominates and Cura's role is shrinking [1] (one author's view; no reliable market-share figures were found).
- **Printers:** Bambu Lab had 37% of shipments under $2,500 in 2025, passing Creality. Bambu Lab, Creality, Elegoo and Anycubic together were 88% in
  Q4 2025 [2] (CONTEXT data, as reported by others).
- **Slicers on phones:** a gap. The Android ones found are hobby ports of the desktop programs, screens included or restyled: Slice Beam (PrusaSlicer
  core) and several OrcaSlicer ports, described by their authors as preview, alpha or personal projects [3]. On iOS, Pikaslice and Pocket Slicer [4].
- **AI in slicers:** Obico's assistant writes override files that you import into OrcaSlicer by hand, and JusPrin is its own AI slicer for desktop
  [5]. Both adjust settings on top of a known profile rather than inventing a whole one. We should do the same.

**Where DIDSA fits:** design it, slice it and print it in one app, on a phone, offline, without learning a slicer. One Android port (OrcaStudio-Android)
is already adding simple CAD to a slicer, so the idea is being approached from the other side too.

## 4. Which engine

| | **OrcaSlicer** | PrusaSlicer | CuraEngine | Kiri:Moto |
|---|---|---|---|---|
| Licence | AGPL-3.0 | AGPL-3.0 | AGPL-3.0 (Cura's front end is LGPL) | MIT |
| Ender-3 V2 Neo | Yes, 4 layer heights | Yes, 4 nozzle sizes | not checked | No (Ender 3 only) |
| Printers built in | 476 models, 72 brands | 213 models (version 2.7.2) | not counted | 59 |
| Runs without a screen | Yes, with resolved profiles | Yes | Yes, but meant for testing | Its example command line failed from a plain checkout of 4.7.0 |
| Android as a separate program | **Already done by others** | Only found built into an app | not found | JavaScript, would need a web view |
| Ready-made for arm64 Linux | AppImage (reported, not checked) | Debian / Ubuntu package | Ubuntu package | n/a |

**Recommendation: OrcaSlicer.**

- **Best printer coverage**, including current Bambu Lab, Creality, Elegoo and Anycubic models. All its profile files compress to about 1.1 MB (settings only, without the bed pictures), so we can
  ship every printer instead of choosing "the most popular".
- **The Android route is proven.** `AetherixLabs/say3d-slicer-engine` (AGPL-3.0) builds the OrcaSlicer 2.4.2 engine as a standalone arm64 program:
  14 MB, 5.8 MB zipped. Its own figures, on an emulator, are 0.05 s for a 20 mm cube, and 1.1 s against Kiri's 2.6 s on a 160,000-triangle ball [6].
  It is a very small project, so we would copy the recipe and build our own, not depend on theirs.
- **It explains itself better** when something is wrong (section 7).

**Fallback: PrusaSlicer.** Simpler to run and packaged for arm64 Linux. If stage 0 fails on Orca, a server-side PrusaSlicer is the quickest working
product. The rest of this design (screens, profiles, AI route, checks) is the same either way, because the app talks to "an engine" and not to Orca.

**Not Kiri:Moto,** although MIT is the easiest licence: weaker printer coverage, slower in the figures above, and we would own a web view on each platform.

## 5. Where it runs, and the licence

The client is Apache-2.0 with no GPL or AGPL code in it (`LICENSING.md`). That stays true:

- **The engine is a separate program**, in its own AGPL-3.0 folder (proposed: `slicer-engine/`). The app starts it, hands it files and reads files back.
  Nothing from it is linked into or copied into `client/`.
- **The profiles come from OrcaSlicer**, so they live in the engine folder and ship as a data pack beside the engine, not in `client/assets/`.
- **We must** ship the licence text, publish the exact engine source we built with our patches, and credit it: *"Slicing by OrcaSlicer, built on
  PrusaSlicer, Bambu Studio and Slic3r"* in the slicer, in About and in the README.
- **If a lawyer disagreed about "separate program",** the Android and Windows downloads could still be offered as a whole under AGPL-3.0, with the client's
  source staying Apache-2.0. The one thing that would rule out is the App Store.
- **iOS:** apps cannot start a separate program, and the FSF has long held that GPL terms conflict with the App Store's. So iOS gets no built-in engine.

This is an engineer's reading, not legal advice. The GNU FAQ could not be opened from the build environment and should be read before publishing.

| Platform | Engine | Needs a server? |
|---|---|---|
| Android (arm64) | In the app | No |
| Windows | In the app | No |
| iOS, or an old phone | On the DIDSA server, later (same engine, Linux build) | Yes |
| DIDSA VR | Later: ask the server to slice | Yes |

**Recommendation:** on the device first. "Mesh tools" already works without a server and the Slicer tile should too. CAD tools still need a server
(which can be the phone itself through Termux), so only the step from CAD to the slicer needs one, and only to fetch the body.

## 6. What the user sees

**Tile:** "Slicer", "Works offline", beside Mesh tools (`HomeScreen._tiles`). Never locked.

**Ways in**

| From | How | Work needed |
|---|---|---|
| 3D modelling | **Send to slicer...**, tap the solid bodies, Done | The server's STL export merges every body, so it needs a body filter and a finer mesh setting. Placed assembly parts need the same. |
| Mesh viewer | **Send to slicer...**, pick the solid if there are several | The viewer thins out large meshes on load (3,000,000 triangles by default). Slice the original file, with the same up-axis and mirror choices. |
| The tile | Open a file: STL, OBJ, PLY, glTF | 3MF import later. |

**Main screen,** five choices and one button:

1. **Printer** (remembered)
2. **Filament** (remembered)
3. **Quality:** Draft, Standard, Fine
4. **Strength:** Light, Normal, Strong (walls and infill together)
5. **Supports:** Auto, Off

Then **Slice**. It shows the time, grams, cost and a layer-by-layer preview, then **Save** (to an SD card or anywhere else) or **Share**.

**Beneath the surface**

- **All settings:** every setting the engine has, searchable, grouped, with a mark on each one changed and a way back. Orca already labels its settings
  simple, advanced, expert or developer, and carries a description and limits for them, so this screen is generated from the engine's own list.
- **On the bed:** move, turn, lay a face flat, scale, copy, auto-orient.
- **Plain-language warnings:** too big for the bed, floating with supports off, mesh has holes, looks like the wrong units.

**Left out on purpose:** multi-colour, painted supports, calibration towers, resin printers, print farms. They can come later if missed.

## 7. Safety checks are ours to build

Both engines were given bad input on purpose:

| Input | OrcaSlicer 2.4.2 | PrusaSlicer 2.7.2 |
|---|---|---|
| **Nozzle at 400 °C** | **Accepted** | **Accepted** |
| Part bigger than the bed | Refused | Sliced it anyway |
| Mesh with holes | Stopped, named the bad heights | Sliced it, no warning |
| Profile carrying a script to run (`post_process`) | Not run (switched off in its command line) | Asks Y/N: hangs if nobody answers, runs the script on Y |
| Nonsense value ("banana") | Refused | Refused, and named the setting |

So the app checks everything itself, whichever engine is used and wherever the profile came from:

1. **Before slicing:** only known settings; right type and range; temperatures and speeds within the printer's stated limits; `post_process` and any
   other setting that names a program or file is removed.
2. **After slicing,** the G-code is read back: it homes first, stays inside the printer, never goes over temperature, and turns the heaters off at the end.
   A failure blocks Save and says why.

These lower the risk; they do not make an unknown profile safe. The first print on any new profile should be watched, and the app should say so.

## 8. Profiles

- **Stored on the device:** the built-in pack (read-only) and **My printers / My filaments**, which can be exported and shared.
- **Kept as differences:** a user or AI profile is "based on X, with these changes", so it stays small, readable and reversible.
- **Orca's profiles inherit from each other** and its command line failed on the raw file (error -51). Once the chain was resolved into one flat file it
  worked. We must do this step ourselves, either when building the pack or in the app.

### The AI route

This follows the AI Modelling hand-off ("Share with external AI" / "Import plan").

1. In the slicer, pick or type the printer and filament, and optionally what matters ("outdoor bracket, strong, don't care about looks").
2. **Share with AI** makes a zip:

| File | Holds |
|---|---|
| `README_FOR_AI.md` | The task, the rules and the exact reply format |
| `request.json` | Printer, filament and goal as typed, the nearest built-in match, and the part's size, volume and overhangs |
| `base_profile.json` | The resolved starting profile |
| `settings_reference.json` | Each setting it may change: meaning, unit, limits |
| `model.stl` and pictures | The part. Most chat AIs read pictures far better than an STL. |

3. The AI returns one `slicer_profile.json`: what it is based on, only the changes, and a one-line reason for each.
4. **Import profile** runs the checks in section 7, shows "changed from, to, why", test-slices, and saves only when the user agrees.

**Two different jobs, two levels of trust**

- **Tune for this part or filament:** changes a few numbers on a known printer. Low risk, build this first.
- **A new printer:** also needs bed size, limits and start / end G-code. Start from the nearest built-in printer or a generic one, and show the start / end
  G-code for approval. An AI can state a wrong bed size with confidence, so the user confirms the size and temperature limits themselves.

With an AI provider already set up in the app, the same request can go direct, with no zip. The offline promise is for slicing; making a new profile with AI
needs the internet.

## 9. The Ender-3 V2 Neo

- 220 x 220 x 250 mm, 0.4 mm nozzle, Bowden extruder, CR Touch levelling, Marlin firmware [7]. No network connection was found, so the first version is
  **save to card**.
- **The two built-in profiles disagree,** so settle these on the real machine:

| | OrcaSlicer | PrusaSlicer |
|---|---|---|
| Usable width | 0 to 220 mm | 5 to 215 mm |
| PLA nozzle / bed | 220 / 60 °C | 210 / 60 °C |
| Start | Home, level (`G29`), then `M420 S1` | Partly warm the nozzle, home, level |

- A changed nozzle, hotend, bed surface or firmware would change the profile.

## 10. What was tested

On a 4-core x86_64 Linux machine, with each project's own Ender-3 V2 Neo, 0.2 mm, generic PLA profile:

| | OrcaSlicer 2.4.2 | PrusaSlicer 2.7.2 |
|---|---|---|
| Bracket, 60 x 40 x 40 mm, 1,070 triangles | 0.7 s | 0.5 s (0.9 s with tree supports) |
| Its estimate for the bracket | 1 h 38 m, 15.2 g | 1 h 56 m, 16.5 g |
| Bumpy 80 mm ball, 327,680 triangles, supports on | 14 s, 568 MB memory | 16 s, 330 MB memory |

The estimates differ because the default settings do; they do not rank the engines. The ball took PrusaSlicer 48 s on one core, so a phone may need a
minute or more for a large model: slicing needs progress and Cancel. Its G-code was 23 MB, so the preview must load in the background.

**Not verified:** nothing was printed. Nothing ran on a phone, on Windows or on a Raspberry Pi. We did not build the engine ourselves. The third-party Android
figures are theirs. PrusaSlicer 2.7.2 is not the latest (2.9.8 is). An open OrcaSlicer report (#15786) describes slicing failures on round, very finely
meshed parts, which matters for our gears.

## 11. Decisions for the owner

| # | Question | Recommendation |
|---|---|---|
| 1 | Which engine? | OrcaSlicer, with PrusaSlicer as the fallback |
| 2 | Does "offline" mean no server at all? | Yes: engine on the device, Android and Windows first |
| 3 | Is no built-in engine on iOS acceptable? | Yes; slice on the server there later |
| 4 | Ship an AGPL engine beside the Apache client? | Yes, as a separate program in its own folder |
| 5 | What comes first after save-to-card? | OctoPrint and Klipper. Bambu Lab printers need their own investigation. |

## 12. Stages

Each stage ends with something the owner can try.

| Stage | Delivers | Done when |
|---|---|---|
| **0. Prove the engine** | Our own build of the engine for Android arm64, Windows and Linux in CI. No screens. | The owner's phone and PC slice the bracket, a DIDSA gear and a large mesh, **and one file prints on the Ender**. |
| **1. First print** | Tile, five-choice screen, Ender-3 V2 Neo and PLA / PETG, safety checks, save to card | A file goes from the tile to a finished print |
| **2. Send to slicer** | From 3D modelling and the mesh viewer, with body picking; bed tools; mesh and unit warnings | A part designed in DIDSA is printed without leaving the app |
| **3. Everything beneath** | Full printer pack, All settings, layer preview, My printers / My filaments | Any built-in printer can be chosen and any setting changed |
| **4. AI profiles** | The zip out and profile in; tuning first, then new printers; direct to a provider | A typed-in printer gets a checked, usable profile |
| **5. Later** | Send over the network, server slicing (iOS, VR), 3MF, several parts per plate, multi-colour | Scoped separately |

**If stage 0 fails** on Android or Windows, use the PrusaSlicer fallback on the server and revisit decision 2 before building any screens.

## Sources

1. [Fabbaloo: Cura's role shrinks](https://www.fabbaloo.com/news/curas-role-shrinks-as-prusaslicer-derived-tools-dominate-fff-printing-software) (read as a search summary)
2. [Tom's Hardware: Bambu Lab overtakes Creality](https://www.tomshardware.com/3d-printing/bambu-lab-overtakes-creality-as-the-worlds-top-selling-budget-3d-printer-brand), [CONTEXT](https://www.contextworld.com/quarterly-industrial-3d-printer-shipments-rebound-amid-continued-record-breaking-entry-level-growth) (search summaries)
3. [Slice Beam](https://github.com/utkabobr/SliceBeam), [orcaslicer-android](https://github.com/LucasCoraca/orcaslicer-android), [OrcaStudio-Android](https://github.com/BaIanced/OrcaStudio-Android), [OrkanSlicer](https://github.com/Gpanazio/OrkanSlicer)
4. [Pikaslice](https://apps.apple.com/us/app/pikaslice/id1626109223), [Pocket Slicer](https://apps.apple.com/mx/app/pocket-slicer/id6757409477) (search summaries)
5. [Obico profile overrides](https://www.obico.io/docs/user-guides/import-obico-ai-profile-override-into-orcaslicer), [JusPrin](https://obico.io/blog/introducing-jusprin-first-genai-3d-printing) (search summaries)
6. [say3d-slicer-engine](https://github.com/AetherixLabs/say3d-slicer-engine) and its [Android pull request](https://github.com/AetherixLabs/say3d-slicer-engine/pull/2)
7. [All3DP: Ender-3 V2 Neo](https://all3dp.com/1/creality-ender-3-v2-neo-review-3d-printer-specs/) (search summary) and the two projects' profile files

Also: [OrcaSlicer](https://github.com/OrcaSlicer/OrcaSlicer) (read at `32d01bdc`), [PrusaSlicer](https://github.com/prusa3d/PrusaSlicer),
[Kiri:Moto](https://github.com/GridSpace/grid-apps) (read at `d138275`), [OrcaSlicer #15786](https://github.com/OrcaSlicer/OrcaSlicer/issues/15786),
[FSF and the App Store, as reported in 2010](https://www.computerworld.com/article/1347653/gplv2-blocks-vlc-from-apple-s-app-store.html).
