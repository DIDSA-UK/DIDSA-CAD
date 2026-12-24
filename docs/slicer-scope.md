# Slicer — feasibility and scope

**Status: stages 0 to 5 are built (24 Dec 2026), and nothing made by the app has been printed yet.** Written 22 Dec 2026 and revised that day as the owner answered questions. **OrcaSlicer runs inside the
CAD backend, and Kiri:Moto inside the app for when there is no server**. Where something was built differently, "As built" says so; the whole plan against this scope is in `docs/slicer-worker-briefs.md`, "Whole-plan review". **Owner** marks what the owner asked for or agreed; **Recommendation** marks a proposal
that still needs a yes (section 11). The server clean-up this led to is a separate piece of work: `docs/one-server-scope.md`. The plate, and moving, turning and copying parts on it: `docs/slicer-ux-scope.md`, with mock-ups.

## 1. The idea

**Owner:** a new home-screen tile that turns a model into a file a 3D printer can run. Quick to print, with every setting available beneath the
surface: for getting ideas into the real world, not for becoming a pro at 3D printing.

- Profiles for the most popular printers built in; it works offline with stored printer and filament profiles.
- Any other printer or filament: type it in, send a zip to an AI of your choice, import the tailored profile that comes back.
- **Send to slicer...** from the 3D modelling area and from the mesh viewer, then pick the solid body.
- Built on an open-source slicer, with credit.
- First test printer: Creality Ender-3 V2 Neo.
- **The simplest screen that still gives peace of mind:** printer and filament always in view, the few settings that matter, and a **print time slider** that
  adjusts everything else, with coloured warnings about what each compromise costs (section 6).

## 2. Verdict

**Feasible, with full quality when a server is connected and simpler slicing when it is not.** One Slicer tile, one screen, two engines behind it.

| | Server connected | No server |
|---|---|---|
| Engine | OrcaSlicer, run by the CAD backend | Kiri:Moto, inside the app |
| Printers | Orca's 476 models | The Ender-3 V2 Neo only, with our own profile, not yet printed with; and printers of the user's own based on it |
| Supports | Full, including tree | Basic |
| Settings | The usual eight and 54 more | The same, less the 21 it cannot follow, which it names |
| Works on | Android, Windows, iOS | Android, Windows, iOS |

| Question | Answer |
|---|---|
| Does the app need a server to slice? | No, but it slices better with one. Anyone designing a part in DIDSA already has one running. |
| Does this add another service to run? | No. The backend starts Orca for each job and it closes afterwards. Same address, same key. |
| Does the app become AGPL? | No. No AGPL code or profiles go in the app; the backend is AGPL already (section 5). |
| Is the time slider realistic? | Yes, and measured. How far it can go depends on the part (section 6). |
| Biggest risk | Only one part has been printed. It finished, to size and close to Orca's time (22 Dec 2026, results in `docs/slicer-worker-briefs.md`, Hand-over); no warning has been tested. |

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

## 4. The two engines

