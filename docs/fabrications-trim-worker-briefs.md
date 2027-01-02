# Fabrications trim: joints between frames: worker briefs

Scope and briefs in one document. Method: `docs/how-we-build.md`. The feature itself: `docs/fabrications-scope.md`. Line numbers are for DIDSA-CAD `c1111b1` and DIDSA-VR `782c541`.

**The report (owner, 1 Jan 2027):** "Where elements of a fabrication are created in separate fabrication features, there should be a method to trim overshooting members to create good joints."

**Why it happens.** Joints are worked out inside one fabrication (`find_meetings` sees only its own lines). A member of a second fabrication that ends on a member of the first runs on to that one's centre line, so the two bodies overlap by half a section. Nothing is trimmed, and no dot is shown to choose a joint.

## The plan

| # | What the user gets | When |
|---|---|---|
| 1 | **Join to other frames.** In the Fabrication panel: "Joins to" lists the frames earlier in the tree, each on or off. This frame's members are then cut back to those, by the same rules and with the same dots and pictures as inside one frame. A member that runs past one of them can have what sticks out cut off. The other frame is never changed | T1, T2, T4 |
| 2 | **Combine frames.** Two fabrications become one, so that every joint is possible between them, a mitre or a bend too | T3 |
| 3 | **Trim or extend one end to a picked member, face or plane,** for lines that do not meet at all | Not needed now: the owner's lines intersect (1 Jan 2027) |

**Why not the Subtract and Split that are there** (asked by the owner, tried 1 Jan 2027): a 50x50x3 tube less a crossing one of the same size gives **four** pieces: the wanted one, the stub beyond, and two slivers inside the other tube, since the tool is the hollow body and not its outside. Round tubes do the same; an I-section gives the wanted piece and the stub. Each has to be deleted by hand. And the cut list counts a member "as it is sawn" (`document/cut_list.py`, first lines): a later Subtract or Split changes neither its length nor its mass nor its end cuts. Both are right for holes and notches. The sketch's Trim works on lines in one sketch, and would end the line on the other's centre line, which T1 then cuts back properly.

**What is used again:** the cutting of a fabrication's own joints (`_cut_back` in `joints.py`, `_tool` and the `BRepAlgoAPI_Cut` in `build.py`), which cuts with the outside of the other section and gives the length, mass and end angles. T1 writes no new Boolean.

**Decided by the owner, 1 Jan 2027:**
- D1. New frames join the earlier ones by themselves. Frames in saved files stay as they are until it is turned on, so no old part changes shape.
- D2. Only the later frame is cut. The earlier one stays whole (otherwise each depends on the other). For a mitre between them: Combine.

## Progress

Base commits: DIDSA-CAD and DIDSA-VR `main` when T1 starts (write them here).

| Session | Work | Model, effort, why | Repos | Starts when | State, PR |
|---|---|---|---|---|---|
| **T1** | Backend: members of other frames count at joints | Strongest, high: geometry and a saved format | DIDSA-CAD | Now | |
| **T2** | Flutter: "Joins to" in the panel, and the dots | Mid-tier, high: follows patterns that are there | DIDSA-CAD | T1 merged | |
| **T3** | Combine frames, backend and Flutter | Strongest, high: it rewrites references; a mistake loses work | DIDSA-CAD | T2 merged (same files) | |
| **T4** | VR: both | Mid-tier, high | DIDSA-VR | T3 merged | |

Every session does both reviews: `/code-review high` on its PR, then `/code-review medium` on the commit that fixes what it found (`docs/how-we-build.md`, section 6).

## Reading as little as possible

The rules are in `docs/how-we-build.md`, section 8. For this plan:
- Do not read this document whole. Your start line prints the part you need.
- Read only the line ranges your brief gives. If a line has moved, `grep -n` the symbol and read as many lines from there.
- Files too big to read whole, besides those in `CLAUDE.md`: `docs/fabrications-worker-briefs.md` (19k tokens), `backend/app/document/schemas.py`, `backend/app/document/graph.py`, `backend/tests/test_fabrication_feature.py`, `backend/tests/test_fabrication_joints.py`.
- Tests: only your own while working. T2 and T4 leave the whole suite to CI; T1 and T3 run the core backend suite once at the end.

## Facts every worker needs

- A member is the body `<feature>#<member id>`. The member id comes from its sketch and line, so it does not depend on which fabrication has it.
- A meeting is a point where ends or lines come within `NEAR`. Its ends are tokens: `"<member>:a"`, `":b"`, `":on"`.
- `joints.py`, class `_Meeting`: bodies are finished one after the other, and a later one is cut back against those in `self.finished`. **A member of another frame is a body that is finished before any other.**
- An option of `joint-options` names its `ends`. Where three or four meet, a mitre can name only two of them (1 Jan 2027); a client sends such a choice with `withJoint(choice, at: ...)` / `with_joint(choice, at)`.
- `state` is stored in the file and sent whole with every change.

## Agreed between sessions

