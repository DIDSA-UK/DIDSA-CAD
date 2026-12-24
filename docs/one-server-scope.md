# One server: one address, one key — scope

**Status:** stages 1 to 4 built, 23 Dec 2026, and reviewed as a whole (`docs/slicer-worker-briefs.md`, "Whole-plan review"); stage 5 is put off. Written 22 Dec 2026. The core idea was tried with the real project store and session hub (section 6). Touches this repo and DIDSA-VR.

## 1. The problem

**Owner:** "we already have a browser relay, cad backend, storage backend and now a slicer backend. Can this not be simplified?"

There are four services today. The slicer will not be a fifth: it goes inside the CAD backend (`docs/slicer-scope.md`, section 5).

| Service | Port | For | Its own key |
|---|---|---|---|
| CAD backend | 8000 | All CAD, and later the slicer | `CAD_API_KEY` |
| Browser relay | 8100 | Web pages and PDFs in VR | `BROWSER_RELAY_API_KEY` |
| Project store | 8200 | Projects saved on the server | `PROJECT_STORE_API_KEY` |
| Session hub | 8300 | Live VR reviews | `SESSION_HUB_API_KEY` |

What makes this tiring is the handling, not the programs:

- **Four addresses and four keys** to make up, type into the apps, and put behind a tunnel.
- **`docker-compose.example.yml` refuses to start without all four keys,** even when only the CAD backend is wanted (confirmed).

## 2. The plan

**One DIDSA server with optional extras.** The user gives the apps one address and one key.

1. **One address.** A small front door takes every request on port 8000 and passes it to the right service.
2. **One key by default.** `CAD_API_KEY` works for everything unless a service is given its own.
3. **Only the CAD backend runs by default.** Storage, live sessions and the VR browser are switched on by name.

**Where the settings live (owner, 23 Dec 2026):** a tracked `.env.example` with a commented-out line for each extra. The user copies it once to `.env`, which Git ignores, so an update never touches their key or choices. Its core:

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

Because `.env` names the compose file, starting and updating is just `docker compose up -d --build`. Checked with `docker compose config` on a small stand-in file: each switch starts only its own service.

## 3. Why not merge them into one program?

It would look tidier and work worse:

- **The project store holds the only server copy of people's work.** Restarting or updating the CAD backend should not interrupt a save.
- **The browser relay runs a whole web browser,** so it needs its own memory limit to protect the CAD work on a 4 GB Raspberry Pi.
- **A session hub restart ends every live session.** Tied to the backend, every CAD update would do that.
- The store and hub are small Python programs, so keeping them apart costs little.

This keeps the reasoning behind the store's and hub's separate containers (`docs/shared-storage-scope.md` section 4, decision LS-1 in
`docs/live-sessions-scope.md`). It changes only how they are reached and that a separate key becomes a choice.

## 4. How it works

**The front door** is Caddy (Apache-2.0), a widely used small web server.

| Address | Goes to |
|---|---|
| `/store/...` | Project store |
| `/sessions/...` | Session hub |
| `/browser/...` | Browser relay |
| Anything else | CAD backend |

- **The CAD backend stays at the top, on port 8000,** so every CAD address already saved in an app keeps working. Its routes must not gain a prefix: live-session
  viewers are only allowed exact paths.
- **The services themselves do not change.** The front door removes `/store` before passing a request on.
- **If an extra is off or down,** only its own address fails and CAD carries on.
- **With a tunnel,** one public address covers everything instead of up to four.

**How the apps find the extras.** The backend's `/health` already says where the store and hub are, as full addresses. It gains a list of what is switched on, with paths:

```
"services": {"store": "/store", "sessions": "/sessions", "browser": "/browser"}
```

- The app joins each path to the address it already has, and uses the same key.
- It must be a **new** field. Today's app saves whatever the old `project_store` field says as a complete address, so putting a path there would break it.
- The backend knows what is on because the start-up file passes it the same switches. A server started any other way lists nothing.