The widely used engines (PrusaSlicer, OrcaSlicer, Bambu Studio, Cura's) are all AGPL-3.0, which suits our backend but not an app in Apple's store.

| | **OrcaSlicer** | **Kiri:Moto** | PrusaSlicer | SlicerX |
|---|---|---|---|---|
| Used here for | **The server** | **Offline, in the app** | Comparison | Watching |
| Licence | AGPL-3.0 | MIT | AGPL-3.0 | Apache-2.0, its stock printer profiles AGPL |
| Age | Mature, most active | Copyright from 2014, maintained | Mature | Started Sept 2026, calls itself pre-alpha |
| Printers built in | 476 | 59, of mixed quality | 213 (version 2.7.2) | Orca's |
| Tested here | Yes | Yes | Yes | **No** |

The same bracket, sliced by three of them:

| | OrcaSlicer 2.4.2 | Kiri:Moto 4.7.0 | PrusaSlicer 2.7.2 |
|---|---|---|---|
| Time to slice | 0.7 s | 1.4 s | 0.5 s |
| Plastic used, no supports | 12.3 cm3 | 12.0 cm3 | 13.3 cm3 |
| Plastic in a solid layer, against ideal | 99% | 98% (after our tuning) | 104% (includes the skirt) |
| Outline of the base | 59.60 x 39.60 mm | Same as Orca's | not compared |
| Plastic added by supports | not measured | 3.9 cm3 | 1.6 cm3 (tree) |
| 327,680-triangle ball | 14 s, with supports | 21 s, no supports | 16 s, with supports |

**What Kiri does less well**

- **Its stock profiles are not good enough.** The Ender 3 one put down **131%** of the plastic a solid layer needs, and its start code has commands (`G80`,
  `G28 W`) that belong to Prusa printers. We write and test our own.
- **Supports are plainer and use more plastic.** Its "tree supports" option does nothing in 4.7.0: the plastic used was the same with it on or off, and the code
  behind it is empty.
- **Missing refinements:** no sign in its code of variable-width walls, ironing, or acceleration and pressure control.
- **Catching up with Orca is not realistic.** Kiri's printing and geometry code is about 15,000 lines and Orca's core library about 366,000. Orca's code cannot be
  copied across without bringing the AGPL with it.

**Not chosen**

- **Kiri everywhere:** one engine and no server, but noticeably weaker for everyone, to suit the one platform we do not ship on yet.
- **Orca built into the Android and Windows apps:** possible (`AetherixLabs/say3d-slicer-engine` has done Android [6]), but we would have to build and maintain a
  large C++ program for each, and iOS would still get nothing. On the server we use the Linux versions the project already publishes, for PCs and for ARM.
- **SlicerX:** could one day replace both. It is three months old and we have not run it. Look again in six months or so.

**Keep the engines replaceable.** The app hands over a model and a list of settings and gets back G-code, time and plastic used. Our own names for the settings, not
Orca's or Kiri's, go in saved files. One saved profile then works with both engines, and changing engine later breaks nobody's profiles.

## 5. Where it runs, and the licence

**On the server: part of the CAD backend, not a new service**

- The backend starts Orca for one job, waits for the G-code and lets it close. Nothing runs, or uses memory, between jobs.
- One job at a time, with a time limit, a memory limit and Cancel. The large test model needed 570 MB, so a 4 GB Raspberry Pi needs the limit.
- If Orca crashes the backend reports it and carries on.
- **Send to slicer** from 3D modelling does not need to upload anything: the server already has the solid.
- The backend keeps nothing: the user's profiles stay on their device and travel with the job, and the G-code is deleted once collected.
- **The image needs a newer base.** Orca's Linux build needs glibc 2.38 or later and the image is on Debian 12. The same base image is published on Debian 13 and
  Ubuntu 24.04, for PC and (checked on the Ubuntu one) ARM. The CAD tests must pass again on it.
- **The image grows** by up to about 380 MB for Orca, plus roughly 150 MB of display libraries it expects to find. Most of Orca's share is profiles and pictures, so
  it may trim down. Make it possible to build the backend without it.
- **On a phone (Termux):** worth trying, since it would give full Orca with no internet. Not tested. It should be an optional download there.

**In the app: Kiri in a hidden web view,** on Android, Windows, Linux and iOS. **As built (session F1, 23 Dec 2026):** only Kiri's code for filament printers, 510 KB, 160 KB compressed, not the 3.7 MB first
expected. The Android app grows by 0.21 MB, from 36.58 to 36.79 MB. It needs no network, no local server and no special set-up. **The page's own rules are not enough to seal it:** on Windows a script in the page
got whole requests out, address and all, through the package we used at first, and every system opened connections ahead of time for a link. The engine itself, which is in a worker, reached nothing in any of seven ways. Now the page throws away everything a script could build a
way out with, and behind it the whole browser has no network either (a proxy that is not there). A test tries more than 20 ways out, one by one, on Windows, Linux and Android, with and without the first of the two. **iOS and a Mac have only the first:** add the other before an iPhone build is released (iOS 17 has a proxy setting for it). It ran inside the app on Windows, Linux and an Android emulator in CI; **not on a phone, an iPhone or a Mac.** Linux and Windows have web views of
our own (`offline_engine_view` in their runners), because the one package for them froze the Linux app and could not close the network on Windows. A device without a web view, such as an old Windows 10 without WebView2, is told so.

**Which one is used:** the server's when it is connected, otherwise Kiri. The screen always says which: **Full slicer** or **Offline slicer**. If a chosen printer is
only on the server, the app says so rather than swapping it for a similar one.

**As built (F2):** it never changes over by itself with something sliced on the screen, in either direction: it offers a button. Without a server there is no Best way up and nothing straight from a design, and Arrange is the app's own.
**Ask an AI is there without a server too,** because it needed nothing extra: an answer may name only settings the offline slicer has, and is tried in a slice on the device. A phone slices only the print time chosen; a PC on mains power also does the others, if the first was quick.

**Licences**

- **`client/` stays Apache-2.0.** Kiri's MIT code can be included with its notice. Check the exact bundle before release.
- **Orca stays on the server side,** with its licence and a link to the exact source we ship. `backend/` is already AGPL-3.0, so nothing changes there.
- **Do not copy Orca's, Prusa's or Cura's profiles or setting descriptions into the app,** because the iPhone build would carry them too. The server can send its list
  when connected. Offline profiles are our own, from makers' published specifications and our own test prints.
- **Why not AGPL in the app:** the FSF has long held that GPL terms conflict with Apple's store terms.
- **Credit** both: a small line in the slicer (*"Slicing by OrcaSlicer"* or *"Slicing by Kiri:Moto (GridSpace)"*, whichever ran), an **About and credits** screen with the
  licences and source links, and the README. The app has no About screen today, so stage 1 adds one.
- **iOS still has its own work:** the app has never been tested on an iPhone, and publishing needs an Apple developer account and a Mac to build on.

This is an engineer's reading, not legal advice.

## 6. What the user sees

**Tile:** "Slicer", beside Mesh tools (`HomeScreen._tiles`). Never locked. Its line reads "Full slicer" with a server and "Offline slicer" without.

**Ways in**

| From | How | Work needed |
|---|---|---|
| 3D modelling | **Send to slicer...**, tap the solid bodies, Done | The server slices the chosen bodies directly. It needs a way to mesh only those, finely enough: today's STL export merges every body. Placed assembly parts need the same. |
| Mesh viewer | **Send to slicer...**, pick the solid if there are several | The viewer thins out large meshes on load (3,000,000 triangles by default). Slice the original file, with the same up-axis and mirror choices. |
| The tile | Open a file: STL, OBJ, PLY, glTF, GLB; with a server also STEP, IGES and `.didsa` | 3MF import later. |

### The main screen

**Owner:** the simplest screen possible, with printer and filament always in view, the main settings, and a time slider that does the rest.

| Always visible | Notes |
|---|---|
| **Printer** and **Filament** | At the top and never scrolled away. The printer shows its nozzle size, because a wrong one ruins every print. |
| **Result:** time, finish time, grams, cost, worst warning | At the bottom beside **Slice** / **Save**. It is the answer the user is looking for. **Owner:** show our own finish time, because the Ender's "Remain" figure was badly wrong. |
| **Print time slider** and **What matters most** | Below. |
| **Temperature** | Nozzle and bed. |
| **Speed** | One figure in mm/s. The app keeps the outer wall, first layer and so on in proportion. |
| **Layer height** | |
| **Wall thickness** | In mm, snapped to what the nozzle can lay down (0.4 mm steps), since that is how people think of it. |
| **Infill** | Percent. |
| **Supports** | Our addition. Leaving them off when needed is a common way to fail, so it says "Needed" or "Not needed" for this part. |
| **Bed grip** (brim) | Our addition. The part coming loose is the other common failure. Off, Auto, On. |

Everything else is under **All settings:** searchable, grouped, with a mark on each one changed and a way back.

### The print time slider

The middle is the profile's normal print. Left is faster, right is slower and finer. **What matters most** (Balanced,
Looks, Strength, Least plastic) decides what is given up first. **Tap the time to type a target** instead: it picks the nearest stop, and says so if that time cannot be reached.

