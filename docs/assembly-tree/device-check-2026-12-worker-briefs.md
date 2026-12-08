# Worker briefs: assembly tree device-check follow-up (Dec 2026)

Kick-off prompts for the sessions of scope section 15 (`docs/assembly-tree-overhaul-scope.md`, "Second device checks (3 Dec): follow-up
briefs"). Paste one brief per session. Each is short on purpose: section 15 holds the detail, the evidence and the owner's answers of 5 Dec,
and the session must read it. The results behind it are `docs/assembly-tree/device-check-findings-2026-12.md` section 5.

**Before any session:** merge the investigation's PRs (branch `ccr-c873ca12-jhvboi` in DIDSA-CAD and in DIDSA-VR). The DIDSA-CAD one holds
section 15, this file, the mouse-pan and phone-menu fixes; the DIDSA-VR one holds H-5.

| Order | Session | Chunk | Repos to attach | Model | Recommended (model, effort) | Starts when |
|---|---|---|---|---|---|---|
| 1 | T1a | **E2** highlight, Select Other, sheet height, the bar on the phone | DIDSA-CAD, DIDSA-VR (env script) | mid-tier | Sonnet, high | the investigation merged |
| 2 | T1b | **E3** picker Cancel, Edit Mate panel on the phone, Rename file... speed | DIDSA-CAD, DIDSA-VR (env script) | strongest | Opus, high | E2 merged |
| 3 | T2 | **E1** contract v6: file-first names, Origin under every part | DIDSA-CAD, DIDSA-VR (env script) | strongest | Opus, high | E3 merged |
| 4 | T3 | **E4** VR adopts v6 | DIDSA-VR, DIDSA-CAD | mid-tier | Sonnet, medium | E1 merged |

Effort: **high** where a chunk changes behaviour in `part_screen.dart`'s flows or the contract (E2's gestures and highlight, E3's tool flows and
file moves, E1's spec, reference and vectors), where a missed case is a quiet bug; **medium** for E4, which follows a fixed contract and the
vectors check it. Opus where a chunk spans many flows or changes the contract (E3, E1); Sonnet where the work is bounded and tested by vectors
or widget tests (E2, E4). The reviews keep their own levels (`/code-review high`, then medium on the fix commit) whatever the session's effort.

E1, E2 and E3 all edit `client/lib/viewport3d/part_screen.dart` and `assembly_tree_view.dart`, so they run one at a time in this order.
T1a and T1b can be one session if the context allows (E3 after E2's PR merges).

Every brief ends with the same **common rules** block, so a brief can be pasted alone.

---

## E2. Flutter: highlight, Select Other over the sheet, free sheet height, the bar's drag on the phone

```
Implement chunk E2 of docs/assembly-tree-overhaul-scope.md section 15 in DIDSA-CAD's Flutter client (client/): the assembly highlight in the
Part lens (remove _treeHighlightKeys' lens gate so a sub-assembly row lights every part under it and the root lights everything, the live part's
own bodies included), lime dropped from part_viewport.dart's _faceHighlightPalette, Select Other drawn above the phone tree sheet with the sheet
at peek while it is open, a free sheet height (a drag stays where it lets go, a fling goes to peek or full), and a long-press drag of the rollback
bar on the phone. Each with the test section 15's "Done when" names.

Read first: section 15 (the owner's answers 3 and 4, and E2), section 14.3's rules, and device-check-findings-2026-12.md section 5 (general
comments 1, 2, 5; P-2, P-10). The causes there are from code reading, not a device: confirm each with a failing test before the fix.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh flutter, then source /opt/tools/env.sh. Running as root, flutter may refuse its own git
checkout: export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'.

Common rules:
- Branch from DIDSA-CAD main. PR title "Tree E2: <summary>"; body as section 14.4 with "Chunk: E2".
- Run flutter analyze and the whole client suite (cd client && flutter test) before the PR; report the counts.
- Open the PR. Review it with /code-review high, giving an explicit target (the repo path /home/user/DIDSA-CAD and the PR number, or
  origin/main...HEAD; "do not review DIDSA-VR"). Check each finding's file is in your diff. Fix the important findings (a test each where it
  is a bug) in one commit, then /code-review medium on that commit and fix those. Nits go to section 15.3.
- Update your row in 15.2 and the 15.3 lists (device checks owed, nits carried) in the same PR.
- Say what you could not verify. Never claim device or headset behaviour.
```

## E3. Flutter: a way out of the sketch picker, Edit Mate as a phone panel, Rename file... opens at once

```
Implement chunk E3 of docs/assembly-tree-overhaul-scope.md section 15 in DIDSA-CAD's Flutter client (client/): a Cancel button on the tree's
picker banner for every picker, and "No sketch with a closed profile in this part" with New sketch and Cancel when a sketch picker has nothing
eligible (each picker's set is _treePickableSketchIds; it starts empty, so add a "checked" flag rather than reading an empty set as none); Edit
Mate on the phone shown in the bottom tool frame with X4's panel content instead of the dialog, so the viewport keeps panning and shows the ghost;
Rename file...'s dialog on screen at once, its "Also updates" list filled when the folder read ends, the folder listed once and the files read
in parallel (D7-2), with D7-1, D7-3 and D7-4 taken, a test each.

Read first: section 15 (E3), section 14.3's rules, section 14.8's D7 items, and device-check-findings-2026-12.md section 5 (general comment 3,
P-6, P-11). Esc during the picker could not be reproduced headless (it comes through HardwareKeyboard); do not spend time on it beyond saying so.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh flutter, then source /opt/tools/env.sh. Running as root, flutter may refuse its own git
checkout: export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'.

Common rules:
- Branch from DIDSA-CAD main (with E2 merged). PR title "Tree E3: <summary>"; body as section 14.4 with "Chunk: E3".
- Run flutter analyze and the whole client suite (cd client && flutter test) before the PR; report the counts.
- Open the PR. Review it with /code-review high, giving an explicit target (the repo path /home/user/DIDSA-CAD and the PR number, or
  origin/main...HEAD; "do not review DIDSA-VR"). Check each finding's file is in your diff. Fix the important findings (a test each where it
  is a bug) in one commit, then /code-review medium on that commit and fix those. Nits go to section 15.3.
- Update your row in 15.2 and the 15.3 lists (device checks owed, nits carried) in the same PR.
- Say what you could not verify. Never claim device or headset behaviour.
```

## E1. Contract version 6: file-first names, Origin under every part

```
Implement chunk E1 of docs/assembly-tree-overhaul-scope.md section 15 in DIDSA-CAD: spec 3's names become file first with the Part's name in
round brackets when it differs ("bracket (Mount plate)", numbered "bracket (Mount plate) <2>"; the root "Rover (Part 1)"), and every part row
(spec 7 and 13) opens to an Origin folder with the three default planes, read-only away from the live part. Change
docs/assembly-tree/spec.md, tools/assembly_tree_vectors/reference.py, regenerate vectors.json as version 6 with generate.py --changed (never by
hand), and adopt it in the Flutter client in the same PR (client/lib/assembly/assembly_tree_model.dart, assembly_tree_view.dart, part_screen.dart
only where it passes names): the client's tests read the vectors from ../docs, so they must pass together.

Read first: section 15 (the owner's answers 1 and 2, and E1), spec sections 3, 7, 9, 10 and 13, section 14.3's rules, and
device-check-findings-2026-12.md section 5 (D-16, P-1, general comments 6 and 7). Keep plain Rename on a saved Part placed more than once a
placement name, and Rename file... setting the Part's name to the file's. List the changed cases in spec 9 as earlier versions do.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh flutter and tools/setup_test_env.sh backend (one piece per call), then source /opt/tools/env.sh ($CAD_PY is the backend python). Running as
root, flutter may refuse its own git checkout: export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'.

Common rules:
- Branch from DIDSA-CAD main (with E3 merged). PR title "Tree E1: <summary>"; body as section 14.4 with "Chunk: E1".
- Run python -m unittest discover -s tools/assembly_tree_vectors, the backend's tests/test_assembly_tree.py ($CAD_PY -m pytest), flutter analyze
  and the whole client suite before the PR; report the counts.
- Open the PR. Review it with /code-review high, giving an explicit target (the repo path /home/user/DIDSA-CAD and the PR number, or
  origin/main...HEAD; "do not review DIDSA-VR"). Check each finding's file is in your diff. Fix the important findings (a test each where it
  is a bug) in one commit, then /code-review medium on that commit and fix those. Nits go to section 15.3.
- Update your row in 15.2 and the 15.3 lists (device checks owed, nits carried) in the same PR.
- Say what you could not verify. Never claim device or headset behaviour.
```

## E4. VR: vectors version 6

```
Implement chunk E4 of docs/assembly-tree-overhaul-scope.md section 15 (on main in DIDSA-UK/DIDSA-CAD) in DIDSA-VR: copy
docs/assembly-tree/vectors.json (version 6) unchanged to tests/fixtures/assembly_tree_vectors.json, and bring scripts/tree/occurrence_tree_model.gd
to it: file-first names with the Part's name in round brackets, the root "Rover (Part 1)", and the Origin folder with three default planes under
every part row in the World, Table PARTS and Room trees (read-only away from the table's part; the BUILD tab's live part unchanged). Update
tests/occurrence_tree_model.gd for version 6 and the tree tests that assert names; add a check that a part with no features opens to Origin.

Read first: DIDSA-VR's CLAUDE.md, then section 15 (the owner's answers 1 and 2, and E4) and spec sections 3, 7, 9 and 13 in DIDSA-CAD.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh godot and tools/setup_test_env.sh render (one piece per call), then source /opt/tools/env.sh.

Common rules:
- Branch from DIDSA-VR main. PR title "Tree E4: <summary>"; body as section 14.4 with "Chunk: E4".
- Run GODOT=$GODOT tests/ci.sh and tests/ci_render.sh before the PR; report the counts.
- Open the PR. Review it with /code-review high, giving an explicit target (the repo path /home/user/DIDSA-VR and the PR number, or
  origin/main...HEAD; "do not review DIDSA-CAD"). Check each finding's file is in your diff. Fix the important findings (a test each where it
  is a bug) in one commit, then /code-review medium on that commit and fix those.
- Put your 15.2 row and 15.3 items in the report (a VR chunk does not edit DIDSA-CAD's docs).
- Say what you could not verify. Never claim headset behaviour.
```
