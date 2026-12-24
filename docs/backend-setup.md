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
3. **Set the key.** Copy `.env.example` to `.env` and open the copy:

   ```
   copy .env.example .env
   notepad .env
   ```

   (On the Pi or Linux: `cp .env.example .env`, then any editor.) Change `CAD_API_KEY=pick-a-long-random-key` to a long random key of your
   own: the server does not start with the example's. Git ignores `.env`, so updating never touches it.
4. **Build and start the server:**

   ```
   docker compose up -d --build
   ```

   `.env` names the compose file, so there is no `-f`. The first build downloads the conda packages (OCCT is the big one), the py-slvs wheel
   and OrcaSlicer; nothing is compiled. The build fails if the py-slvs it installed is not `1.0.6+didsa.2`.
5. **Check it:**

   ```
   docker compose ps
   docker compose logs cad-backend
   ```

   The first lists `cad-backend` and `front-door` as up; the log ends with `Uvicorn running on http://0.0.0.0:8000`, and has no
   `ERROR: py-slvs ...` line. **If step 4 stopped with an error,** see [When the start stops](#when-the-start-stops).
6. **Connect the app.** In the app: Server. Server URL `http://<this PC's address>:8000` (`ipconfig` shows it under your Wi-Fi or
   Ethernet adapter; the app on the same PC can use `http://localhost:8000`), API Key: your `CAD_API_KEY`. Let Windows allow Docker
   Desktop through the firewall on private networks if it asks.

**Updating:** in the `DIDSA-CAD` folder, `git pull`, then step 4 again. Docker rebuilds only what changed.

## When the start stops

The server starts only when everything that is on starts. So nothing is ever missing without a word. Compose itself only names what failed; run

```
docker compose logs
```

and the reason is there, with what to write in `.env` and the command to start again.

| The error says | It means |
|---|---|
| `service "check-settings.to-see-why-run.docker-compose-logs" didn't complete successfully` | One or more lines in `.env` are wrong. The log lists them all. |
| `service "check-extras.to-see-why-run.docker-compose-logs" didn't complete successfully` | An extra that is on did not answer within 3 minutes. The log names it, and the command that shows why. On a very slow machine, `DIDSA_START_WAIT=600` in `.env` waits longer. |
| `required variable CAD_API_KEY is missing a value` | There is no `.env`, or no key in it (step 3). |
| `no configuration file provided: not found` | There is no `.env`, or it lacks the line `COMPOSE_FILE=docker-compose.example.yml`. |
| `Bind for 0.0.0.0:8000 failed: port is already allocated`, or `address already in use` | Something else on this computer uses port 8000, as Portainer does. See [Another port than 8000](#another-port-than-8000). |
| `Additional property required is not allowed` | Docker Compose is older than 2.20.2 (July 2023). Update Docker; `docker compose version` shows yours. |

This is about starting only. An extra that stops later leaves the rest running, rebuilding one service does not restart the others, and after a
reboot Docker brings back what was running without these checks. **Updating or changing `.env` on a running server is a start too:** Compose takes the old
containers away before the checks run, so if one stops the start, CAD is off until it is put right. Pick a quiet moment to switch an extra on.

## Another port than 8000

If something else already uses port 8000, choose another for DIDSA. In `.env`, remove the `#` from this line:

```
DIDSA_PORT=8001
```

Then `docker compose up -d --build`, and type the new address in the apps: `http://<server>:8001`, everywhere this guide says 8000. Pair a headset again.

- **To answer at one address of the computer only,** write that address too: `DIDSA_PORT=192.168.1.10:8001`.
- **An app that already uses the old address** keeps asking there, storage at `/store` included. For its projects, use the Move button on the project's storage details after changing the server's address.
- **An override file of your own** that sets the front door's port goes on working. Leave `DIDSA_PORT` out then.

## Raspberry Pi: memory limits

The extras each have a memory limit, so that a web page or a big save cannot take the memory the CAD work needs. **On Raspberry Pi OS as it comes, these limits do nothing,** and
Docker says `Your kernel does not support memory limit capabilities` at the start. Everything works all the same, so this is only worth doing if the Pi runs out of memory.
(The slicer's own limit is of another kind and does not need it.)

1. See whether it concerns you: `docker info 2>&1 | grep -i "memory limit"`. No answer means the limits work.
2. Keep a copy first, because a mistake in this file can stop the Pi from starting: `sudo cp /boot/firmware/cmdline.txt /boot/firmware/cmdline.bak`
3. `sudo nano /boot/firmware/cmdline.txt`. It is **one long line, and has to stay one line.** At its end, after a space, add `cgroup_enable=memory cgroup_memory=1`.
   (On Raspberry Pi OS from before October 2023 the file is `/boot/cmdline.txt`.)
4. `sudo reboot`, then step 1 again, then `docker compose up -d --force-recreate`: containers made before do not get their limit by themselves.

This is the usual fix for this message. It was not tried on a Pi from here.

## The extras: storage, live sessions, the VR browser

The server is the CAD backend and a small front door ([Caddy](https://caddyserver.com), Apache-2.0) that takes every request on port 8000.
Three extras are off until you switch them on. In `.env`, remove the `#` from the ones you want, then `docker compose up -d --build`:

| Line | What it adds | Through the front door | Its old port, still open |
|---|---|---|---|
| `DIDSA_STORAGE=on` | Projects saved on the server ([`project-store/`](../project-store/README.md)) | `http://<server>:8000/store` | 8200 |
| `DIDSA_SESSIONS=on` | Live VR reviews ([`session-hub/`](../session-hub/README.md)) | `http://<server>:8000/sessions` | 8300 |
| `DIDSA_BROWSER=on` | Web pages and PDFs in VR ([`browser-relay/`](../browser-relay/README.md)) | `http://<server>:8000/browser` | 8100 |

- **One key.** Each extra uses `CAD_API_KEY` unless you give it a key of its own (the commented lines in `.env`). Whoever has a key that
  opens everything can use CAD, change the projects, host sessions and use the VR browser, so give an extra its own key if someone should
  reach one and not the others.
- **Off means off at port 8000:** the front door answers 404 for an extra that is not switched on, even if its old container still runs.
- **Only `on` and `off` work.** `yes`, `On` or `1` [stops the start](#when-the-start-stops) with a message, as does a missing `COMPOSE_PROFILES` line.
- **Turning one off** takes two steps, because Compose leaves a running service alone when its switch goes away. Write `off` instead of `on`, then
  `docker compose rm -sf project-store` (or `session-hub`, `browser-relay`), then `docker compose up -d`. The projects stay in their folder.
  In the same way, a plain `docker compose down` leaves a switched-off extra running; `docker compose --profile "*" down` stops everything.
- **DIDSA CAD needs only port 8000's address and key.** Press **Connect** on the Server screen: it says which extras are on and keeps storage's
  address itself. After switching an extra on later, press Connect again. An extra with a key of its own: type that key under **Advanced**
  (Storage screen, or Connect a VR headset). An address the app already has is never changed, so an app set up for port 8200 stays there.
- **DIDSA VR** needs only the same address and key too: pair it, and it finds the extras itself. An older DIDSA VR needs each extra's own
  address (the old port, with the key that extra uses), because a pairing code leaves out what the headset is to find by itself.
- **With a tunnel,** one public address to port 8000 reaches everything the front door serves. Addresses you already have keep working.
- **Live sessions through the front door and a tunnel:** every outside device looks like one address to the hub, so ten wrong join codes
  in a minute, from anyone, stop all of them joining for ten minutes. The same is true of a tunnel to port 8300, and may be of every device
  when the server is Docker Desktop on Windows (not tried).

## Upgrading a server set up before the front door

**First: add `DIDSA_STORAGE=on` and `COMPOSE_PROFILES=storage-on,sessions-on,browser-on` to your `.env`, or the server will not start.** Every
extra used to start; now each one with a key in `.env` needs a line that says `on` or `off`, and until then the start stops and lists what
to write. (A project store already running carries on as it is meanwhile, and no files are lost.)

1. `git pull`.
2. In `.env`, add the two lines above, `DIDSA_SESSIONS=` and `DIDSA_BROWSER=` with `on` or `off`, and
   `COMPOSE_FILE=docker-compose.example.yml`. Your four keys stay as they are and are each still used (only a
   `CAD_API_KEY` still reading `pick-a-long-random-key` now stops the start).
3. `docker compose up -d --build`. The CAD backend keeps its address, `http://<server>:8000`, and the extras keep ports 8100, 8200 and 8300,
   so nothing changes in the apps.

The old command, `docker compose -f docker-compose.example.yml up -d --build cad-backend`, still updates the CAD backend and brings the front
door with it.

**If you run your own copy of the compose file** (`docker-compose.yml`), you get none of this until you move to the tracked one. To move:
put your keys into `.env` as above; if your copy names a folder for the projects, set `PROJECT_STORE_ROOT` in `.env` to **that folder**, or the
store starts empty; carry over anything else you changed; then follow the steps above. With `COMPOSE_FILE` set, your own file is no longer
read, so keep it until everything works.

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

- **Without it:** set `WITH_SLICER=0` in `.env`, then `docker compose up -d --build`. Everything else works as before, and the app says the
  server has no slicer.
- **Limits,** as environment variables of the backend: `SLICER_TIME_LIMIT_S` (300), `SLICER_QUICK_LIMIT_S` (60: arranging, ways up, and turning a design into models),
  `SLICER_FILE_LIMIT_S` (300: reading a STEP, IGES or `.didsa` file; these need no Orca), `SLICER_MEMORY_LIMIT_MB` (1536) and `SLICER_DISK_LIMIT_MB`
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
docker-compose.example.yml config project-store` prints the resolved path). In it, `<root>/<Project>/path/File.didsa` are the current files as plain files, and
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