**What really saves time.** The standard 0.2 mm Ender-3 V2 Neo profile in OrcaSlicer, as a share of its normal print time:

| Change | Bracket, 60 mm (98 min) | Same, twice the size (7 h 42 min) | 12 mm cube (15 min) |
|---|---|---|---|
| Twice the speed | 82% | 77% | **99%** |
| Three times the speed | 79% | 71% | **99%** |
| Layers 0.2 to 0.28 mm | 83% | 80% | 81% |
| Infill 15% to 5% | 88% | 75% | 97% |
| Walls 3 to 2 | 93% | 92% | 97% |
| Layers 0.12 mm (the slow, fine end) | 153% | 153% | 141% |
| **Keep strength:** 0.28 mm layers, faster inside only | 73% | 68% | 81% |
| **Keep looks:** 2 walls, 10% infill, faster inside only | 79% | 70% | 96% |
| **Give up both:** 0.28 mm, 2 walls, 10% infill, twice the speed | 60% | 50% | 78% |
| **Everything:** 0.28 mm, 2 walls, 5% infill, three times the speed | 55% | 38% | 77% |

What that means for the design:

- **The fast end depends on the part.** On paper the big bracket can drop to 38% and the cube only to 77%, because each small layer has to cool. The slider's ends are worked
  out for each part, so it never offers a time it cannot reach.
