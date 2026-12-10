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

## A conda environment by hand (Linux)

```
micromamba create -n didsa -f backend/environment.yml
```

installs the same wheel on Linux x86_64 or aarch64. There is no wheel for macOS or native Windows: there the environment is made
without py-slvs (use Docker, or build one).
`backend/third_party/py-slvs/build_wheel.sh` builds one from source on any machine with a C++ compiler (its README says how).