**In the apps**

- **DIDSA CAD:** one address and key on the Server screen, with "Storage: on", "Live sessions: on" under it. Separate addresses and keys move under **Advanced**.
- **DIDSA VR:** the same on the Servers page. The pairing code can then carry one address and one key.
- Anything typed by hand always wins over what the server says.

**The on-phone server (Termux)** runs only the CAD backend, with no front door. Nothing changes there until stage 5 (section 10).

### As built (stage 1, 23 Dec 2026)

Setting it up: `docs/backend-setup.md`. Where it differs from the plan above, and why:

- **An extra that is off answers 404 at its address,** so one whose old container still runs is not reached through port 8000.
- **All or nothing at the start (OS-6).** Two steps run before the front door (`front-door/check-settings.sh`, `check-extras.sh`), and either stops the whole start:
  - **`.env`:** the example's key, a key with a space, quote or accent the apps cannot send, a switch other than `on` or `off`, no `COMPOSE_PROFILES`, or an extra with a key of its own and no switch (a `.env`
    from before the switches, when every extra started). Every mistake is listed at once, with the line as it is and the line to write. Keys are never printed.
  - **The extras:** each one that is on must answer its `/health` within 3 minutes, or it is named, with the command that shows why. Asked once, not a Docker health check, which would run for ever on a small Pi.
  - Compose shows only the name of what failed, so the steps are named `check-settings.to-see-why-run.docker-compose-logs` and the like. Needs Compose 2.20.2 or later, for `required: false`.
  - Starting only: an extra that stops later, a rebuild of one service, and a reboot leave the others alone. An update of a running server is a start: Compose removes the old containers first, so CAD is
    off until what stopped it is put right.
- **The Caddy file is built into the front door's image** (`front-door/`): a changed mounted file would not restart it.
- **The session hub does change a little:** from the front door, it counts wrong join codes against the address the door forwards. Otherwise one device's mistakes would block everyone. A tunnel still looks like one address.

For the apps (stages 2 and 3):

- `/health` `services` holds `{"store": "/store", "sessions": "/sessions", "browser": "/browser"}`, only what is on; `{}` when none, and no field at all on an older server.
- An extra may have a key of its own: the app must allow one, and not assume the CAD key opens it.
- WebSockets are `/sessions/ws` and `/browser/ws`. Join codes and view tokens work as before.
- The store's and hub's own redirects do not know the prefix: ask for each path exactly, with no slash on the end.
- The pairing screen still says the relay and hub keys are "not the CAD key" (`client/lib/vr_pairing/headset_pairing_screen.dart`).

### As built (stage 2, DIDSA CAD, 23 Dec 2026)

The rules are in `docs/slicer-worker-briefs.md`, "How an app finds the extras"; the app's one copy of them is `client/lib/server_extras.dart`.

- **Extras are read at Connect** on the Server screen, not by the home screen's status lights: an extra switched on later needs one more Connect.
  So a cloud storage address the user has cleared does not come back by itself.
- **The path in `services` comes before the older complete address** (`PROJECT_STORE_URL`, `SESSION_HUB_URL`), in both apps, unless that address is at the server's own scheme, host and port: the
  one key opens the extra only there, so the other order left a new app with an address and no key.
- **Moving to another server keeps the old extras working.** An extra opened by the server's key has no key of its own, and the old key would be
  replaced. When the server's scheme, host or port changes, the app keeps the old server's key for the old address, and sends it only there, so the
  extra stays usable (unsent changes included) and never gets the new key. Arriving back at that address forgets it. This covers the phone server
  and a tunnel address for the same machine. A pairing code that holds such a key says so on screen.
- **The Server screen says when storage is elsewhere:** "Storage: on. This app keeps using ...". Changing over is stage 4.
- **Advanced** holds the address and key on the Storage screen, and the relay's and hub's on Connect a VR headset.