- **Speed alone is a poor lever on this printer:** three times the speed saves only 21 to 29% on the larger parts and nothing on the cube. Thicker layers save
  about a fifth on all three.
- **What matters most makes a real difference,** so it is worth asking.
- These are the slicer's own estimates; nothing was printed at these settings.
- **Supports are off in this table.** The bracket has an overhang, and turning them on takes it from 1 h 38 to 2 h 40, more than any other setting tried here.
  The slider's times must include them.

**How it works**

1. Each priority has a fixed ladder of about eight steps, from finest to fastest, in the order we would choose to give things up. The settings always make sense
   together, and it is easier to test than a solver hunting through hundreds of settings.
2. The app slices the ladder in the background and shows **real times** at each stop. That is a few seconds for the bracket. The large ball took 14 s per slice, so
   big parts show an estimate first and slice only the stop chosen.
3. The visible fields move with the slider, so the user sees what changed.
4. **Typing a value locks it** (a small padlock) and the slider works around it. Tap the padlock to hand it back.
5. Temperature moves only if the flow needs it, and only inside the filament's stated range.
6. The slider stops at the limits of the printer and filament: temperature, bed, top speed, and how fast the nozzle can melt plastic. Its last stops may still be red,
   and a typed value can go past what the slider would choose.

**As built (C2, 23 Dec 2026).** The ladders are in `client/lib/slicer/time_ladder.dart`: three slower stops, the profile, four faster. Departures:

- **Temperature is never moved:** no stop needs more flow than the filament's profile allows.
- **No stop is faster than twice the profile's speed,** since three times saves little more (table above). So no stop goes red for its speed.
- **Stops that come to the same settings are one stop,** so with settings locked, or a printer already near its limits, there are fewer than eight.
- **Never one wall,** and infill never under 5% unless the profile's own is.

### Warnings

Every compromise is named in plain words, with its cost and, where there is one, a one-tap fix. Each has a word and an icon as well as a colour, so it does not rely on
telling red from green. The slider's track is coloured the same way, so the risky end is visible before it is reached.

