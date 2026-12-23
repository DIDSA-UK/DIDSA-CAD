# DIDSA-CAD Flutter Client

Stage 4: the first client milestone - chained line sketching with live
solving against the deployed backend. See
[`docs/project-brief.md`](../docs/project-brief.md) Section 5 for the
canonical interaction design this implements.

## Requirements

**Flutter SDK must be on the `master` channel**, not `stable`. Since Stage
7, `pubspec.yaml` depends on `flutter_scene ^0.18.1` for the 3D viewport,
which relies on Dart Native Assets for its build hook - and Native Assets
only takes effect on the `master` channel. Building on `stable` will fail
once the build reaches that hook. Check with `flutter channel`; switch with
`flutter channel master && flutter upgrade` if needed.

**The Flutter GPU embedding feature must be enabled**, or the 3D viewport
spins forever with no visible error. `flutter_scene`'s `Scene()` constructor
throws `Flutter GPU must be enabled via the Flutter GPU manifest setting`
if it isn't - and since that throw happens inside an unawaited `Future`,
it only ever reaches the console (`adb logcat`/the `flutter run` terminal),
never the screen. This is already set in this repo's platform configs
(`android/app/src/main/AndroidManifest.xml`'s `EnableFlutterGPU` meta-data,
`ios/Runner/Info.plist`'s `FLTEnableFlutterGPU` key) - if the viewport spins
forever after a clean checkout, confirm those weren't stripped by a
template regeneration (e.g. `flutter create .`).

**Windows has no manifest equivalent for the Flutter GPU setting above** -
`android/app/.../AndroidManifest.xml` and `ios/Runner/Info.plist` both have
a static config file the engine reads at startup, but the Windows desktop
runner (`windows/runner/main.cpp`) only wires up Dart entrypoint arguments,
not engine switches. Until that's changed, running on Windows needs the
flag passed explicitly every time: `flutter run -d windows
--enable-flutter-gpu` (or, for a built `.exe`, set the `FLUTTER_ENGINE_SWITCHES`/
`FLUTTER_ENGINE_SWITCH_N` environment variables before launching it - see
`flutter_scene`'s own exception message for the exact wording this all
comes from).

**The offline slicer** runs in the system's web view (`lib/slicer/offline/`). To build and to run on Linux: `libwebkit2gtk-4.1-dev`
beside `libgtk-3-dev`. On Windows it needs the WebView2 runtime, which Windows 11 has and Windows 10 normally gets by itself. Its engine,
`assets/offline_engine/engine.js`, is made by `tools/offline_engine/build.mjs`: change `offline_engine/` or the script, never the file.

## Home screen

The first screen is the logo and five tiles (`lib/home/`): **Mesh tools** (on-device, always available), **CAD tools** (opens the tool
chooser; needs a server), **Server** (address and API key, Connect with its health check, Use Local Server, Server Management),
**Storage** (a local folder, and cloud storage: address, key, device name) and **Connect a VR headset** (needs a server). CAD tools and
the headset are greyed with a lock when there is no server, but still answer a tap: the app looks again and, if the server is really not
there, opens the Server screen saying why. Server and Storage carry a status light: green (answering), red (set up but not answering or
the key refused), grey (not set up / local folder only), refreshed at launch, on return and every 30 s.

The settings wheel (top right) chooses the **style** (three: Blueprint, Instrument panel, Drawing sheet; remembered) and holds the
sketcher, mesh viewer and mouse/keyboard settings. Every sub-menu opened from home (Server, Storage, Settings, the tool chooser, Server
Management, headset pairing) is shown in the chosen style's theme (`HomeThemed` / `pushHomeRoute`); the tools themselves keep the app's
theme. File > Exit in the part editor returns here. Tests: `test/home_screen_test.dart`.

## Server projects (shared storage)

A project can live on the project store (`project-store/`, `docs/shared-storage-scope.md`) instead of in a local folder. The flat app's
storage layer (`lib/storage/`) is one `StorageService` for both: a `RoutingStorageService` sends a `ServerProjectRoot` to
`RemoteStorageService` (`lib/storage/server/`) and every other root to the platform's folder service, so Open, Save, Save All and the
assembly composer do not branch on where a project lives.

- **Set up once:** home screen > Storage > Cloud storage: the store's address, its key (`PROJECT_STORE_API_KEY`, not
  the CAD key) and this device's name (sent as `X-Device-Name`; other devices see it as who changed a file; it is a label, not a login).
  If the backend's `/health` says where its store is (`project_store`), that address is offered as the default.
- **File menu:** one *Open...* (with cloud storage set up it asks *This device* or *Cloud storage*; cloud storage lists the projects, then a file in one); *Copy this project to cloud storage...*
  next to *Save All* (every file of the open local folder goes into a new server project in one commit, and the session carries on
  there). A symbol in the Start button's quick menu (swipe up from Start) shows a server project's state (cloud done = synced, upload = to
  send, warning = clash, cloud off = offline); tap it for *Sync now* and *Resolve...*. On the desktop layout the same symbol is in the top bar,
  next to Save. While a store is set up but the session saves to a
  local folder, a folder symbol is shown there instead, and its sheet leads to *Server projects...* and *Copy this project...*.