## 5. Moving over without losing anything

**The one real hazard: projects are remembered by the store's address.** In DIDSA CAD a server project is identified by address and name, and it will not sync if the
address changes. DIDSA VR names its folder of local copies after the address. Changing `http://pi:8200` to `http://pi:8000/store` would make the same project look like a
different one, and leave unsent changes behind under the old address.

So:

1. **Nothing moves by itself.** A store address already saved stays, and port 8200 stays open until the user moves.
2. **Moving is a button.** It checks both addresses reach the same store. Then only the address the app connects to changes: the store goes on being known by its old address, so nothing is copied or renamed
   (changed 23 Dec 2026; the first plan carried the local copies over, which is where work could be lost).
3. To make that check safe, **the store gets a permanent ID** in its `/health`. Later, projects can be remembered by ID, so an address change never matters again.

A new user has none of this to do.

### As built (stage 4, DIDSA CAD, 23 Dec 2026)

- **The store's `/health` gains `store_id` and `instance`.** The same `instance` at both addresses, asked now, is the only proof. The same ID with another `instance` is a copy (asked twice, in case the store had just been started again).
- **The app keeps two tables, address to name and name to ID** (`ApiConfig.storeNameOf` and `storeIdOf`, setting `project_store_names`). A store's name is the address it was first known by, and everything on the device is filed under it. A move writes the name first, the address last.
- **A name belongs to one store ID.** It is never given to an address that answers with another ID, and its ID never changes.
- **"Use the server's address"** is on the Storage screen. The rules are `client/lib/storage/server/store_mover.dart`. The new address gets the storage's own key only when the button is pressed, and an address with no key is not asked.
- **Typing an address by hand** goes through the same check before it is saved, so with a slow or absent server the Storage screen waits up to about 8 seconds an answer, and cannot be left meanwhile.

Not in the first plan, and needed:

- **An app that used both addresses before** may have unsent changes filed under the second one's own name, and another name would hide them. The move is then refused, naming the projects, until they are sent. Each project's record on the device now says whose it is; for unsent changes
  of a project the server no longer lists, which could never be sent, the user is asked instead.
- **A name used since the app was started is not given away** (a project may be open under it): the app has to be started again first.
- **An address that could not be compared** (no answer, no key or a wrong one) is saved as before, and marked: the home and Storage screens say so, and "Save and check" compares it.
- **An address that now reaches another store** (the old port reused, or a copy) gets another name when it is typed again, so it is never sent the first store's changes. Those stay findable by the first store's ID.
- **Pairing** warns that a headset which used the old address should send its changes first, because a headset without H4 starts an empty folder for the new one.
- **Unsent changes under any other name than the one in use are always listed on the Storage screen**, read from the disk, however they came to be there. "Send them to this storage…" files just those saves for the storage in use, after a question unless the two are proved to be one. No name changes, and copies and other projects stay where they are. Unless it is proved to be the same store, the version numbers mean nothing there, so every file already there is asked about. A missing project is made again. So no rule here has to guess right for unsent work to be found.
- **A store made anew at the address in use** is noticed by its ID. The home and Storage screens say so. "Save and check" then gives it a name of its own, so old copies and version numbers are not taken for its own, and the list above offers to send what was unsent.

- **Until that is settled nothing goes to the other store or is kept from it** (since the whole-plan review; DIDSA VR did so first). The store's `/health` is asked at the start of a sync, before a listing or a
  download is kept, right before the queue is sent and right before a commit. Projects work from their copies meanwhile, and saves wait. No answer: it waits, as offline. A store that gives no ID: as before.
- **An answer from in front of the store is no answer:** 502 to 504 and 520 to 530 (the front door or a tunnel), and a 404 that is not the store's own (storage switched off), or a page that is not the store's (a Wi-Fi sign-in). The project opens from its copies and saves wait. Both apps.
- **The storage's own key goes to a new address only on the same host.** Storage on another machine with a key of its own cannot be moved with the button: type the new address and key by hand.

