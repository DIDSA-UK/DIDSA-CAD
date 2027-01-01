# DIDSA-CAD: working notes

FastAPI + OpenCASCADE backend (`backend/`, AGPL-3.0) and Flutter client (`client/`, Apache-2.0). `project-store/`, `session-hub/` and `browser-relay/` are separate small services.
The VR client is `DIDSA-UK/DIDSA-VR`.

## Planning or building a feature

**Read `docs/how-we-build.md` first.** It is the standard method: planner, manager, workers, a review for each session and one for the whole plan. Open work is in `docs/roadmap.md`.

## Never read these whole

`grep -n` the symbol, then read about 200 lines around it. Sizes are approximate tokens.

| File | Size |
|---|---|
| `client/lib/viewport3d/part_screen.dart` | 434k |
| `docs/status.md` (add entries after `tail -30`) | 275k |
| `client/test/part_screen_test.dart` | 271k |
| `client/lib/sketch/sketch_controller.dart` and its test | 250k, 220k |
| `backend/app/document/router.py` | 142k |
| `client/lib/viewport3d/part_viewport.dart` | 116k |
| `client/lib/api/document_api_client.dart` | 94k |

## Three sketchers: say which one you mean

| Name for users | What it is | Code |
|---|---|---|
| **Sketch** | Flat, on a plane of a part, drawn **in the 3D view** with the bodies round it | `SketchScreen` with a `planeBasis`, opened by `PartScreen._openSketch` |
| **2D Drawing** | On its own: plans, drawings, DXF. A flat canvas with no part | `SketchScreen(standalone: true)`, which shows `SketchCanvas` |
| **3D Sketch** | Lines and points in space | `client/lib/sketch3d/` |

A part's sketch must never show `SketchCanvas`. If its plane can't be found, say so; do not open it.

## Rules

- **No code goes from `backend/` or `tools/` into `client/`:** the licences differ (`LICENSING.md`). They share only the HTTP API.
- Backend units are millimetres.
- Never commit keys, `.env` or `docker-compose.yml`.
- Say what you could not verify. Do not claim anything works on a phone, printer or headset unless the owner says so.

## Tests

With only this repo attached, a cloud session installs Flutter and the backend environment by itself (`.claude/hooks/session-start.sh`). Otherwise use DIDSA-VR's
`tools/setup_test_env.sh`.

```
/opt/sdks/micromamba run -n didsa-backend python -m pytest backend/tests -q -n 8 -m "not gears"   # the core suite
cd client && flutter analyze && flutter test 2>&1 | tail -30
```

CI also runs the gear tests, and all backend tests inside the Docker image on x86-64 and ARM. Before writing widget tests: `docs/flutter-widget-test-lessons.md`.
