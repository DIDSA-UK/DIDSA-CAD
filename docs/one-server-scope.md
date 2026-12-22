# One server: one address, one key — scope

**Status:** scoped, nothing built. Written 22 Dec 2026. The core idea was tried with the real project store and session hub (section 6). Touches this repo and DIDSA-VR.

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

The whole set-up file for most people becomes:

```
CAD_API_KEY=pick-a-long-random-key
COMPOSE_PROFILES=storage,sessions
```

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
- The backend knows what is on because the start-up file passes it the same `COMPOSE_PROFILES` line.

**In the apps**

- **DIDSA CAD:** one address and key on the Server screen, with "Storage: on", "Live sessions: on" under it. Separate addresses and keys move under **Advanced**.
- **DIDSA VR:** the same on the Servers page. The pairing code can then carry one address and one key.
- Anything typed by hand always wins over what the server says.

**The on-phone server (Termux)** runs only the CAD backend, with no front door. Nothing changes there.

## 5. Moving over without losing anything

**The one real hazard: projects are remembered by the store's address.** In DIDSA CAD a server project is identified by address and name, and it will not sync if the
address changes. DIDSA VR names its folder of local copies after the address. Changing `http://pi:8200` to `http://pi:8000/store` would make the same project look like a
different one, and leave unsent changes behind under the old address.

So:

1. **Nothing moves by itself.** A store address already saved stays, and port 8200 stays open until the user moves.
2. **Moving is a button,** offered once everything is sent. It checks both addresses reach the same store, then carries the local copies and history over.
3. To make that check safe, **the store gets a permanent ID** in its `/health`. Later, projects can be remembered by ID, so an address change never matters again.

A new user has none of this to do.

**Existing keys keep working.** A set-up with four keys starts exactly as before.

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

**Not tested:** the real CAD backend or the browser relay behind the front door, Docker containers actually running (only the start-up file was checked), ARM, HTTPS, a
tunnel, either app, or a long live session with voice.

## 7. The trade-off with one key

Separate keys were chosen on purpose, so a leaked key opens only one thing. With one key, whoever has it can use CAD, read and change the projects, host sessions and use
the VR browser.

**Recommendation:** one key by default. For one person or a small trusted group, four keys copied to the same devices protect little, and today's pairing code carries
every key that is set anyway. Set a separate key when someone should host sessions but not reach the files. People joining a live session still need only its code.

## 8. Decisions

| # | Question | Recommendation |
|---|---|---|
| OS-1 | One key by default? | **Agreed by the owner, 22 Dec 2026.** Separate keys still possible (section 7). |
| OS-2 | Which extras are on by default? | None. The example file shows the line to add. |
| OS-3 | Keep the old ports open? | Yes, until the owner's devices have moved, then drop them from the example |
| OS-4 | Before or after the slicer? | Either. Stage 1 is small and useful alone. |

**An upgrade catch:** with extras off by default, someone who updates an existing set-up must add the `COMPOSE_PROFILES` line or their storage will not start. No files are
lost, but it needs to be the first line of the upgrade notes.

## 9. Stages

**How it gets built:** `docs/slicer-worker-briefs.md`, session E (stage 1), following `docs/how-we-build.md`.

| Stage | Delivers | Done when |
|---|---|---|
| **1. Server** | Front door, optional extras, one default key, the new `/health` field, updated set-up guide and upgrade notes | The owner's server starts from the two-line file, and today's apps still work unchanged |
| **2. DIDSA CAD** | One address and key; extras found automatically; the rest under Advanced | A fresh install reaches storage with one address and key |
| **3. DIDSA VR** | The same on the Servers page and in the pairing code | A headset paired once can open projects, join sessions and browse |
| **4. Moving over** | The store's permanent ID and the Move button in both apps | A project with local copies moves to the new address and keeps its history |

Until stage 4 the old store address simply carries on working, so nobody is stuck part-way.