Known limits: a store swapped in the moment between `/health` and the next request is not seen, and a restored copy of the same store at the same address has the same ID.

**What DIDSA VR needs (H4):**

- The fields: both are text, 8 to 128 letters, digits, dashes or underscores. If either is missing, treat the store as an older one: offer nothing.
- Keep the folder of local copies under the name it has; change only the address connected to. Keep one table of address to name and one of name to ID, and write them before the address. Never change a name's ID: give another store another folder, even at the same address.
- Compare `instance` with both addresses asked at the same time. Only `store_id` the same: ask the user. Before giving an address a name, look for unsent changes in the folder that address had until now.
- **List every folder with unsent changes that is not the one in use, and let the user send them here,** by copying the unsent files into the project in use, not by renaming the folder. When they go to another store than they were made for, drop the base versions first: `1` in the old store and `1` in the new one are not the same file. Several reviews found new ways to strand work while DIDSA CAD tried to foresee each one; this list covers them all.
- **Pairing:** the code's `p` is the address the phone connects to now, never the old one. It is there only if the storage has a key of its own, was typed, or is not at the server's scheme, host and port. So a headset set up for `http://pi:8200` may be given
  `p=http://pi:8000/store` when it pairs again: that must go through the same check, not replace the store. When the code has no `p`, the headset keeps the store it has.

**Existing keys keep working.** A set-up with four keys starts as before once `.env` says which extras are on; until then the start stops and says what to write (OS-6).

## 6. What was tested

On Linux: Caddy 2.6.2 in front of the **real** project store and session hub, sharing one key, with a stand-in for the CAD backend.

| Check | Result |
|---|---|
| CAD paths and queries arrive unchanged | Yes |
| Create a project, save and read back a 30 MB file in a folder with a space and a `#` | Identical, version number kept |
| Wrong key on the store | Refused (401) |
| Live-session connection through the front door | Opens and answers; a wrong key is refused |
| Store stopped | `/store` says unavailable (502), CAD still answers |
| Front door's memory | About 36 MB |
| Start-up file with one key and no extras | Only the front door and CAD backend are selected |
| Two extras, one with its own key | The right services are selected; the other shares the main key |

**Not tested then:** the real CAD backend or the browser relay behind the front door, Docker containers actually running (only the start-up file was checked), ARM, HTTPS, a
tunnel, either app, or a long live session with voice. What has been since: `docs/slicer-worker-briefs.md`, "Whole-plan review".

## 7. The trade-off with one key

Separate keys were chosen on purpose, so a leaked key opens only one thing. With one key, whoever has it can use CAD, read and change the projects, host sessions and use
the VR browser.

**Recommendation:** one key by default. For one person or a small trusted group, four keys copied to the same devices protect little, and today's pairing code carries
every key that is set anyway. Set a separate key when someone should host sessions but not reach the files. People joining a live session still need only its code.

## 8. Decisions

| # | Question | Recommendation |
|---|---|---|
| OS-1 | One key by default? | **Agreed by the owner, 22 Dec 2026.** Separate keys still possible (section 7). |
| OS-2 | Which extras are on by default? | **Agreed by the owner, 22 Dec 2026:** none, on any server, a phone's included. The example file shows the line to add. |
| OS-3 | Keep the old ports open? | **Agreed by the owner, 22 Dec 2026:** yes, until the owner's devices have moved, then drop them from the example |
| OS-4 | Before or after the slicer? | Either. Stage 1 is small and useful alone. |
| OS-5 | Manage the server's services from the app? | **Not for now (owner, 23 Dec 2026).** Use `.env` instead. The ideas are kept in section 10. |
| OS-6 | A mistake in `.env`, or an extra that does not come up: start CAD anyway? | **Owner, 23 Dec 2026:** no, the start fails unless everything that is on starts, and the message helps the person put it right |