- **Reads** are live and keep a local copy (`FileCache`, with the store's version). **Saves** name the version they replace; each save
  is first kept in a queue on the device (`SyncStore`, application-support folder, not the OS cache), then sent. **Offline** a project
  opens from the local copy and saves wait in the queue; a timer and *Sync now* send them (the change feed from the saved cursor first,
  then the queue as one commit). **Save All** is one all-or-nothing commit.
- **Conflicts**, per file, saying who changed it and when: *Keep mine* (the next version over theirs), *Take theirs* (mine is kept on the
  device until the next sync after that), *Save mine as a copy* (`<name> (<device>, <date>).didsa`, a new Part id). A refused commit
  lists every clash and writes nothing; after the choices the commit is sent again. A file another device deleted or renamed is a clash.
- **A local folder** is unchanged, except that Save All now asks before overwriting a file whose modified time is later than when this
  session read or wrote it (Overwrite / Skip these files / Cancel).
- Tests: `test/remote_storage_service_test.dart` and `test/server_projects_widget_test.dart` (an in-memory fake store,
  `test/support/fake_project_store.dart`), the PartScreen groups in `test/part_screen_test.dart`, and `test/live/server_store_live_test.dart`
  against the real store (skipped unless `DIDSA_LIVE_STORE` is set; `.github/workflows/client-store-e2e.yml` starts the store and runs it).
- S4 (hardening): a file over 90 MB (or one a tunnel refuses) goes up in 32 MB chunks that resume where the store says it got to (`StoreClient.startUploadSession` /
  `uploadChunk` / `completeUpload`; the session is kept in the sync store so a closed app resumes it); a save whose bytes already ARE the store's version (a commit that
  landed with its reply lost, or the same edit on two devices) is adopted, not flagged as a clash; the local copies of server files are trimmed to a limit (Storage screen,
  default 1 GB, 0 = no limit; least recently used first; the files this session read and every save waiting stay); Connect a VR headset writes the pairing keys `p` / `pk`
  when a store is set up. Tests: `test/server_hardening_test.dart`, `test/headset_pairing_test.dart`, the live chunk test in `test/live/server_store_live_test.dart`.
- Not built: merging two people's changes to one file; resuming a cut download (a download is one request); a "free up space now" button (the limit is applied after a sync).

## What this is

A single Flutter codebase (`flutter create --platforms windows,android,ios`,
plus `linux` added purely so this could be built and analyzed in a
headless dev environment - see "What was actually verified" below) that:

- Shows a persistent on-screen cursor in a 2D sketch canvas.
- Moves that cursor either by relative, scaled touch drag (Android/iOS) or
  by absolute, 1:1 real mouse movement (Windows/desktop) - the same cursor
  state either way.
- Commits a point only via the **Click** button (or a real mouse click,
  which does the same thing) - never via tap-to-click gesture detection.
- Chains Lines: each Click after the first places a new end Point and
  creates a Line sharing the previous line's end Point id; a **Finish
  Line** button ends the current chain.
- Closes the loop: clicking back near the chain's start Point (within
  `SketchController.snapRadius` sketch units) reuses that Point's actual
  id as the new Line's end point, rather than creating a coincident point.
  The canvas highlights the start point in orange, and green when close
  enough to snap.
- Creates a Sketch on the `XY` plane on startup, and calls
  `POST /sketch/sketches/{id}/solve` after every completed Line (never on
  intermediate cursor movement), then re-reads every known Point from the
  backend so rendering always reflects the backend's solved positions, not
  just the client's local tracking.

## Configuration: base URL and API key

As of Stage 18, both are entered at runtime on the **Connection screen**
shown on cold launch, rather than baked in at compile time. Both are read
from / written to `shared_preferences` (`server_url`/`api_key` keys) via
[`lib/config.dart`](lib/config.dart)'s `ApiConfig` - the single place every
HTTP client (`DocumentApiClient`/`SketchApiClient`) reads them from. The
Connection screen pre-fills its fields once both are present; if either is
missing, the fields stay blank and Connect is disabled until both are
filled in. Connect runs a `GET /health` check against the entered URL/key
before persisting and proceeding - a failed check shows an inline error
and never saves anything. Already-saved values can be changed again from
`PartScreen`'s hamburger menu → File → Connection Settings.

## 3D viewport appearance preferences