| Level | Meaning | Example |
|---|---|---|
| **Green: Good** | Nothing worth mentioning | |
| **Yellow: Visible** | It will look different | "Layer lines will be easier to see (0.28 mm)." |
| **Orange: Weaker or fussy** | It should print, with a real cost | "2 walls and 10% infill: fine for a model, not for a bracket carrying weight." |
| **Red: Likely to fail** | We expect it to go wrong | "This overhang has nothing under it. Turn supports on?" |
| **Blocked** | Unsafe or impossible | Too hot, or bigger than the printer |

- **Red can still be printed,** after a clear "print anyway". **Blocked** cannot (section 7).
- **What red looks for:** speeds well above what that printer is known to manage; steep overhangs or parts starting in mid-air without supports; a tall part on a small base with no brim; walls thinner than the nozzle; more
  plastic per second than the nozzle can melt; layers too thick for the nozzle. A filament that warps is yellow or orange by the part's size, never red (UX-8).
- **It is a prediction from rules, not a promise.** The limits start from published guidance and are adjusted by test prints. The app says "likely", never "will", and a
  green print can still fail.
- **"How did it go?"** after a print (worked, failed, the real time) can correct the time estimates and warnings for that printer. It stays on the device. Later.

**As built (C1, 23 Dec 2026).** The rules and their limits are in `client/lib/slicer/print_warnings.dart`. Three departures:

- Yellow says "Worth knowing", not "Visible", since some yellow ones are not about looks.
- More plastic a second than the filament allows is yellow, not red: Orca slows down to the limit by itself, so nothing fails.
- Walls inside a part that are thinner than the nozzle are not looked for: every triangle would have to be measured against the others. Only a part that is thinner than the nozzle as a whole is caught.
- **Warping (R2, UX-8):** yellow up to a longest side of 100 mm, orange above it, the same on every printer. The 100 mm is our guess.

**Beneath the surface**

- **On the plate:** add, move, turn, lay flat, size, copy and arrange parts, then a layer-by-layer preview. See `docs/slicer-ux-scope.md`.
- **Mesh warnings:** holes, or a size that looks like the wrong units.

**Left out on purpose:** multi-colour, painted supports, calibration towers, resin printers, print farms. They can come later if missed.

## 7. Safety checks are ours to build

All three engines were given bad input on purpose:

| Input | Kiri:Moto 4.7.0 | OrcaSlicer 2.4.2 | PrusaSlicer 2.7.2 |
|---|---|---|---|
| **Nozzle at 400 °C** | **Accepted** | **Accepted** | **Accepted** |
| Part bigger than the bed | Sliced it anyway | Refused | Sliced it anyway |
| Mesh with holes | Sliced it, no warning | Stopped, named the bad heights | Sliced it, no warning |

**Two gaps in Orca's own printer data,** found 22 Dec 2026:

- **About 40% of its printers cannot be fully checked** by reading the G-code: their start code calls macros stored in the printer, so it never says that it homes. Those files are
  marked "we can't fully check this", rather than passed or refused.
- **It offers the stock Ender a 290 °C filament** (PA-CF), and states no maximum temperature for the printer. We keep our own limits and hide what a printer cannot run.

Kiri also hung on supports until its worker threads were turned on, so every slice needs a time limit and a Cancel.

So the app checks everything itself, whichever engine is used and wherever the profile came from:

1. **Before slicing:** the part fits, the mesh is closed, only known settings, right type and range, temperatures and speeds within the printer's stated limits.
   Imported profiles can carry programs to run: PrusaSlicer's can, and Kiri has a G-code processing field that has not been looked into. Those are always removed.
2. **After slicing,** the G-code is read back: it homes first, stays inside the printer, never goes over temperature, and turns the heaters off at the end.
   A failure blocks Save and says why.

**Since G1** the check also follows chamber heaters (80 °C at most, off at the end), refuses the heating commands it does not follow (`M568`, `M303`), and for a printer of the user's own holds every move to that printer's highest speed, and its base's start and end code to the user's plate.