**On the owner's Raspberry Pi, 23 Dec 2026** (the owner's own output): moved from a `docker-compose.yml` of their own to the tracked file with storage and the VR browser on and four keys kept. It started first time, and `/health` answers with both paths and the slicer. No app has been pointed at it yet.
What that start showed, put right since:

- **Port 8000 was taken** (Portainer publishes it, as do other home servers' tools). `DIDSA_PORT` in `.env` now sets another, or an address and a port (`192.168.1.10:8001`); `docs/backend-setup.md` says so,
  with what to do for "port is already allocated". Without it nothing changes, and an override file that sets the front door's port, as the owner's does, still works (`front-door/tests/test_compose.py`).
- **Memory limits do nothing on Raspberry Pi OS as it comes:** Docker says "Your kernel does not support memory limit capabilities". The guide now has the usual fix, which is optional. It was not tried on a Pi.

**An upgrade catch:** with extras off by default, someone who updates an existing set-up must add the `DIDSA_STORAGE=on` and `COMPOSE_PROFILES` lines or their storage will not start. No files are
lost, but it needs to be the first line of the upgrade notes.

## 9. Stages

**How it gets built:** `docs/slicer-worker-briefs.md`, session E (stage 1), following `docs/how-we-build.md`.

| Stage | Delivers | Done when |
|---|---|---|
| **1. Server** | Front door, optional extras, one default key, the new `/health` field, updated set-up guide and upgrade notes | The owner's server starts from a copy of `.env.example`, and today's apps still work unchanged |
| **2. DIDSA CAD** | One address and key; extras found automatically; the rest under Advanced | A fresh install reaches storage with one address and key |
| **3. DIDSA VR** | The same on the Servers page and in the pairing code | A headset paired once can open projects, join sessions and browse |
| **4. Moving over** | The store's permanent ID and the Move button in both apps | A project with local copies moves to the new address and keeps its history |

| **5. Managing the server from the app** (put off by the owner) | Section 10 | Someone who has never edited a `.env` file can see what is running and switch extras on and off |

**Stages 1 to 4 are built** (23 Dec 2026). Which are "Done when": `docs/slicer-worker-briefs.md`, "Whole-plan review".

Until stage 4 the old store address simply carries on working, so nobody is stuck part-way.

## 10. Managing the server from the app (put off)

**Put off by the owner, 23 Dec 2026.** Extras are switched on in `.env` (section 2). Kept here in case it is wanted later.

**Owner, 22 Dec 2026:** the services should be optional, for example on a phone, and the app should have something to manage them, to make the server friendlier.

**Today:** the app has a Server Management screen (`client/lib/server_management/`), but it only works for a server on the same phone (Termux), and only starts, stops and updates the CAD backend.

**Recommendation,** nothing tried yet:

| Server | What the app could do | Difficulty |
|---|---|---|
| **Any** | Show each service as on, off or not answering, from `/health` | Small |
| **On the phone (Termux)** | A switch each for storage and live sessions. Both are small Python programs, and the app already runs commands there. The VR browser needs a whole Chromium, so leave it out. The slicer would be an optional download, if it runs there at all. | Medium |
| **A Pi or PC (Docker)** | First: show the exact line to add, ready to copy. Later: real switches, Restart and Update. | Real switches need care, see below |

**Why real switches on a Pi or PC need care:** something on that machine must be allowed to control Docker, and that is close to full control of the machine. It must not be the CAD backend, which can be reached from the
internet through a tunnel. If we do it, it should be a small separate helper that is off by default, has its own key, and can only do a short fixed list of things to our own services.

**To settle if it is picked up again:** whether the owner wants real switches on the Pi or finds the copy-ready line enough; how the app reaches storage on a phone server, which has no front door; and where a phone keeps its projects so
that reinstalling Termux cannot lose them.