Stage 18 also restructured the 3D viewport's hamburger-equivalent menu
(`PartToolbar`) into **File** and **View** `ExpansionTile`s. File's items are
all disabled placeholders (New/Open…/Save/Save As…/Import…/Export STEP/Export
STL) except **Connection Settings**, which reopens the Connection screen
without losing the open Part. View holds Show Feature Tree, Hide/Show
Reference Planes, the Shaded/Shaded+Edges/Wireframe render-mode picker, and
three new entries - **Background Colour**, **Body Colour**, **Body
Transparency** - each a bottom-sheet picker. All three persist to
`shared_preferences` (`view_bg_colour`/`view_body_colour`/`view_body_opacity`,
see [`lib/viewport3d/view_preferences.dart`](lib/viewport3d/view_preferences.dart))
and apply live to the `flutter_scene` material/canvas background - colour is
always stored/transmitted as a `"#RRGGBB"` string, never decomposed from a
Flutter `Color`, to stay independent of whichever `Color` channel-accessor
API a given Flutter version ships. Defaults: background `#1E1E2E` (Studio
Dark), body `#B0B8C1` (Aluminium) at full opacity - also the reference
planes' (`#3A7BD5`/`#E8364A`/`#27AE60` for XY/XZ/YZ at 20% opacity) and
triad's matching axis colors.

## Error handling

Every backend call goes through `SketchApiClient`, which applies a 15s
timeout (`ApiConfig.requestTimeout`) and converts any failure - unreachable
host, timeout, non-2xx response - into a single `ApiException`. The UI
surfaces this as a visible red banner (`SketchController.errorMessage`)
rather than failing silently or freezing; the Click button shows a spinner
and disables itself while a request is in flight
(`SketchController.busy`), rather than queuing up duplicate requests
against a slow connection.

## What was actually verified, vs. implemented-but-unverified

This environment has no display, no Android emulator/iOS simulator, and
no Windows host - so the following is true and stated explicitly rather
than glossed over:

**Verified:**
- `flutter analyze`: zero issues.
- `flutter test`: all tests pass (`flutter test` runs against a headless
  test harness, not a real device/display) - covering the chaining state
  machine directly (`test/sketch_controller_test.dart`: first click starts
  a chain, second click creates a shared-point line and triggers a solve,
  a third segment continues the chain, clicking back near the start closes
  the loop using the real Point id and not a new point,
  `finishChain` ends a chain without closing it, and a failing
  backend request surfaces `errorMessage` rather than failing silently)
  and a widget-level smoke test (`test/widget_test.dart`) that boots the
  real `DidsaCadApp`/`SketchScreen` widget tree and confirms the Click/
  Finish Line buttons render. All of these inject a mocked `http.Client`
  (`package:http/testing.dart`) - **no test talks to the real deployed
  backend.**
- `flutter build linux --debug`: compiles to a real native binary
  (`build/linux/x64/debug/bundle/didsa_cad_client`), confirming the Dart
  code and widget tree are structurally sound beyond just static analysis.

**Implemented but NOT interactively verified** (no display/input device
available in this environment to drive it):
- The actual on-screen rendering (cursor crosshair, point/line drawing,
  the orange/green snap indicator) - implemented in
  `lib/sketch/sketch_canvas.dart`, exercised by the widget test above only
  to the extent of "it builds a frame without throwing," not "it looks
  right."
- Real touch-drag behavior on Android/iOS (relative, scaled, persists
  across lifting and re-touching) and real mouse behavior on
  Windows/desktop (absolute 1:1, click commits) - implemented via
  `Listener.onPointerHover/onPointerMove/onPointerDown` with
  `PointerDeviceKind` checks in `lib/sketch/sketch_canvas.dart`, but never
  driven by an actual finger or mouse in this session.
- A real end-to-end run against the live backend
  (`https://cad-api.snail-shell.uk`) with a real API key - the API
  contract (request/response shapes) was instead verified by re-reading
  `backend/app/sketch/schemas.py` and `router.py` directly, and the
  request-construction logic is covered by the mocked-backend tests above,
  but no live network call was made from this client.
- Android/iOS/Windows builds specifically - only the `linux` desktop
  target could be built here, since this environment has no Android SDK,
  no Xcode, and isn't Windows. The code itself has no platform-specific
  branches that would block any of the three target platforms (the
  touch-vs-mouse distinction is made from `PointerDeviceKind` at runtime,
  not from the host OS).

## Known gaps / deferred

- Snap-to-close uses a fixed `snapRadius` (0.5 sketch units) in
  `SketchController` - not yet exposed as a UI affordance for adjusting
  sensitivity/snap distance.
- No dimension-editing UI, no Circle/Arc tools, no 3D viewport, no file
  save/load, no settings UI for the API key - all explicitly out of scope
  for this milestone per the brief.
- Each chained Click costs three backend round-trips (create point, create
  line, solve) plus one `GET` per previously-placed Point to refresh
  positions after solving, since `POST .../solve` returns no point data
  and there's no batch point-listing endpoint. Acceptable for this
  milestone's point counts; worth revisiting if sketches grow large.

## Running

```sh
flutter pub get
flutter run -d <device>   # e.g. windows, an Android device/emulator, etc.
```
