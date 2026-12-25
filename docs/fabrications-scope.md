# Fabrications: scope

25 Dec 2026, on DIDSA-CAD `main` `75c3859` and DIDSA-VR `6b8808f`. **Nothing here is built, and nothing starts until the 3D sketch (`docs/3d-sketch-scope.md`) is merged and the owner has said it works on their devices.**
**Method:** `docs/how-we-build.md`. **Briefs:** `docs/fabrications-worker-briefs.md`. **The evidence** is in `docs/fabrications-investigation.md`: what others do (1.2), the joint trials (3.3), how it works (4.2 to 4.4), AI (5), sections and materials (6).

**What it is:** pick a section, pick lines, get a frame with proper joints, a cut list, masses and the bars to buy. SOLIDWORKS calls it weldments.

## 1. The owner's decisions (24 Dec 2026)

| # | Decision |
|---|---|
| D1 | A default joint for each kind of meeting, changed by tapping the joint |
| D2 | Europe and UK steel in full first, then America and aluminium, the rest later. **The user's own sections must be possible,** perhaps with AI's help |
| D3 | Members are separate bodies in one part. Turning bodies into parts and back comes later (roadmap) |
| D4 | The first release has bent tube, the cut list, CSV and bars to buy. End caps, gussets and base plates straight after |
| D5 | "Fabrication" in the menus; searching "weldment" finds it |
| D6 | Server, then Flutter, then VR, as for the 3D sketch |

## 2. How it works for the user

Investigation, 4.2. The clickable model of joints and cut list the owner saw is described there; **its way of drawing is out of date.** In short: section first, then tap lines and see members at once; tap a dot to change a joint, with pictures of that very corner; tap a member to change its size, turn it or shift it; the cut list is always up to date.

## 3. In and out

| First release | Straight after | Later |
|---|---|---|
| Lines from 3D sketches, 2D sketches and body edges, mixed | End caps, gussets, base plates | Bodies to parts and back |
| Tubes, angles, channels, beams, bars, flats, tees; typed sizes; the user's own sections | American and aluminium sections | T-slot, timber, Japan, Australia |
| Mitre, one runs through (either), flat to the face, cope, bent, open; three or more at a corner; weld gap | | Weld beads and symbols, wrap-round notch templates |
| Cut list, masses, CSV, bars to buy | | Drawings, stress checks, prices |
| Materials for the sections | | |
| AI plans | | AI choosing sizes for a load |

## 4. How it is built (proposals, to be proved by the first session)

- **A feature in the part,** `FabricationFeature`: the sections it uses, its members, its joint choices.
- **Each member is a body named `<feature>#<member id>`.** For a sketch line the member id comes from the line's id, so adding a line renames nothing. `base_feature_id` already cuts at the first `#`.
- **The sizes used are copied into the feature.** A later change to our tables never changes a saved part.
- **A member remembers which way up it is.** The section's height points up (Y); for an upright member it points along Z. That choice is made once and stored: worked out afresh each time, a leg leaned over by a degree would suddenly turn by 90.
- **A joint choice is kept by the member ends that meet,** not by a number. If another member joins that corner later, the choice stays and the newcomer is cut back against the others.
- **Identical pieces are found by shape and built once** (3.3: 200 members took 9.9 s when each was built and cut alone). Only pieces that changed are built again.
- **The section catalogue is on the server,** with the formulas; both apps and the AI read it over the API.

## 5. What could go wrong

| Risk | Answer |
|---|---|
| **Speed,** above all on the Pi | Session A's gate, before anything else is built |
| Four or more skew members at one point; copes on angles, channels and beams; a gap at a cope: **none was tried** | Session A tries them. A joint it cannot make is refused for that joint and falls back to a flat cut, with a warning; the frame still builds |
| Wrong table values | Two sources for each family, and a check of area against the published kg/m |
| Users with the app already installed do not get new materials: the starter list is only written on first use (`client/lib/materials/material_seed_data.dart`) | Session B adds missing built-in ones once, without touching what the user changed or deleted |

## 6. Not tested

Everything in the investigation's 3.3 list ("Not tried"), anything through the API, a phone, a headset, the Pi.
