# Setting up the backend

Two short walkthroughs: a Windows PC with Docker Desktop, and the Android phone itself as the server (Termux, set up from the app). The
Raspberry Pi and any other Linux machine use the Docker steps from step 2, in a terminal.

Neither route compiles anything. The backend's sketch and mate solver is py-slvs 1.0.6 with a fix of this project's
([`backend/third_party/py-slvs/README.md`](../backend/third_party/py-slvs/README.md)), version `1.0.6+didsa.2`. CI builds it for Linux
(x86_64 and aarch64, Python 3.11) and publishes the wheels as the GitHub Release
[`py-slvs-1.0.6-didsa.2`](https://github.com/DIDSA-UK/DIDSA-CAD/releases/tag/py-slvs-1.0.6-didsa.2). `backend/environment.yml` installs
the wheel for your machine from there, checked against its sha256. Both routes need to reach github.com once while they install.

## Windows with Docker Desktop

1. **Install [Docker Desktop](https://www.docker.com/products/docker-desktop/)** with the WSL 2 backend (the installer's default), and
   start it. It runs Linux containers: the backend image is Linux x86_64, the same image the Raspberry Pi builds for arm64.
2. **Get the code.** With [Git for Windows](https://git-scm.com/download/win), in PowerShell:

   ```
   git clone https://github.com/DIDSA-UK/DIDSA-CAD.git
   cd DIDSA-CAD
   ```

   (A ZIP from GitHub's Code button works too; `git pull` is then a new download.)
3. **Set the keys.** Create a file called `.env` in the `DIDSA-CAD` folder (Notepad: Save as type "All files"), one key per line, each a
   long random value of your own:

   ```
   CAD_API_KEY=pick-a-long-random-key
   BROWSER_RELAY_API_KEY=another-one
   PROJECT_STORE_API_KEY=another-one
   SESSION_HUB_API_KEY=another-one
   ```

   `docker-compose.example.yml` asks for all four even when only the backend runs. `CAD_API_KEY` is the one the app needs.
4. **Build and start the backend:**

   ```
   docker compose -f docker-compose.example.yml up -d --build cad-backend
   ```

   The first build downloads the conda packages (OCCT is the big one) and the py-slvs wheel; nothing is compiled. The build fails
   if the py-slvs it installed is not `1.0.6+didsa.2`.
5. **Check it:**

   ```
   docker compose -f docker-compose.example.yml logs cad-backend
   ```

   ends with `Uvicorn running on http://0.0.0.0:8000`, and no `ERROR: py-slvs ...` line.
6. **Connect the app.** In the app: Server. Server URL `http://<this PC's address>:8000` (`ipconfig` shows it under your Wi-Fi or
   Ethernet adapter; the app on the same PC can use `http://localhost:8000`), API Key: your `CAD_API_KEY`. Let Windows allow Docker
   Desktop through the firewall on private networks if it asks.

**Updating:** in the `DIDSA-CAD` folder, `git pull`, then step 4 again. Docker rebuilds only what changed.

## Android: the phone is the server (Termux, from the app)

The app installs and runs the backend in Termux on the phone (a Debian userland under `proot-distro`, with micromamba). Open the app,
then Server, then **Server Management**.

**First install:** tap **New device? Run first-time setup**, and follow the First-Time Setup screen from the top:

1. Install F-Droid, then Termux and Termux:API from F-Droid (not the Play Store).
2. Allow external apps in Termux as the screen shows, fully close and reopen Termux, then **Grant Termux permission**.
3. **Install the backend environment: Run all remaining steps.** This installs Debian, micromamba, clones this repository to
   `~/DIDSA-CAD` and creates the `didsa` environment from `backend/environment.yml`, py-slvs wheel included. It takes a while on a phone;
   keep it charging and on Wi-Fi.
4. **Device status** should show every line ticked, including "didsa conda env created". That tick now also means the patched py-slvs
   is installed.

Back in Server Management, **Start**, then on the Server screen **Use Local Server**.

**Updating:** Server Management, **Pull & start** (or **Pull latest changes only**). After the pull, it checks the `didsa` environment and
runs `micromamba install -f backend/environment.yml` when it falls short. An environment made before the release wheels (stock py-slvs
1.0.6 from PyPI, or none) falls short, so the first update replaces py-slvs with the release wheel (a small download).

**If sketches fail** ("AttributeError: 'Absorbed'", or near the end of the server log `~/didsa-backend.log`, which only ever grows,
`ERROR: py-slvs 1.0.6 is installed, but the backend needs py-slvs 1.0.6+didsa.2`), run **Pull & start** once more with the phone online.
If the update itself fails (offline, GitHub unreachable), the server is not started and Server Management's Termux result says so.
Or by hand, in Termux:

```
proot-distro login debian
micromamba install -n didsa -y -f ~/DIDSA-CAD/backend/environment.yml
micromamba run -n didsa python -c "import importlib.metadata as m; print(m.version('py_slvs'))"
```

The last line must print `1.0.6+didsa.2`.

## The slicer (OrcaSlicer)

The Docker image includes [OrcaSlicer](https://github.com/OrcaSlicer/OrcaSlicer) 2.4.2 (AGPL-3.0, a separate program the backend starts for one
job at a time), so the app can turn a model into G-code for a 3D printer. It adds about 650 MB to the image (measured on x86-64). Its licence and
a link to its source are in `/opt/slicer/orca` in the image.

- **Without it:** `docker compose -f docker-compose.example.yml build --build-arg WITH_SLICER=0 cad-backend`, then `up -d cad-backend` without
  `--build`. Everything else works as before, and the app says the server has no slicer.
- **Limits,** as environment variables of the backend: `SLICER_TIME_LIMIT_S` (300), `SLICER_QUICK_LIMIT_S` (60: arranging, ways up, and turning a design into models), `SLICER_MEMORY_LIMIT_MB` (1536) and `SLICER_DISK_LIMIT_MB`
  (2048, for models and G-code, which are deleted an hour after they were last used).
- **On Ubuntu 24.04 without Docker** (a cloud session too), as root: `backend/install_orca.sh`, then `export ORCA_SLICER_DIR=/opt/orca-slicer`
  before starting the backend.
- **On a phone (Termux)** there is no slicer for now.

## A conda environment by hand (Linux)

```
micromamba create -n didsa -f backend/environment.yml
```

installs the same wheel on Linux x86_64 or aarch64. There is no wheel for macOS or native Windows: there the environment is made
without py-slvs (use Docker, or build one).
`backend/third_party/py-slvs/build_wheel.sh` builds one from source on any machine with a C++ compiler (its README says how).

## Upgrading to native format 2 (origin, Dec 2026)

The origin work (`docs/origin-scope.md`) changed the native file format: files are now **version 2**, and the backend, the flat app and the VR app
all refuse version 1. Files saved by an older build do not open until they are converted, and the server and both apps must be updated together.
Nothing here is automatic and none of it has been run against a real server or device: it is the order to follow, with the commands to adapt.

The converter is `tools/origin_convert/convert.py` (its docstring says what it does). It takes files or folders (`*.didsa`, `*.DIDSAprt`,
`*.didsa.json`), writes converted copies to `--out <folder>` and never overwrites in place unless given `--in-place` (which keeps a `.v1` copy beside
each file it changes). It keeps the folder layout, so an assembly's relative links to its parts still work. Every file is reported as `converted`,
`unchanged` (already version 2) or `failed` with the reason; a failed file is left as it was and the run goes on, then exits 1. `--dry-run` writes
nothing; `--kept` lists the sketches whose shape was kept (a constraint on the old sketch origin now sits on a new fixed point where the origin was).
It needs the backend's Python (the `didsa` conda environment above, or the backend image) and a checkout of this repository **at the new version**.

**Where native files live.** The backend itself keeps none: it holds the open document in memory and has no volume (the server restarts clean), so
there is nothing on it to convert or back up. The **project store** keeps the server's projects: in the folder the compose file mounts at `/data`
in the `project-store` container, `${PROJECT_STORE_ROOT:-./project-store-data}` on the host (`.env` or the environment sets it; `docker compose -f
docker-compose.example.yml config` prints the resolved path). In it, `<root>/<Project>/path/File.didsa` are the current files as plain files, and
`<root>/.didsa-store/` holds every kept version (SQLite plus blobs), which is how the store remembers the old bytes. The session hub keeps nothing on
disk. Each device also has its own copies: the flat app's project folders, and on the headset the folders in step 5.

1. **Back up the store, after every device has synced.** On each device with a server project open, let it sync (VR and the flat app both have **Sync now**), so nothing is queued, then stop opening projects until the update is done. A save queued from an old build would
   upload a version-1 file after the conversion. Then, on the Pi (or whichever machine runs the store), with the store stopped so nothing is half
   written:

   ```
   STORE=/path/to/project-store-data        # the folder found above
   docker compose -f docker-compose.example.yml stop project-store
   sudo tar czf ~/didsa-store-backup-$(date +%F).tgz -C "$(dirname "$STORE")" "$(basename "$STORE")"
   ```

   The archive includes `.didsa-store/`. Keep it until a converted file has been opened in each app (step 6). Copy it off the Pi; the store is the only
   server copy.

2. **Convert the store's files, into a staging folder, then copy them back.** Update the checkout first (`git pull`, so `tools/origin_convert/`
   exists), then convert with `--out`, not `--in-place` (the `.v1` copies would become files of the project and sync to every device):

   ```
   micromamba run -n didsa python tools/origin_convert/convert.py "$STORE" --out ~/didsa-converted --kept | tee ~/didsa-convert-report.txt
   ```

   The folders are searched for the three native names, dot-folders (`.didsa-store`) are skipped, and the layout is kept under the folder's own name:
   `~/didsa-converted/project-store-data/<Project>/...`. Read the report: every file should be `converted` or `unchanged`. A `failed` file is not
   converted and not copied; the reason is on its line (the commonest are a file that is not JSON, a `schema_version` of 3 or more written by a newer
   app, and a document the backend cannot read). Fix or leave those, and rerun for them alone. Files that need no change are copied across too, so
   the staging folder holds the whole project. Then, with the store still stopped, copy the converted files over the store's plain files:

   ```
   rsync -a ~/didsa-converted/project-store-data/ "$STORE"/
   docker compose -f docker-compose.example.yml start project-store
   ```

   The store's next scan sees each changed file (size and mtime, then its hash) and records it as a **new version** (`outside`); the version-1 bytes
   stay in the store's history (the last 20 versions and 30 days) as well as in the backup. Do not copy `.v1` files or anything into `.didsa-store/` by
   hand. From here an old build cannot open these files, so do steps 3 to 5 straight away.

   On a machine with Docker and no conda environment (the Windows PC, or the Pi without one), run the same script in the backend image with this
   checkout mounted, in place of the `micromamba run` line (not tried):

   ```
   docker compose -f docker-compose.example.yml run --rm --no-deps -v "$PWD":/repo:ro -v "$STORE":/projects:ro -v ~/didsa-converted:/converted \
       cad-backend python /repo/tools/origin_convert/convert.py /projects --out /converted --kept
   ```

   (`/converted` must be writable by the container's user; the layout is then `~/didsa-converted/projects/<Project>/...`.)

3. **Update the server.** On the Pi or the PC: `git pull`, then `docker compose -f docker-compose.example.yml up -d --build cad-backend` (the steps above
   under "Updating"; on the phone, **Pull & start**). The store container does not need a rebuild. Check `GET /health` answers and, in the logs, no
   `ERROR: py-slvs ...` line.
4. **Update the flat app** to a build of the same commit (the app composes an assembly from its files and refuses a part of another version, naming
   both). Its own project folders on each device hold files too: convert any that are not server projects the same way (`--out` to a new folder, then
   put them back), or open them after step 6 and find them refused.
5. **Update the VR app** to the APK built from DIDSA-VR at the same commit (`docs/android-build.md` in that repo; the demo assemblies in the APK are
   already version 2). Files on the headset, which only a PC with the converter can convert:
   - **The cloud mirror**, `Documents/DIDSA-Cloud/<server host>/<project>/`. Leave it alone if it was in sync at step 1: it is a copy of the store, and the
     next sync (on opening the project, every 20 s while one is open, or **Sync now**) replaces each clean file with the store's converted version. A file
     edited by hand and never synced is a local change; it would clash with the converted file (the choices are *Keep mine*, *Take theirs*, *Save mine
     as a copy*), and *Keep mine* would put a version-1 file back on the server. Take theirs, or convert your copy first.
   - **The project folder**, `Documents/DIDSA` by default (or the folder set in Settings), and **session snapshots**: a Save in VR writes a whole-session
     snapshot, `<name>-vr-<date>.didsa`, into the open server project's mirror, else the project folder, else the app's own storage (`user://models`).
     Snapshots from builds before this update are version 1 like any other file. Copy the folder to a PC (USB, or `adb pull /sdcard/Documents/DIDSA`),
     run the converter on the copy (`--out`), put the converted files back, and keep the originals until step 6. The app's own storage cannot be reached
     this way; it is only used when the headset has no Documents folder.
   - **Live sessions** (`docs/live-sessions-scope.md`) keep no files: the hub holds poses and the room, the presenter's open file is the one to convert.
6. **Open one converted file in each**: a part and an assembly (with its parts) from the server project in the flat app and on the headset; then a
   sketch that was on a face, which is where the origin point moved (a sketch listed by `--kept` kept its shape and now has a fixed point where its old
   origin was). Only then delete the backup and the staging folders. If a file does not open, the backup and the store's history still hold the old bytes.