These lower the risk; they do not make an unknown profile safe. The first print on any new profile should be watched, and the app should say so.

## 8. Profiles

- **Stored on the device:** the offline pack (read-only) and **My printers / My filaments**, which can be exported and shared. With a server connected, Orca's
  list is added to the choices.
- **Kept as differences:** a user or AI profile is "based on X, with these changes", so it stays small, readable and reversible.
- **As built (G1, 23 Dec 2026):** an own printer sets size, shape, height, nozzle, zero point, highest temperatures, speed and acceleration, and is kept only once the user has confirmed the size and the temperatures. The start and end code is the base's, is shown, and cannot be changed. Nothing goes above 300 °C (nozzle) or 120 °C (plate), whoever asks.
  They are sent whole with each job; the server keeps none.
- **What ships offline:** the Ender-3 V2 Neo first, tested on the real machine. Then a dozen or so popular printers, clearly marked **not yet tested** until someone
  has printed with them. Bambu Lab, Creality, Elegoo and Anycubic cover most of what is sold (section 3). **As built: the Ender only.** The dozen others wait for the first print from the offline slicer: a fault in our profile would be in all of them.
- **Everything else** starts from the nearest printer or a generic one, by hand or by AI.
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
| `part-1.stl` and pictures | The part. **The model only if the user turns it on,** since a design may be sensitive; the pictures can be turned off. Most chat AIs read pictures far better than an STL. |

3. The AI returns one `slicer_profile.json`: what it is based on, only the changes, and a one-line reason for each.
4. **Import profile** runs the checks in section 7, shows "changed from, to, why", test-slices, and saves only when the user agrees.

**Two different jobs, two levels of trust**

- **Tune for this part or filament:** changes a few numbers on a known printer. Low risk, build this first.
- **A new printer:** also needs bed size, limits and start / end G-code. Start from the nearest built-in printer or a generic one, and show the start / end
  G-code for approval. An AI can state a wrong bed size with confidence, so the user confirms the size and temperature limits themselves.

**As built (G3, 23 Dec 2026):** both jobs, and a filament of the user's own. **An AI gives no start or end code in this version:** it comes from the base printer, and an answer with any is refused. An answer that changes anything the app or the printer does not know is refused whole.
New settings are used in the print they were tried on; a filament or printer goes into its form, where the user confirms it. The request holds no key, address or file name, and is shown before it goes. Tested with made-up answers only.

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

- **Owner:** the printer is stock, so the maker's limits apply. The figures above are a comparison, not files to copy into the app.

## 10. What was tested

On a 4-core x86_64 Linux machine: OrcaSlicer 2.4.2 and PrusaSlicer 2.7.2 from their command lines with their own Ender-3 V2 Neo profiles, and Kiri:Moto 4.7.0 in
headless Chromium with its Ender 3 profile, walls, infill and temperatures set to match and the plastic flow retuned (multipliers 1.12 in place of about 1.3).
The bracket is 60 x 40 x 40 mm, 1,070 triangles. The slider figures are 17 settings on three parts, all in OrcaSlicer. Flow and outline were measured from the G-code by our own script.

**Not verified**

- Nothing was printed for these tests. Good numbers do not prove a good print. The first real print is recorded in `docs/slicer-worker-briefs.md`, Hand-over.
- At the time of these tests nothing ran on a phone, on Windows, on iOS or inside a Flutter app. Orca was not run on ARM, in Docker or from the backend.
- The slider ladder was not tried in Kiri, whose times and limits will differ.
- No warning rule exists yet, so none has been tested.
- Flow was tuned on one layer of one part. Kiri's flow did not rise in proportion to the setting, so it needs proper calibration.
- **Settled by F1:** the 131% came from Kiri's own sums: it counts a line as pi/4 of its box, and one setting for solid layers twice. Corrected in our code, a solid layer is 101.2% of the ideal at 0.12, 0.2 and 0.28 mm. The hang with supports came
  from Kiri's helper threads: started in a way a page without an address may not use, and Kiri is not told when one fails, so it waited for ever. Ours start in another way, and a failure ends the job. The infill percentage meant something else for each pattern, and is now right for five. **Gyroid is not offered offline:** it does not follow its percentage, and never ends when dense.