```
state.against: ["<id of an earlier fabrication>", ...]      # left out when empty, so that files and answers of other frames stay as they are
```

- **In an answer,** a joint where a member of another frame meets has one more field, `others: [{feature_id, member_id, section, start, end}]`. Its `ends` name only members of this frame, so a joint may have a single end; `others` is left out when empty. `joint-options` bodies of the others have `other: true`.
- **A choice** (`joints`) names only ends of this frame. With `against` it may name one end alone; without `others` at that corner, a choice of one end does nothing.
- **Kinds** where an end of this frame meets only others: `flat`, `cope`, `open`; never `mitre` or `bend` with a member of another frame. With two or more own ends there, also `mitre` and `through` between those; all of them are cut back against the others, but for `open`.
- **A member of this frame that passes an other** (its `":on"` end): `through`, left whole (the usual way), or `trim`: cut back to the other, and the part beyond left out. A `trim` choice has one more field, `keep`: `"a"` or `"b"`, the end of the line whose side stays; `joint-options` offers both, the longer side first. It is never done by itself: a beam may be meant to run on.
- **The usual way** there, for an end: as an end on a member (`flat` where it meets a flat face, else `cope`).
- **Warnings:** `frame_lost` when a frame in `against` is gone or comes later now. The frame is then made without it.
- **Refused in `PUT` and `POST`:** 422 `not_an_earlier_frame`, for one that is later in the tree, itself, or no fabrication; not for one that was stored already.
- `api_features`: `fabrications.against` (T1), `fabrications.combine` (T3).

## Brief T1. Backend: members of other frames count at joints

**Goal.** With `against` set, ends of this frame are cut back to members of the named frames. **Not this job:** any app, Combine, lines that do not meet.

**Read:** `docs/fabrications-scope.md` section 4, its first 12 points. Then:

| File | Lines | What |
|---|---|---|
| `backend/app/fabrication/joints.py` | 600 to 806 | `_possible`, `_settle`, `_default`, `_Meeting` |
| `backend/app/fabrication/layout.py` | 24 to 200, 355 to 413, 428 to 543 | `JointChoice`, `_LayingOut.run`, `_settle`, `_pieces`, `_answer` |
| `backend/app/fabrication/meetings.py` | all (91) | `find_meetings` |
| `backend/app/fabrication/options.py` | 35 to 140 | `joint_options`, `_mitres_of_two`, `_corner` |
| `backend/app/fabrication/state.py` | 70 to 175, 262 to 286 | `FabricationState`, `state_to_dict`, `state_from_dict`, `_joint` |
| `backend/app/document/fabrication.py` | 358 to 400, 456 to 500 | `_built`, `made_frame`, `add_members_to_bodies`, `deleted_with` |
| `backend/app/document/graph.py` | 799 to 810 | `_fabrication_dependencies` |
| `backend/app/document/fabrication_routes.py` | 87 to 320 | The routes |

**Build**

1. First, by hand in a scratch script: a post as a `_Work` with cuts of its own, put in `finished` before one rail end is settled. Try tube on tube, channel on channel, and a rail that lands on the post's own mitred end. If the cuts are wrong there, stop and tell the owner.
2. `FabricationState.against: tuple[str, ...] = ()`, to and from a dict, left out when empty. An old file must be written back as it was.
3. A frame says how each member lies: its line, `Frame`, outline and finished cuts at both ends (`PieceSpec` has them; a bent piece as its `BentCope`).
4. `lay_out(lines, choices, gap, others=())`. `find_meetings` is given both lists; a meeting with no member of this frame is dropped. Others get no piece, no note and no joint of their own.
5. In `_Meeting.run` the others go into `self.finished` first, with their cuts. A member of this frame that **passes** an other is left whole, unless `trim` is chosen: then it is made as an end that meets the other, on the side of `keep`, and what lies beyond gets no body, no joint and no place in the cut list. Its member id stays. With `trim` chosen at two places the part between them stays.
6. Kinds and defaults as in "Agreed". `choice_for` asks for two ends at least; one is enough where others meet.
7. `made_frame` finds the others from `state.against`. The key in `_built` must hold their lines **and cuts**, or a change of the first frame leaves the second as it was.
8. `_fabrication_dependencies` counts `against`, so that the second frame is rebuilt and cannot make a ring. **In `deleted_with` it must not count:** when the first frame is deleted, the second stays and says `frame_lost`.
9. Rolling back: when the other frame is rolled back or hidden, decide which by what the tree does for a body edge as a source, and write it in the scope.
10. Routes, schemas and `api_features`.

**Tests** (`backend/tests/test_fabrication_against.py`): a rail from a second frame onto a post of the first, flat, and onto a round post, coped: volume and length as in one frame, and no overlap between the bodies; a rail onto a corner that the first frame mitres; two rails of the second frame at one post; the first frame's section changed: the second follows; its frame deleted: `frame_lost`, and the members stay; one end chosen `open`; a tube that runs 150 mm past a post: whole at first, and with `trim` one body, as long and heavy as if its line had ended on the post, for either `keep`; the same between two posts; the cut list gives the trimmed length and mass; `not_an_earlier_frame`; an old file saved again is the same; `joint_options` with an other in the picture.

