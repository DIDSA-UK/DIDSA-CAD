# Slicer — feasibility and scope

**Status:** investigation done, nothing built. Written 22 Dec 2026; revised the same day after the owner's answers (section 11), which changed the engine from
OrcaSlicer to Kiri:Moto. **Owner** marks what the owner asked for; **Recommendation** marks a proposal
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

**Feasible on Android, Windows and iOS with one engine and no server.** Build on **Kiri:Moto** (MIT), running inside the app, with our own screens and our
own printer profiles. Keep OrcaSlicer as the quality yardstick and the fallback.

| Question | Answer |
|---|---|
| Can we build on open-source slicer code? | Yes. |
| Can it ship in every app store? | With Kiri:Moto, its licence is no obstacle. With the Orca, Prusa or Cura engines, Apple's store is a real problem. |
| Offline, with no server? | Yes. The whole engine is about 3.7 MB compressed. |
| What do we give up? | Ready-made printer profiles, and some print polish and speed (section 4). |
| Is the AI profile round trip practical? | Yes, and it matters more now, because fewer printers come built in. |
| Biggest risk | Print quality. Nothing has been printed yet, so stage 0 is a side-by-side print against OrcaSlicer. |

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

The widely used engines (PrusaSlicer, OrcaSlicer, Bambu Studio, Cura's) are all AGPL-3.0. That rules them out of a comfortable App Store release (section 5),
which leaves the permissive ones.

| | **Kiri:Moto** | OrcaSlicer | PrusaSlicer | SlicerX |
|---|---|---|---|---|
| Licence | **MIT** | AGPL-3.0 | AGPL-3.0 | Apache-2.0, its stock printer profiles AGPL |
| Age | Copyright from 2014, maintained | Mature, most active | Mature | Started Sept 2026, calls itself pre-alpha |
| All our platforms | Yes: JavaScript, in a web view | Android and Windows only | Android and Windows only | Claims to |
| Printers built in | 59, of mixed quality | 476 | 213 (version 2.7.2) | Orca's |
| Settings | About 90 | Several hundred | Several hundred | Orca's names |
| Tested here | Yes | Yes | Yes | **No** |

**Recommendation: Kiri:Moto.** SimplyPrint offers it as a built-in slicer, so it is established, though far less common than
Orca or Cura.

### What we would be giving up

The same bracket, sliced by all three:

| | Kiri:Moto 4.7.0 | OrcaSlicer 2.4.2 | PrusaSlicer 2.7.2 |
|---|---|---|---|
| Time to slice | 1.4 s | 0.7 s | 0.5 s |
| Plastic used, no supports | 12.0 cm3 | 12.3 cm3 | 13.3 cm3 |
| Plastic in a solid layer, against ideal | 98% (after our tuning) | 99% | 104% (includes the skirt) |
| Outline of the base | Same as Orca's | 59.60 x 39.60 mm | not compared |
| Plastic added by supports | 3.9 cm3 | not measured | 1.6 cm3 (tree) |
| 327,680-triangle ball | 21 s, no supports | 14 s, with supports | 16 s, with supports |

- **Basic output looks sound:** right size, right amount of plastic, all layers present.
- **Its stock profiles are not good enough.** The Ender 3 one put down **131%** of the plastic a solid layer needs, and its start code has commands (`G80`,
  `G28 W`) that belong to Prusa printers. We write and test our own.
- **Supports are plainer and use more plastic.** Its "tree supports" option does nothing in 4.7.0: the plastic used was the same with it on or off, and the code
  behind it is empty. This is the clearest loss, and it means more scraping on parts with overhangs.
- **Fewer refinements** for fast modern printers, which matters more on a Bambu Lab than on an Ender-3.

For "getting ideas into the real world" this looks like an acceptable trade. For chasing the best surface finish it is not, so the app also offers
**Open in another slicer** (hands over the STL), which costs us almost nothing.

**Not chosen**
- **OrcaSlicer built in:** the better slicer, but no comfortable iOS route, and we would have to build and maintain a large C++ program per platform. It is the
  fallback if Kiri's prints disappoint: Android and Windows would get it, iOS would not. `AetherixLabs/say3d-slicer-engine` shows the Android build is possible [6].
- **SlicerX:** on paper the best fit of all (permissive, callable from any platform, Orca's setting names). It is three months old and we have not run it.
  Look again in six months or so. It asks for a "Made possible by SlicerX" credit.
- **Writing our own:** a slicer is years of work.

**Keep the engine replaceable.** The app hands over a mesh and a list of settings and gets back G-code, time and plastic used. Our own names for the settings, not
Kiri's, go in saved files, so changing engine later does not break anyone's profiles.

## 5. Where it runs, and the licence

- **Inside the app, in a hidden web view,** on Android, Windows and iOS. The user never sees it. It worked in a plain browser page without any special set-up,
  and gave identical output, which is encouraging for iPhone. It has not been tried in a real app on any platform.
- **`client/` stays Apache-2.0.** MIT code can be included; we keep its notice and credit it: *"Slicing by Kiri:Moto (GridSpace)"* in the slicer, in About and
  in the README. A search of its source found no GPL text, and the main libraries it bundles are MIT, Apache, ISC or Boost. Check the exact bundle before release.
- **Why not AGPL:** the FSF has long held that GPL terms conflict with Apple's store terms. Some GPL apps are there anyway, usually because their owners
  gave permission. We could not get that from everyone who has written Orca or Prusa code. Google Play and Windows are not the problem.
- **Do not copy Orca's, Prusa's or Cura's profile files.** They come under those projects' licences. Ours are written from makers' published specifications and our
  own test prints. A user importing a profile file they already have is their own choice.
- **iOS still has its own work:** the app has never been tested on an iPhone, and publishing needs an Apple developer account and a Mac to build on.

This is an engineer's reading, not legal advice.

DIDSA VR can come later by asking a paired device or the server to slice.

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

- **All settings:** every setting the engine has, searchable, grouped, with a mark on each one changed and a way back. Kiri has about 90 for
  this kind of printing. We write the description and limits for each once, and the AI route uses the same list.
- **On the bed:** move, turn, lay a face flat, scale, copy, auto-orient.
- **Plain-language warnings:** too big for the bed, floating with supports off, mesh has holes, looks like the wrong units.

**Left out on purpose:** multi-colour, painted supports, calibration towers, resin printers, print farms. They can come later if missed.

## 7. Safety checks are ours to build

All three engines were given bad input on purpose:

| Input | Kiri:Moto 4.7.0 | OrcaSlicer 2.4.2 | PrusaSlicer 2.7.2 |
|---|---|---|---|
| **Nozzle at 400 °C** | **Accepted** | **Accepted** | **Accepted** |
| Part bigger than the bed | Sliced it anyway | Refused | Sliced it anyway |
| Mesh with holes | Sliced it, no warning | Stopped, named the bad heights | Sliced it, no warning |

Kiri also hung on supports until its worker threads were turned on, so every slice needs a time limit and a Cancel.

So the app checks everything itself, whichever engine is used and wherever the profile came from:

1. **Before slicing:** the part fits, the mesh is closed, only known settings, right type and range, temperatures and speeds within the printer's stated limits.
   Imported profiles can carry programs to run: PrusaSlicer's can, and Kiri has a G-code processing field that has not been looked into. Those are always removed.
2. **After slicing,** the G-code is read back: it homes first, stays inside the printer, never goes over temperature, and turns the heaters off at the end.
   A failure blocks Save and says why.

These lower the risk; they do not make an unknown profile safe. The first print on any new profile should be watched, and the app should say so.

## 8. Profiles

- **Stored on the device:** the built-in pack (read-only) and **My printers / My filaments**, which can be exported and shared.
- **Kept as differences:** a user or AI profile is "based on X, with these changes", so it stays small, readable and reversible.
- **What ships:** the Ender-3 V2 Neo first, tested on the real machine. Then a dozen or so popular printers, clearly marked **not yet tested** until someone has
  printed with them. Bambu Lab, Creality, Elegoo and Anycubic cover most of what is sold (section 3).
- **Everything else** starts from a generic printer, by hand or by AI.
- **Bambu Lab needs care:** its printers expect their own file format and a long maker-specific start sequence. Treat them as a separate investigation.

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
- **The two widely used profiles disagree,** so settle these on the real machine:

| | OrcaSlicer | PrusaSlicer |
|---|---|---|
| Usable width | 0 to 220 mm | 5 to 215 mm |
| PLA nozzle / bed | 220 / 60 °C | 210 / 60 °C |
| Start | Home, level (`G29`), then `M420 S1` | Partly warm the nozzle, home, level |

- **Owner:** the printer is stock, so the maker's limits apply. The figures above are a comparison, not files to copy.

## 10. What was tested

On a 4-core x86_64 Linux machine: OrcaSlicer 2.4.2 and PrusaSlicer 2.7.2 from their command lines with their own Ender-3 V2 Neo profiles, and Kiri:Moto 4.7.0 in
headless Chromium with its Ender 3 profile, walls, infill and temperatures set to match and the plastic flow retuned (multipliers 1.12 in place of about 1.3).
The bracket is 60 x 40 x 40 mm, 1,070 triangles. Flow and outline were measured from the G-code by our own script.

**Not verified**

- Nothing was printed. Good numbers do not prove a good print.
- Nothing ran on a phone, on Windows, on iOS or inside a Flutter app.
- Flow was tuned on one layer of one part. Kiri's flow did not rise in proportion to the setting, so it needs proper calibration.
- SlicerX was not run. What is said about it comes from its own README.
- A large part's G-code reached 33 MB, so the preview must load in the background.

## 11. Decisions

| # | Question | Owner's answer (22 Dec 2026) | Result |
|---|---|---|---|
| 1 | Which engine? | Any widely used one | Kiri:Moto, because of answers 2 to 4 |
| 2 | No server at all? | Ideally none, unless forced | None needed |
| 3 | No slicing on iOS? | Would prefer to ship to the App Store | iOS is included |
| 4 | An AGPL engine beside the app? | Avoid licences that make store publishing hard | MIT engine, Apache-2.0 client |
| 5 | Is the Ender stock? | Yes | Stock limits apply |

**Still open:** is Kiri's print good enough? Decided by stage 0, by looking at two real brackets.

## 12. Stages

Each stage ends with something the owner can try.

| Stage | Delivers | Done when |
|---|---|---|
| **0. Prove the print** | A tested Ender-3 V2 Neo profile for Kiri, and the same bracket from Kiri and from OrcaSlicer. In parallel, a bare test app that runs Kiri inside Flutter on Android and Windows. | **Both brackets are printed and the owner is happy with Kiri's**, and it slices on the owner's phone and PC |
| **1. First print** | Tile, five-choice screen, PLA / PETG, safety checks, save to card | A file goes from the tile to a finished print |
| **2. Send to slicer** | From 3D modelling and the mesh viewer, with body picking; bed tools; mesh and unit warnings; Open in another slicer | A part designed in DIDSA is printed without leaving the app |
| **3. AI profiles** | The zip out and profile in; tuning first, then new printers; direct to a provider | A typed-in printer gets a checked, usable profile |
| **4. Everything beneath** | All settings, layer preview, more built-in printers, My printers / My filaments | Any setting can be changed and seen in the preview |
| **5. Later** | OctoPrint and Klipper, Bambu Lab, VR, 3MF, several parts per plate | Scoped separately |

iOS joins from stage 1 if the app itself is running on an iPhone by then; the slicer is not what holds it back.

**If stage 0 fails** on quality, the choice is OrcaSlicer on Android and Windows with no slicing on iOS, or waiting for SlicerX to mature. Decide that before any
screens are built.

## Sources

1. [Fabbaloo: Cura's role shrinks](https://www.fabbaloo.com/news/curas-role-shrinks-as-prusaslicer-derived-tools-dominate-fff-printing-software) (read as a search summary)
2. [Tom's Hardware: Bambu Lab overtakes Creality](https://www.tomshardware.com/3d-printing/bambu-lab-overtakes-creality-as-the-worlds-top-selling-budget-3d-printer-brand), [CONTEXT](https://www.contextworld.com/quarterly-industrial-3d-printer-shipments-rebound-amid-continued-record-breaking-entry-level-growth) (search summaries)
3. [Slice Beam](https://github.com/utkabobr/SliceBeam), [orcaslicer-android](https://github.com/LucasCoraca/orcaslicer-android), [OrcaStudio-Android](https://github.com/BaIanced/OrcaStudio-Android), [OrkanSlicer](https://github.com/Gpanazio/OrkanSlicer)
4. [Pikaslice](https://apps.apple.com/us/app/pikaslice/id1626109223), [Pocket Slicer](https://apps.apple.com/mx/app/pocket-slicer/id6757409477) (search summaries)
5. [Obico profile overrides](https://www.obico.io/docs/user-guides/import-obico-ai-profile-override-into-orcaslicer), [JusPrin](https://obico.io/blog/introducing-jusprin-first-genai-3d-printing) (search summaries)
6. [say3d-slicer-engine](https://github.com/AetherixLabs/say3d-slicer-engine) and its [Android pull request](https://github.com/AetherixLabs/say3d-slicer-engine/pull/2)
7. [All3DP: Ender-3 V2 Neo](https://all3dp.com/1/creality-ender-3-v2-neo-review-3d-printer-specs/) (search summary) and the two projects' profile files

8. [SlicerX](https://github.com/slicerx-oss/slicerx) (README), [Kiri:Moto in SimplyPrint](https://simplyprint.io/features/slicer/kirimoto)
9. App Store and GPL: [Signal's added permission](https://open.windriver.com/info/uni-license-list/licenses/signal-gpl-3.0-exception.html) (search summary)

Also: [OrcaSlicer](https://github.com/OrcaSlicer/OrcaSlicer) (read at `32d01bdc`), [PrusaSlicer](https://github.com/prusa3d/PrusaSlicer),
[Kiri:Moto](https://github.com/GridSpace/grid-apps) (read at `d138275`),
[FSF and the App Store, as reported in 2010](https://www.computerworld.com/article/1347653/gplv2-blocks-vlc-from-apple-s-app-store.html).