- **Against Orca's own Ender profile,** both at 220 °C, the bracket without supports: outline within 0.001 mm from the second layer up and within 0.07 mm on the first, which Orca draws in on purpose; 15.1 g against 15.2 g; 96 minutes against 98. With supports 20.1 g against 19.3 g, and 127 minutes against 160: Orca prints supports
  more slowly.
- SlicerX was not run. What is said about it comes from its own README.
- A large part's G-code reached 33 MB, so the preview must load in the background.

## 11. Decisions

**Settled by the owner, 22 Dec 2026**

| Question | Answer |
|---|---|
| Which engine? | Any widely used one. Orca on the server, Kiri offline. |
| A server? | Ideally not required. It is not, but it gives better results. |
| Another service to run? | No. The slicer lives in the CAD backend. |
| App stores? | Keep all of them open: no AGPL in the app. |
| Main screen? | Printer, filament, temperature, speed, infill, wall thickness, layer height, the time slider with a priority, and coloured warnings. |
| Is the Ender stock? | Yes. |
| Print a red "likely to fail" job? | Yes, after "print anyway". Only unsafe or impossible is blocked. |
| Type a target time as well as the slider? | Yes. |
| What matters most? | Balanced, Looks, Strength and Least plastic, starting on Balanced. |
| Which machine slices? | The Raspberry Pi 5 or a laptop, so both must work. On the Pi, fewer slider stops are sliced ahead of time. |
| Which filaments first? | PLA, then PETG. |

**Open:** is one speed figure (mm/s) enough on the main screen? Built so, with the separate speeds in All settings. The plate's own questions are in
`docs/slicer-ux-scope.md` section 11.

## 12. Stages

**How it gets built:** `docs/slicer-worker-briefs.md`, following `docs/how-we-build.md`. Session A is stage 0; B1 and B2 are stage 1.

Each stage ends with something the owner can try. **Stages 0 to 5 are built.** Whether each is "Done when" is in `docs/slicer-worker-briefs.md`, "The rest of the plan": every one that needs a print is still waiting for it.

| Stage | Delivers | Done when |
|---|---|---|
| **0. Prove it** | Orca inside the backend image on the newer base, slicing from a test call. The bracket sliced for the Ender. | The CAD tests still pass, it slices on the Pi and on the laptop, and **the bracket is printed** |
| **1. The simple screen** | Tile, always-visible settings, the plate with one part, About and credits, safety checks, PLA and PETG, save to card | A file goes from the tile to a finished print |
| **2. Time slider and warnings** | The ladders, the locks, the coloured warnings | The owner prints the same part at a normal, a fast and a red stop, and the times and warnings were fair |
| **3. Send to slicer** | From 3D modelling and the mesh viewer, with body picking; several parts, copies and Arrange | A part designed in DIDSA is printed without leaving the app |
| **4. Offline** | Kiri in the app with our own Ender profile, on the same screen | It slices with the server off, and its bracket is good enough beside Orca's |
| **5. AI profiles and all settings** | The zip out and profile in (tuning first, then new printers), direct to a provider, every setting, layer preview | A typed-in printer gets a checked, usable profile |
| **6. Later** | OctoPrint and Klipper, Bambu Lab, VR, 3MF, "How did it go?" | Scoped separately |

- Stages 2 and 3 can swap.
- **If Kiri's print disappoints** at stage 4, the server slicer is unaffected. The choice is then to tune Kiri further, wait for SlicerX, or offer
  **Open in another slicer** offline, which hands over the STL.
- DIDSA VR can use the same server slicer later.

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