**Done when** two frames made on one 3D sketch have the same volumes as one frame with the same ends cut back, and the core suite passes.

## Brief T2. Flutter: "Joins to"

**Goal.** Turn joining on and off, see and change the joints. **Not this job:** Combine.

| File | Lines | What |
|---|---|---|
| `client/lib/fabrication/fabrication_state.dart` | 255 to 300, 410 to 460 | `_with`, `choiceFor`, `withJoint`, `withChanges` |
| `client/lib/fabrication/fabrication_panel.dart` | all (256) | Where "Joins to" goes |
| `client/lib/fabrication/joint_words.dart` | 25 to 170 | `FrameLayout`: names, and which joints are alike |
| `client/lib/fabrication/joint_card.dart` | 100 to 200 | `_load`, `_now`, `_take`, `_asChoice` |
| `client/lib/viewport3d/part_screen.dart` | `_openFabrication`, `_fabricationDots` | Opening a frame; the dots |

**Build**

1. `FabricationState.against` and `withAgainst`. It must outlive every `_with` and `withChanges`, and be covered by Undo.
2. In the panel, "Joins to: 2 frames" opens the list of earlier fabrications by name, each with a switch. Shown only when there are some and the server lists `fabrications.against`.
3. A new fabrication starts with all earlier ones on (D1). One that is edited keeps what it has.
4. `trim` with its two pictures, "Cut off this side".
5. Joints with one end: the title ("Joint with Fabrication 1"), the dot, the words, and `choiceFor` with one end.
6. In the pictures, members of another frame are grey, and their key says which frame they are from.
7. `like()` may only match joints whose `others` are alike too.
8. `frame_lost` gets words and a button "Forget it".

**Tests** in `client/test/fabrication/`: the switch and Undo; an old server shows nothing; a joint with one end: open, choose, "The usual way"; a state with `against` keeps it through a change from another device.

**Done when** the live test (`client/test/live/fabrication_live_test.dart`) has a second frame that is cut back to the first.

## Brief T3. Combine frames

**Goal.** `POST /document/parts/{part_id}/fabrication-features/{id}/combine {with: [ids], dry_run}`: the members, sections and joint choices of the others go into `{id}`, and the others are deleted. In the app: in the menu of a fabrication, and in the panel under "Joins to".

**Read:** `state.py` as in T1; `backend/app/document/remint_identity.py` (all) for how ids are replaced everywhere; `iter_subshape_refs` and `find_refs` (`grep -n`); `deleted_with`.

**Build**

1. Put the states together: section keys renamed where they clash, equal sections made one; a line that both have: the later frame wins; `against` without the frames that went in.
2. A joint of a frame with another `gap` keeps its own, written into its choice. Corners without a choice take the gap of `{id}`; the answer says how many that changes.
3. **Every reference to a body `<old>#<member>` becomes `<id>#<member>`:** planes on faces, cuts' targets, external references of sketches, materials and names given to bodies, hidden ids, cut list choices. Read the part before and after, and refuse (422 `combine_failed`, with what) if anything that resolved no longer does.
4. Refuse (422 `combine_in_between`, with names) when a feature between the two frames is made on one of them and a line of the other is made on that feature: there is no order that works.
5. `dry_run` gives the same answer and changes nothing; the app shows what will change and asks. A deleted feature has no Undo, so the app says that too.

**Tests:** the owner's file of 1 Jan 2027 has the case that matters: a sketch on the face of a member, and a cut through that member. Build the same in a test, with a second frame, combine either way round, and compare every later body's volume. Materials and names are kept. Save, open, and combine again.

**Done when** nothing that was made on a member of either frame is lost.

## Brief T4. VR

**Goal.** What T2 and T3 do, on the design table. **Read:** the PRs of T2 and T3 (their descriptions), then `scripts/design_table/fabrication/frame_state.gd` 400 to 445, `joint_card.gd` (all), `frame_layout.gd` 95 to 170, and the panel rows in `table_frame.gd` (`grep -n "func rows"`).

**Build:** `against` kept through `_with` and changes; "Joins to" as rows that turn on and off; joints with one end; `trim`; members of another frame grey in the small models (`corner_models.gd`); Combine with a second press to confirm. A guest sees the result as any other change. **Tests:** `tests/fabrication_logic.gd`, `tests/design_table_fabrication.gd`.

**Done when** both tests cover each of these, and the PR says that no headset was used.

## Not yet briefed

- **Trim or extend an end to a picked member, face or plane,** where the lines do not meet. Not needed now: the owner's lines intersect. Likely `trims: [{end, to, kind, gap}]` in the state, made with the plane and cope of `_cut_back`.
- **Cutting off a stub inside one frame:** where two lines of one frame cross, the piece beyond the crossing stays as a member of its own. `trim` of T1 is likely to do for it too.

## Hand-over

Nothing is started.

## Whole-plan review
