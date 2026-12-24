# Assembly tree: endpoint and client rules (spec)

The contract of the assembly tree overhaul (`docs/assembly-tree-overhaul-scope.md`, section 9.2). It is fixed once A1 merges:
a change is made by the manager, in this file, the vectors and both clients at once.

Contents: 1. the endpoint; 2. cost and `status`; 3. display names; 4. grouping repeats; 5. the state slot; 6. problem counts;
7. visible rows; 8. row keys and reveal; 9. the vectors; 10. where the clients differed and what was chosen; 11. the filter;
12. remembered open rows; 13. the live part (the build tree); 14. a folder per assembly level; 15. user folders; 16. moving an occurrence
(calls only, no rows or vectors). Sections 11 to 13 came with Phase
B's first chunk (B1) and only added: sections 1 to 10 stayed as they were, except the new row kinds in section 7, the new keys in
section 8 and the version in section 9. Section 14 came with Phase C's first chunk (C1, vectors version 3) and **changes** what
was there: every open assembly row lists its own Mates and Patterns folders (not only the root), an open assembly row's mates
bubble moves to its Mates folder, mate and pattern items are rows (a held mate reads amber), the filter lists a folder holding a match, and `:mates` is a
token. Sections 6, 7, 8, 11, 12 and 13 say so where they are affected. The endpoint (section 1) did not change.

Version 4 (vectors version 4, tree overhaul scope 13.2, X6; both decided by the owner on 1 Dec 2026) changes two rules and adds no
endpoint field: **section 3**'s last paragraph (the root row's name can carry the document's name: `Rover <Part 1>`) and
**section 13** (the live row's first child is a new **Origin** folder holding the three default planes; Planes holds only the
plane features and is listed only when there are some). Sections 7, 8, 9 and 12 say so where they are affected.

Version 5 (vectors version 5, tree overhaul scope 14.2, D1; decided by the owner on 2 Dec 2026) adds **one endpoint field** and two row
kinds: **user folders** (section 15, new; the tree answer's `folders` on the root and every assembly node, section 1; a `folder` row)
and the live part's **rollback bar** (section 13; a `rollback_bar` row). Sections 4, 6, 7, 8, 11 and 12 say so where they are affected.
No earlier rule changes; the only expected rows that move are the live part's, which now list the bar (section 9).

Version 7 (vectors version 7, `docs/origin-scope.md` section 6, O3a; owner decisions D1-D6 of 8 Dec 2026) adds no endpoint field and
two row kinds: the **Origin folder** (section 13) holds the origin point (`origin_point`) and the three axes (`origin_axis`) before the three
default planes, and the live input `default_planes_hidden` is renamed **`origin_items_hidden`** (all seven items). A client rule for
pickers (section 13, D5) is written down; it has no vectors. Sections 7, 8, 9, 11, 12 and 13 say so where they are affected.

Words used below: a **node** is one placed occurrence in the response; a **row** is one line a client draws; **siblings** are
the occurrences one Part places, in the Part's order. "Unsaved" is client state: the backend never reports it.

## 1. `GET /parts/{part_id}/assembly-tree`

The whole hierarchy below one Part in one call. No geometry. Usual auth (`X-API-Key`) and session headers.

**Query parameters**

| Name | Default | Range | Meaning |
|---|---|---|---|
| `status` | `false` | bool | Also report constraint and mate status (section 2). Without it every status field is `null` |
| `max_depth` | 32 | 1..32 | Levels walked below the root; a node at this depth is not opened (`truncated`) |
| `max_nodes` | 10000 | 1..10000 | Occurrence nodes listed; the walk stops after this many (depth first, in order) |

A part id that does not exist is a 404; a value out of range is a 422.

**Response** (`AssemblyTreeResponse`, the root Part):

| Field | Type | Meaning |
|---|---|---|
| `part_id` | string | The root Part's id |
| `part_name` | string | The root Part's own name |
| `kind` | `"assembly"` / `"part"` | `assembly` when it places anything |
| `feature_count` | int | How many Features the root Part has |
| `status_included` | bool | Whether the call was made with `status=true` |
| `mates`, `patterns`, `problems` | object / null | As on an assembly node (below); `null` when `kind` is `part` |
| `folders` | folder[] | The root's own level's user folders (section 15); `[]` when `kind` is `part` (version 5) |
| `children` | node[] | The root's occurrences, in order |
| `truncated` | bool | The node cap stopped the walk among the root's own children |
| `node_count` | int | Occurrence nodes listed (the root is not one) |
| `max_depth`, `max_nodes` | int | The caps used |
| `truncated_depth`, `truncated_nodes` | bool | A cap was hit somewhere: the tree is incomplete, and problem counts cover only what is listed |
| `status_failed` | bool | The root's own level: as on a node (section 2) |
| `status_incomplete` | bool | With `status`: some level anywhere has `status_failed` (section 2). Always false without `status` |

**Node** (`AssemblyTreeNode`, one placed occurrence; every field is always present):

| Field | Type | Meaning |
|---|---|---|
| `occurrence_id` | string | The occurrence's id within its parent Part (the same id under every placement of that parent) |
| `path` | string[] | Occurrence ids from the root's children down to this node. Unique in the tree |
| `external_ref` | string / null | The placed file, as stored (`parts/<x>.didsa`) |
| `ref_part_id` | string / null | The placed file's root Part id, known even while missing (`/occurrences`' `ref_part_id`) |
| `resolved_part_id` | string / null | The loaded Part it places (session-local id); `null` = missing |
| `part_name` | string / null | That Part's own name; `null` when missing |
| `name_override` | string / null | The name the user gave this placement |
| `kind` | `"assembly"` / `"part"` / `"missing"` | `missing`: no loaded Part; `assembly`: the Part places occurrences; else `part` |
| `fixed`, `hidden`, `suppressed` | bool | The occurrence's own flags (not inherited) |
| `color` | string / null | The occurrence's legacy colour override (`#RRGGBB`) |
| `constraint` | object / null | See below; `null` without `status`, and for an occurrence `constraint-status` leaves out |
| `feature_count` | int / null | Features of the placed Part (whether a part row gets a chevron); `null` when missing |
| `placements` | int / null | How many nodes in this whole response place the same Part (suppressed ones included): "used N x". `null` when missing |
| `cycle` | bool | The Part is already open above this node (placed inside itself): no children, see section 5 |
| `truncated` | bool | The walk did not list (all of) this node's children because of a cap |
| `status_failed` | bool | With `status`: this assembly level's status could not be computed (section 2). Always false without `status` and on non-assembly nodes |
| `mates`, `patterns`, `problems` | object / null | On assembly nodes that were walked; `null` on parts, missing, cycle and depth-truncated nodes |
| `folders` | folder[] | The placed Part's user folders (section 15) on assembly nodes that were walked; `[]` on parts, missing, cycle and depth-truncated nodes (version 5) |
| `children` | node[] | The placed Part's occurrences, in order (empty for parts, missing, cycle, depth-truncated) |

`constraint` (`AssemblyTreeConstraint`): what `GET /parts/{parent}/constraint-status` says about this occurrence within its
parent Part, plus the parent's mates touching it.

| Field | Meaning |
|---|---|
| `status` | `fixed` / `fully_constrained` / `under_constrained` / `over_constrained` |
| `dof` | Its own remaining degrees of freedom (0 for fixed / fully constrained) |
| `rigid_set` | The rigid set it moves with (the set lead's occurrence id), or `null` |
| `broken_mates` | Unsuppressed mates of the parent touching it (by the mate's top-level occurrences) whose status is `broken`, leaving out mates that also touch a suppressed occurrence |
| `near_mates` | ... whose status is `near` |

`free_motions` from `constraint-status` are not included.

`mates` (`AssemblyTreeMates`, one assembly level's own mates): `count`, `suppressed`, and with `status` also `broken`, `near`
(the `/mates` listing's `status`), `held` (its `held`) and `lost` (mates with `lost_references`); those four are `null`
without `status`, and leave out every mate touching a suppressed occurrence of this level (`count` and `suppressed` count
every mate).

`patterns` (`AssemblyTreePatterns`): `count`, `suppressed`. Pattern copies are not nodes.

`folders` (`AssemblyTreeFolder[]`, version 5): one level's user folders, in the folder order, each `{id, name, occurrence_ids}`:
`occurrence_ids` are ids of that level's own occurrences (its children's `occurrence_id`s), in the Part's occurrence order, each id in
one folder at most; an id that is no longer among the Part's occurrences is left out (so a folder can be empty: `[]`). A Part placed
twice answers the same folders under both nodes. Section 15 says what a client draws.

`problems` (`AssemblyTreeProblems`, rolled up over this assembly's subtree, section 6): `missing`, `cycles`, and with
`status` also `broken`, `over_constrained`, `near` (`null` without it).

Every placement is its own node with its own subtree: a sub-assembly placed twice appears twice, with distinct `path`s and
the same `occurrence_id`s below it. A suppressed occurrence is listed, with its subtree.

## 2. Cost and `status`

**`status` is off by default.** A client asks for the structure first (fast at any size) and for `status=true` once the
model has loaded (the viewport's `assembly-mesh` fetch builds the same bodies), or in the background, and merges the answer
(section 8).

**Read-only.** The call never changes the document. (`GET /mates` writes re-found mate reference indices and adopted
signatures back; this call checks the references the same way but writes nothing, so its status is what `/mates` would
report.)

**A level that fails.** Status is computed per distinct assembly Part. If that raises for one Part, the server logs it and
every node of that Part (each placement, and the root when it is that Part) has `status_failed: true`, and
`status_incomplete` is true on the response. On such a node: `mates.broken` / `near` / `held` / `lost` are `null`; its
children's `constraint` is `null`; it adds 0 of its own to `problems` (counts from the levels below it still roll up).
The node's own `constraint` belongs to its parent's level and is unaffected. The other levels are filled in as usual. So:

| `status_included` | `status_failed` | Meaning of a `null` status field on that level |
|---|---|---|
| false | false | Status was not requested |
| true | true | Status was requested and failed for this level (show "status unavailable", do not show it as healthy) |
| true | false | Requested and computed: a `null` `constraint` is an occurrence `constraint-status` leaves out |

Measured on this repo's dev container (4 vCPU Xeon 2.1 GHz, one process, `tests/bench_assembly_tree.py`; CI and the Pi will differ):

| Tree | Occurrences | No `status` | `status=true`, cold | `status=true`, warm | Size (no status / status) |
|---|---|---|---|---|---|
| Gear-train demo (DIDSA-VR `demo/assemblies/gear_train`, 18 mates) | 9 | 5 ms (3 ms warm) | 5,863 ms | 47 ms | 6 / 6 kB |
| ... after an `assembly-mesh` fetch | 9 | 5 ms | 88 ms | 37 ms | |
| The demo placed 222 times under one root | 2,220 | 72-74 ms | 6,594 ms | 527 ms | 1,310 / 1,501 kB |
| 40 sub-assemblies x 49 distinct parts, no mates | 2,000 | 42-175 ms | 990 ms | 1,036 ms | 944 / 1,127 kB |

- The cold `status` time is building the placed Parts' bodies (OCCT), which the first `assembly-mesh` fetch pays as well.
- Status is computed once per distinct assembly Part, not per placement. One body cache is shared by every level's mate
  checks, and the constraint analysis skips free motions (`constraint_report(..., free_motions=False)`), which took the
  distinct-parts tree from 1.6 s to 1.0 s warm.
- What is left on wide levels is `constraint_report`'s own per-occurrence cost (a group model per unmated occurrence; its
  cache key is built from the whole level each time), about 0.5 ms per occurrence: the same as `constraint-status` costs
  today. Not changed here.
- Being read-only costs the demo about 20 ms warm: references a `/mates` call would have signed once are checked again on
  every call until something saves them.
- Without `status`, a typical tree is well under the 300 ms target at any size measured. With it, a typical tree (the demo) is
  under 300 ms once the viewport has loaded, but a 2,000-occurrence tree is not, hence the default.

## 3. Display names

For each node, among its siblings:

1. **Base name**, the first that applies (version 6: the file before the Part's name; owner, 5 Dec 2026, scope section 15 answer 1):
   1. `name_override`, when it has a non-space character (shown as stored);
   2. the file name: the last `/` segment of `external_ref` without its last extension (`lib/v1.2/clip.step.didsa` ->
      `clip.step`; a leading dot is not an extension: `.washer`), unless it looks generated. **When `part_name` does not look
      generated and differs from the file name (both trimmed, compared ignoring case), the Part's name follows in round
      brackets:** `<file> (<part_name>)`, the Part's name trimmed: a Part saved as `bracket.didsa` and named `Mount plate` is
      `bracket (Mount plate)`; one named `Bracket` is `bracket`. A new Part and Rename file... keep the Part's name equal to the
      file's, so most rows show one name;
   3. `part_name`, unless it looks generated (a file name that looks generated, or no file);
   4. `Component N`, N = the node's 1-based place among all its siblings.

   A client that moved a Part's file during the session (Rename file... moves it on Save; the backend's `external_ref` is not
   changed) names that Part's placements by the moved file, so the row reads the new name alone; the vectors have no such input.

   Until version 6 the order was override, `part_name`, file name, `Component N`, so a placement renamed with plain Rename and a
   copy that was not could show the Part's name and the file name side by side (device check D-16). Plain Rename on a saved Part
   placed more than once still names the placement (rule 1.1, shown alone and not numbered); Rename file... still sets the Part's
   name to the file's.
2. **Looks generated**: empty or only spaces; a UUID with or without dashes; or 16+ hex digits with an optional 1-6 letter
   prefix and `-` / `_` (`part-3f2a...`, `occ_ab12...`). Regexes: `^[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}$`
   and `^(?:[A-Za-z]{1,6}[-_])?[0-9a-fA-F]{16,}$`, on the trimmed name.
3. **Instance groups and numbers**: siblings without a name override that place the same Part (`resolved_part_id`), or,
   when missing, the same `external_ref`, form one instance group (the **instance key**). The whole group takes one base
   name (version 6): the file name of the **first member, in sibling order, whose file name does not look generated**, with the
   Part's name in round brackets as rule 1.2 says (so one Part named `Arm` placed through `parts/left_arm.didsa` and
   `parts/arm_copy.didsa` is `left_arm (Arm)` throughout, a member placed through a generated file name included); with no
   such member, the Part's name unless it looks generated. (Before version 6 the Part's name came first.) A group with neither has no instance
   key: its members are each `Component N` (rule 1.4) and are neither numbered nor grouped. When a group has two or more
   members, each is named `Base <n>`, n = 1, 2, ... in sibling order: the number comes after the bracket,
   `bracket (Mount plate) <2>`. A renamed placement is never numbered and is not
   counted. One placement keeps the plain base name. Two different Parts with the same name are not numbered.
4. Numbers are display-time only: they renumber after a delete.

**The root row's name** (version 4). The client may pass one more input, `document_name`: the file the document was opened from or
saved as, without its extension, as the client's title shows it. It is passed **only for a tree rooted at the document's root
Part**; a tree rooted elsewhere (Edit Alone's tree, rooted at the target's Part; the focus-rooted fallback; DIDSA-VR's room tree;
a part opened from inside an assembly) gets none, so the answer needs no new field. Trimmed, with `p` = `part_name` (trimmed too):

1. no `document_name` (absent, empty or only spaces): the root row's name is `p`, as before version 4;
2. else `p` looks generated (rule 2), or `p` and `document_name` are the same (compared trimmed, ignoring case): `document_name`
   alone (trimmed);
3. else `<document_name> (<p>)`, e.g. `Rover (Part 1)`: the same form as rule 1.2's rows (version 6; versions 4 and 5 had
   `Rover <Part 1>`).

The angle brackets are the instance numbers' alone (`bolt <2>`, `bracket (Mount plate) <2>`). Only the label changes: the root row's key (`""`), state and every other field are as before, and the root never matches a
filter, so the document's name finds nothing. (Not chosen: Save As renaming the root Part.) Group rows and folders: sections 4 and 7.

## 4. Grouping repeats

**On by default**, with a switch to turn it off (the owner, 20 Nov; where the switch lives and how it is saved is each
client's). With grouping on, at each level:

- Siblings that share an instance key (section 3, rule 3) **and number 4 or more** become one **group row**, placed where the
  first of them is. The rest of them are not listed at the level.
- Label: `<base> x<n>` (ASCII `x`, a space before it): `Bolt M4 x4`.
- Open, a group lists its members under it (depth + 1), in sibling order, with their instance names (`Bolt M4 <1>` ...).
- The group's state slot is the most severe state among its unsuppressed members (all suppressed: among all of them).
  `hidden` when every member is hidden, `suppressed` when every member is.
- Collapsed, its bubble counts its unsuppressed members' own rows and everything below them (section 6).

With grouping off there are no group rows; the names are the same.

**User folders** (section 15, version 5): grouping runs inside each user folder and among the level's loose children (those in no
folder) separately, so a group never spans a folder's edge; the 4-or-more count is taken within each. Names and numbers (section 3) stay
the whole level's: a bolt keeps `Bolt M4 <5>` whatever folder it is in. A group inside a folder keeps the key above (its level's key,
`#group:` and its first member's id).

## 5. The state slot

One state per row, the most severe that applies, in this order:

| State | When | Suggested look |
|---|---|---|
| `missing` | `kind` is `missing` | red link-off / warning |
| `cycle` | `cycle` is true | red warning |
| `broken` | `constraint.broken_mates > 0` | red warning |
| `over_constrained` | `constraint.status` is `over_constrained` and `near_mates == 0` | red warning |
| `near` | `constraint.status` is `over_constrained` and `near_mates > 0` (and no broken mate) | amber warning |
| `unsaved` | the client has unsaved changes to the Part (`resolved_part_id`) | the unsaved dot |
| `under_constrained` | `constraint.status` is `under_constrained` | open lock (tooltip: `dof`) |
| `fixed` | `constraint.status` is `fixed`, or `constraint` is `null` and `fixed` is true | pin |
| `fully_constrained` | `constraint.status` is `fully_constrained` | lock |
| `none` | nothing of the above | nothing |

- The root row: `unsaved` when the root Part is unsaved, else `none`. Feature and folder rows: `none` (a **user** folder's state is
  its members', as a group row's: section 15). The rollback bar (section 13): `none`.
- Without `status`, only `missing`, `cycle`, `unsaved`, `fixed` (the flag) and `none` can occur.
- `hidden` and `suppressed` are not states: a hidden row shows the eye-off icon, a suppressed row is drawn dimmed.

## 6. Problem counts

**Backend roll-up** (`problems` on every walked assembly node and the root): over the assembly's subtree, every level below and
including its own:

- `missing`: rows in state `missing`; `cycles`: rows in state `cycle`;
- `over_constrained`: rows in state `over_constrained` (a row whose state is `broken` or `near` is not counted: its mates are);
- `broken`, `near`: mates with that status, at this level and every level below, leaving out mates that touch a suppressed
  occurrence of their level.

Counted once per placement (a sub-assembly placed twice counts twice). A suppressed occurrence adds nothing (neither its own
row nor its subtree) to the counts above it; its own `problems` are still filled in. Under a cap, counts cover what is listed.

**Bubble** (one per row, at most): from three numbers,

- `error` = `missing + cycles + broken + over_constrained` (a `null` counts as 0),
- `warning` = `near`,
- `unsaved` = rows below (not suppressed, not under a suppressed row, not missing) whose Part the client has unsaved,

the row shows `{"level": "error", "count": error}` if `error > 0`, else `warning`, else `unsaved`, else no bubble. Which
numbers a row uses:

| Row | Bubble from |
|---|---|
| A collapsed occurrence row that can open | its `problems` + unsaved rows below it |
| An open occurrence row whose Mates folder is listed (section 14) | none: its level's mates are on the folder, not shown twice |
| An open occurrence row whose Mates folder is not listed (it has no mates, or a filter leaves the folder out) | its own level's mates only: `error` = `mates.broken`, `warning` = `mates.near` (its children show their own; so a broken mate never vanishes under a filter) |
| A collapsed group | each unsuppressed member: its own row (1 error if its state is `missing`, `cycle` or `over_constrained`; 1 unsaved if unsaved) plus its `problems` and unsaved rows below it |
| An open group | none |
| A user folder (section 15), collapsed / open | as a collapsed / open group, over its members (an empty folder: none) |
| A Mates folder, of any level (section 14) | that level's mates: `error` = `mates.broken`, `warning` = `mates.near` |
| The root, rows that cannot open, features, Patterns folders, mate and pattern items, the rollback bar | none |

Until version 3 (C1) every open occurrence row showed its own level's mates, and only the root had a Mates folder.

## 7. Visible rows

The flat list a client draws, top to bottom, for a set of **open keys** (section 8), the grouping switch, the set of unsaved
Part ids, the features the client has fetched (per row key, `[{id, label}]`, labels named by the client's feature naming) and the
mate and pattern items it has fetched (per folder key, section 14).

1. **The root row** (key `""`, depth 0, kind `root`): always first and always open; it does not collapse. Its label is section 3's root name.
2. **The root's children** at depth 1, as section 4 lists them (occurrence rows and group rows), with the root's user folders among
   them (section 15, version 5).
3. Under an **open occurrence row**: its children at depth + 1, then (an assembly row) its Mates and Patterns folders at depth + 1
   (section 14), then its features (when fetched) at depth + 1. The **live** row (section 13) lists its Origin folder first, before its
   children (version 4). **Version 6:** every open `part` row, live or not, lists its **Origin folder first** (section 13: key
   `<row key>#origin`, its three default planes; version 7: its origin point, three axes and three default planes), then its features.
4. Under an **open group row**: its members at depth + 1, each followed by its own rows when it is open.
5. After the root's children: the **Mates** folder (if `mates.count > 0`), then **Patterns** (if `patterns.count > 0`), at
   depth 1; then the root's own features, at depth 1 (a Part opened on its own: the root row and its features). This is section
   14's rule at the root.
6. A row **can open** (`expandable`) when: a `part` row always (version 6: its Origin folder; a new component with no features opens to
   it); another occurrence row (an assembly) when it is the live row, or has children or `feature_count > 0`; a group or
   folder always, except a user folder with no members (section 15). Version 5: an occurrence row whose node has `folders` can open too
   (a level the node cap cut, with no children listed and no features, still opens onto its folders). The root, missing rows, features, mate and pattern items, and cycle / truncated nodes with no children and no
   features cannot. An open key on a row that cannot open is ignored (`open` is false).
7. An open part row whose features are not fetched yet lists its Origin folder and nothing else under it (a client may show progress on
   the row). The Origin needs no fetch.
8. An open Mates or Patterns folder lists its level's items (kind `mate` / `pattern`) at depth + 1, from what the client fetched
   (section 14); an open folder whose items are not fetched lists nothing under it. (Before version 3 the folders' contents were
   not rows of this model, and only the root had folders.)

Each row: `key`, `kind` (`root` / `assembly` / `part` / `missing` / `group` / `feature` / `mates_folder` / `patterns_folder` /
`mate` / `pattern` (section 14) / `folder` (a user folder, section 15; version 5); and, only with a live part (section 13),
`origin_folder` / `bodies_folder` / `planes_folder` / `surfaces_folder` / `curves_folder` / `body` / `surface` / `curve` /
`default_plane` / `rollback_bar` (version 5); since version 6 `origin_folder` and `default_plane` also under any open part row; version 7
`origin_point` / `origin_axis`, in the Origin folder beside `default_plane`),
`depth`, `label`, `state` (an item row's is section 14's item state), `bubble` (`{level, count}` or `null`), `expandable`, `open`,
`count` (members of a group or of a user folder, a Mates folder's `mates.count`, a Patterns folder's `patterns.count`, a live folder's items, else
`null`), `path` (the node's `path` for occurrence rows, `[]` for the root, else `null`), `hidden`, `suppressed` (an item's own
`suppressed`). A client maps an occurrence row back to its node by `path` for everything else (`dof`, `rigid_set`, `color`,
`placements`...).

**Default open state:** only the root is open (rows below the first level start collapsed). Remembering open rows per
document is Phase B.

## 8. Row keys and reveal

| Row | Key | Example |
|---|---|---|
| Root | `""` | |
| Occurrence | its `path` joined with `/` | `mast/arm/head` |
| Group | the parent's key, `/` (omitted at the root), `#group:` and the first member's `occurrence_id` | `wheel_l/#group:b1`, `#group:s1` |
| Feature | the owning row's key, `#feature:` and the feature id | `mast/arm/head/lens#feature:f2`, `#feature:f1` |
| Folder | the owning row's key and `#mates` / `#patterns` (the root's, or an open assembly occurrence's: section 14) | `#mates`, `mast/arm#mates`, `wheel_l#patterns` |
| Mate or pattern item (section 14) | the folder's key, `#item:` and the mate's or pattern's id | `mast/arm#mates#item:m3`, `#patterns#item:p1` |
| User folder (section 15, version 5) | the level's row key, `#folder:` and the folder's id (the root's `#folder:<id>`) | `#folder:f1`, `wheel_l#folder:f2` |
| Rollback bar (section 13, version 5) | the live row's key `K` and `#rollback` | `#rollback`, `mast/arm/head#rollback` |
| Live part's folders and items (section 13) | the live row's key `K` and `#origin` / `#bodies` / `#planes` / `#surfaces` / `#curves`; `K#body:<id>`, `K#surface:<id>`, `K#curve:<id>`; `K#plane:xy` / `xz` / `yz` (in Origin; unchanged by version 4; version 6: `K` is also any part row's key, for its Origin); `K#plane:feature:<feature id>` (in Planes); version 7: `K#point:origin` (the origin point) and `K#axis:x` / `y` / `z` (the axes), in Origin | `mast/arm/head#origin`, `mast/arm/head#bodies`, `#plane:xy`, `#plane:feature:f3`, `#body:b1`, `#point:origin`, `m1#axis:z` |

`#point:` and `#axis:` (version 7) are prefixes of their own, so they cannot collide with `#plane:` keys or with the folder's `#origin`
(no key starts `K#origin:`).
The ids the backend and both clients make never contain `#` or `/` (the backend's uuid4, VR's `occ_<hex>`; the contract is only that property, not the format), and pattern copies use `#pattern:`, so keys do not collide.
The backend does not check an id it is given (`POST /parts/{id}/occurrences`, `POST /parts/{id}/add-component`, whose
`occurrence_id` is taken as given, and `import_native`, which takes ids as written), so a hand-edited `.didsa` can still carry a `#` or a `/`. Keys can then collide
(`/` joins path ids: `a/b` at the root and the child `b` of `a` are one key; `#` is the separator of group, feature, folder and
item keys), and the rows, filter, reveal and restore results for those rows are undefined. A client must not crash on one: it treats the
key as it is. Keys use stored ids only
(occurrence and feature ids are kept in the file), so they survive a refresh and a reopen; `resolved_part_id` is
session-local and is never part of a key.

**Reveal** (a viewport pick, "expand to selection"): to list the row at `path`, open each ancestor occurrence (`path[:1]`,
`path[:2]`, ... `path[:-1]`) and, with grouping on, the group row any of the path's nodes sits in (before that node). Order:
for each level, the group (if any), then the ancestor. Nothing is needed for a top-level row that is not in a group.
**Version 5:** the user folder a path's node sits in (section 15) is opened too, before its group: for each level, the folder (if any),
the group inside it or among the loose children (if any), then the ancestor.

**Refresh:** keep the open keys and the selection (a key or path) across a new response; drop keys whose rows no longer exist.
A group key changes when its first member is deleted; the group then starts collapsed.

## 9. The vectors

`docs/assembly-tree/vectors.json`, generated by `tools/assembly_tree_vectors/generate.py` from the reference implementation
`tools/assembly_tree_vectors/reference.py` (never edit it by hand; `test_reference.py` fails when the file differs from
what the generator writes; CI: `.github/workflows/assembly-tree-vectors.yml`). Flutter reads it from
`../docs/assembly-tree/vectors.json`; DIDSA-VR copies it unchanged to `tests/fixtures/assembly_tree_vectors.json`.

- `version`: 7 (version 1 had the `rows` and `reveal` cases only, the first 36 cases; version 2 added sections 11 to 13; version 3
  adds section 14 and changes the expected rows of the earlier cases whose open rows include an assembly with mates or patterns;
  version 4 adds the root row's name and the Origin folder, and changes the expected rows of the live-part cases: those that list the
  live row's folders, its default planes or a stored `#planes` key; version 5 adds user folders (section 15) and the rollback bar
  (section 13), and changes the expected rows of the live-part cases whose live row is open and has a feature: they list the bar; version 6 names rows by their file first, the Part's name in round brackets (section 3), and opens every part row
  onto its Origin folder (sections 7 and 13); version 7 puts the origin point and the three axes in the Origin folder and renames the
  live input `default_planes_hidden` to `origin_items_hidden` (sections 7, 8, 11, 12 and 13)).
  `states`: the state slot order (section 5).
- `trees`: name -> a full response (section 1), every field present. Ids are made up and mean nothing outside the file.
- `cases`, each with `name`, `why`, `tree`:
  - `kind: "rows"`: inputs `open` (keys), `grouping`, `unsaved_part_ids`, `features` (row key -> `[{id, label}]`);
    `expected`: the rows of section 7, in order, every field.
  - `kind: "reveal"`: inputs `path`, `grouping`; `expected`: the keys to open, in order (section 8).

  - Version 2 (sections 11 to 13): `kind: "filter"` (the `rows` inputs plus `query`; `expected`: `{rows, unknown}`, every row with
    `match`); `"restore"` (`stored`, `grouping`, `limit`; `expected`: the kept keys); `"live_part"` (the `rows` inputs plus `live`,
    section 13; every row has `type`); `"live_part_filter"` (`live` and `query`) and `"live_part_restore"` (`live`, `stored`,
    `grouping`, `limit`). A client runs every kind it implements and fails on a kind it does not know.
  - Version 3 (section 14): `kind: "level_folders"` (the `rows` inputs plus `items`: folder key -> `[{id, label, status, suppressed,
    held, lost}]` for a Mates folder, `[{id, label, suppressed}]` for a Patterns folder); `"level_folders_filter"` (plus `query`;
    `expected`: `{rows, unknown}`); `"level_folders_restore"` (as `restore`); `"mate_names"` (`mates`: one level's `/mates` entries;
    `expected`: their labels, in order); `"pattern_names"` (`patterns`: one level's `/component-patterns` entries; `expected`: their
    labels). The earlier kinds keep their inputs (no `items`: their folders list nothing when open).
  - Version 4 (sections 3 and 13): `kind: "root_name"` (the `rows` inputs plus an optional `document_name`; `expected`: the rows). Every
    other kind that lists rows (`filter`, `live_part`, `level_folders` and their relatives) takes `document_name` as an optional input
    too; a case that does not carry it passes none, so the root row is `part_name`. The live kinds' rows gain `origin_folder` rows.
  - Version 5 (sections 13 and 15): every tree node carries `folders`. `kind: "user_folders"` (the `rows` inputs plus the optional
    `live`, `items` and `document_name`; every row has `type` when `live` is given), `"user_folders_filter"` (plus `query`; `expected`:
    `{rows, unknown}`), `"user_folders_restore"` (`stored`, `grouping`, `limit`, optional `live`) and `"user_folders_reveal"` (`path`,
    `grouping`; `expected`: the keys). The rollback bar is pinned by `live_part`, `live_part_filter` and `live_part_restore` cases.
    Changed from version 4 (`generate.py --changed`): the fifteen `live_part` cases whose live row is open with a feature
    (`root_name_live_root` among them: the bar is listed; their `why` says so) and the one `live_part_filter` case whose query is empty
    (`live_filter_empty_query`); no restore case can change (the bar is never an open key), and no case changes from folders (none
    had any).
  - Version 6 (sections 3, 7 and 13): no new kind and no new input. The new cases use the existing kinds over a new tree, `file_first`:
    `root_name` (plain rows: `file_first_names`, `file_first_names_grouping_off`, `file_first_group_open`, `origin_under_a_part_row`,
    `origin_open_on_a_new_component`, `origin_two_levels_down`, and `root_name_round_brackets` with a `document_name`), `live_part`
    (`origin_live_and_not_live`), `filter` (`origin_filter_default_plane_everywhere`, `origin_filter_folder_never_matches`) and `restore`
    (`origin_restore_part_rows`). Changed from version 5 (`generate.py --changed`), 102 cases: the root row's form, five cases
    (`root_name_document_and_part`, `root_name_with_open_rows`, `root_name_live_root`, `root_name_part_name_trimmed`, `root_name_filter_never_matches`); an open part row now lists its Origin folder (and a label changed), four (`rover_four_deep_with_features`, `rover_open_part_without_features_yet`, `live_part_three_levels_down`, `live_part_at_root_of_assembly`); and every other case
    naming a Part through its file whose Part name differs, the label alone, 93 (`rover_collapsed`, `rover_both_wheels_open`, `rover_wheel_group_open`, `rover_screws_group_open`, `rover_grouping_off`, `rover_folders_open`, `rover_unsaved`, `unsaved_bubble`, `unsaved_open`, `rover_unsaved_root`, `rover_no_status`, `rover_no_status_grouping_off`, `names`, `names_grouping_off`, `states`, `states_no_status`, `repeats`, `repeats_open`, `repeats_grouping_off`, `cycle`, `cycle_collapsed`, `deep_capped`, `wide_capped`, `suppressed`, `suppressed_open`, `filter_empty_query`, `filter_spaces_only`, `filter_deep_collapsed`, `filter_ignores_open_keys`, `filter_case_insensitive`, `filter_in_group`, `filter_two_terms`, `filter_instance_number`, `filter_grouping_off`, `filter_missing`, `filter_errors`, `filter_errors_no_status`, `filter_unsaved`, `filter_fixed`, `filter_fixed_flag_without_status`, `filter_hidden`, `filter_suppressed`, `filter_parts`, `filter_assemblies`, `filter_token_and_name`, `filter_two_tokens`, `filter_token_case`, `filter_unknown_token`, `filter_fetched_and_unfetched_features`, `filter_features_token`, `live_part_three_levels_down_collapsed`, `live_part_three_levels_down_folders_open`, `live_part_leaf_four_deep`, `live_part_key_names_no_row`, `live_part_on_missing_row`, `live_filter_lost_reference_in_collapsed_live_part`, `live_filter_warnings_moved_reference`, `live_filter_match_inside_bodies`, `levels_collapsed`, `levels_sub_assembly_placed_twice`, `levels_folder_open_with_items`, `levels_unfetched_open_folder`, `levels_three_down_every_item_state`, `levels_root_folders_with_items`, `levels_grouping_off`, `live_part_assembly_with_mates`, `levels_filter_empty_query`, `levels_filter_mates_token`, `levels_filter_errors_three_down`, `levels_filter_row_without_its_folder`, `levels_filter_warnings`, `levels_filter_held_and_broken`, `levels_filter_suppressed`, `levels_filter_term_and_token`, `root_name_same_name`, `root_name_no_document_name`, `root_name_blank_document_name`, `root_name_rooted_elsewhere`, `live_origin_first_with_children_and_mates`, `live_origin_collapsed_three_levels_down`, `folders_collapsed`, `folders_open_two_groups`, `folders_grouping_off`, `folders_sub_assembly_placed_twice`, `folders_three_levels_open`, `folders_empty_cannot_open`, `folders_node_capped_level`, `folders_unsaved_members`, `folders_root_under_live_part`, `folders_filter_by_name`, `folders_filter_member_three_levels_down`, `folders_filter_member_in_group_in_folder`, `rollback_bar_three_levels_down`). No case changed from
    `expandable` (every part row of the earlier trees has features) and no restore or reveal case changed.
  - Version 7 (sections 7, 8, 11, 12 and 13): no new kind. Every live kind's `live` input carries `origin_items_hidden` (`{origin, x, y,
    z, xy, xz, yz}`; a missing key is false) in place of `default_planes_hidden`. New cases on existing kinds: `live_part`
    (`origin_items_live_some_hidden`, `origin_items_live_root_axis_hidden`), `root_name` (plain rows: `origin_items_not_live`), `filter`
    (`origin_filter_axis_everywhere`), `live_part_filter` (`origin_filter_z_axis_live`, `origin_filter_hidden_origin_items`) and
    `live_part_restore` (`origin_restore_drops_item_keys`). Changed from version 6 (`generate.py --changed`), 36 cases: every case
    listing an `origin_folder` row (its `count` is 7), those with an Origin open (four more rows), and the two cases whose query is
    `origin` (`live_filter_origin_label_never_matches`, `origin_filter_folder_never_matches`: the folder still never matches, but the
    Origin point row now does, by its label): `rover_four_deep_with_features`, `rover_open_part_without_features_yet`, `live_part_alone_collapsed`, `live_part_alone_folders_open`, `live_part_alone_empty_folders`, `live_part_every_feature_state`, `live_part_plane_feature_named_xy`, `live_part_three_levels_down`, `live_part_three_levels_down_folders_open`, `live_part_leaf_four_deep`, `live_part_at_root_of_assembly`, `live_filter_default_plane`, `live_filter_hidden`, `live_filter_empty_query`, `live_part_assembly_with_mates`, `root_name_live_root`, `live_origin_first_with_children_and_mates`, `live_origin_no_plane_features`, `live_origin_and_planes_open`, `live_origin_collapsed_three_levels_down`, `live_filter_hidden_default_plane`, `live_filter_origin_label_never_matches`, `live_filter_plane_feature_in_planes`, `folders_root_under_live_part`, `rollback_bar_at_the_end`, `rollback_bar_before_first_rolled_back`, `rollback_bar_all_rolled_back`, `rollback_bar_no_features`, `rollback_bar_three_levels_down`, `rollback_bar_filter_empty_query`, `origin_under_a_part_row`, `origin_open_on_a_new_component`, `origin_two_levels_down`, `origin_live_and_not_live`, `origin_filter_default_plane_everywhere`, `origin_filter_folder_never_matches`. No reveal case changed, and no restore case
    (an item key is never an open key).
  DIDSA-VR's `tests/occurrence_tree_model.gd` checks `version == 1` and runs every case that is not `rows` as a reveal, so B7 changes
  it when it copies version 2 (`filter` and `restore` implemented; the three `live_part` kinds skipped by name). VR keeps its earlier
  copy until the chunk that brings the later sections to VR copies the new version (X11 copies version 4; E4 version 6; O5a version 7).

A client passes when, for every case, its rows (or keys) equal `expected` exactly.

The generator also writes `backend/tests/data/assembly_tree_rollup_vectors.json`: a few of the models as native documents
(no features, no mates) with the tree `reference.build_tree` builds for them. `backend/tests/test_assembly_tree.py`
imports each and requires the endpoint to answer exactly that tree, so the backend walk and the reference cannot drift
apart.

## 10. Where the clients differed, and what this spec chose

Settled by the owner (scope section 8): instance names `Bolt <2>` (Flutter had `bolt:2`); repeats grouped by default with a
switch. Chosen here where they differed and section 8 did not say:

| Topic | Flutter (Nov 2026) | VR (Nov 2026) | This spec |
|---|---|---|---|
| Base name | override, file name, `Component N` (never the Part's name) | override, the Part's name (fetched), placeholder `Occurrence <id>` | override, file name (with the Part's name in round brackets when it differs), Part name, `Component N`; generated names skipped at each step. Until version 6 the Part's name came before the file (as 9.2 lists); the owner chose the file first (5 Dec 2026, scope 15 answer 1) |
| Which siblings are numbered | same `resolvedPartId ?? externalRef`, renamed ones still counted (gaps) | same Part, renamed and missing ones left out | same Part (missing: same file), named after the first member's usable file name (the Part's name in brackets), else the Part (version 6; before it the Part first); renamed and `Component N` left out, no gaps |
| Missing file state | red link-off in the trailing cluster | `warning` | `missing`, its own state, the most severe |
| Over-constrained by `near` mates only | amber warning | (not handled) | `near`, amber |
| A broken mate on a row | only as "red, not amber" on an over-constrained row; otherwise on the mate row | not on the row | `broken` state on every row it touches |
| Fully constrained | lock | lock | kept as `fully_constrained` (lowest but `none`), though 9.2's order does not list it |
| Root row | a permanent root row (plus the Edit Alone row) | root row | one root row, always open, never collapses |
| Mates / Patterns | sections under the list | none | root folders after the root's children; since version 3, a folder per open assembly level, its items rows (section 14) |
| Cycles | (not handled) | (not handled) | a `cycle` state after `missing` |

## 11. Filter

Input: a query string, plus everything section 7 takes (open keys, the grouping switch, unsaved Part ids, fetched features) and,
with a live part, section 13's inputs. Output: `rows` and `unknown`. Every output row has `match` (true / false).

**Parsing.** Lower-case the query and split it on runs of whitespace. A word starting with `:` is a **token**; any other word is a
**name term**. A word repeated is used once. An empty query, or one with only spaces, is **no filter**: the rows are section 7's
for the open keys, every `match` is false, `unknown` is empty.

**Tokens.** A token names a test of one row. Matching is by the row's own fields (section 7), so a client needs nothing else:

| Token | A row meets it when |
|---|---|
| `:missing` | `state` is `missing` |
| `:errors` | `state` is `missing`, `cycle`, `broken`, `over_constrained`, (section 13) `lost_reference`, or (section 14, an item) `lost` or `broken`: the red states. A held mate is never one: its state is `held`, even when its listing says `broken` |
| `:warnings` | `state` is `near`, (section 13) `moved_reference`, or (section 14, an item) `held` or `near`: the amber states (a held mate whose listing says `broken` included) |
| `:unsaved` | `state` is `unsaved` |
| `:fixed` | the occurrence's `fixed` flag is true, whatever its `state` (with `status`, a row whose constraint says `fully_constrained` shows that state, not `fixed`, but still meets `:fixed`) |
| `:hidden` | the row's `hidden` is true (an occurrence, or a feature, body, surface, curve, default plane or (version 7) origin point or axis; whatever its `state`) |
| `:suppressed` | the row's `suppressed` is true (its own flag: the rows below a suppressed row are not suppressed; a suppressed mate or pattern item too) |
| `:parts` / `:assemblies` | `kind` is `part` / `assembly` (a missing row is neither) |
| `:features` | `kind` is `feature` (a fetched feature, or any feature row of the live part; a plane feature counts in both places it is listed) |
| `:sketches` | `type` is `sketch` (only feature rows of a live part have a `type`; section 7's fetched features have none, so they never match) |
| `:mates` | `kind` is `mate`: a mate item row of any level (section 14; only fetched items exist to match) |

A word starting with `:` that is not in this table is an **unknown token**: it
is left out of the matching and listed in `unknown` (lower case, once each, in query order), so a client can say "unknown filter
:foo". A lone `:` is an unknown token.

**Which rows can match.** Every occurrence row at any depth, whatever the open keys; feature rows only where features were
fetched (a client cannot find features it has not read, and says so in the filter's hint); under a live part, its feature, body,
surface, curve and plane rows; mate and pattern items only where they were fetched (section 14; the same hint). The root, group
rows and folder rows never match themselves, except a **user folder**, which matches by its name (section 15). The rollback bar
(section 13) never matches and is **not listed while a filter is on**.

**A row matches** when its `label` contains every name term (a substring; so `<2>` finds instance 2) and it meets every known
token (AND). With no name term and no known token (the query holds only unknown tokens) nothing matches: the output is the root
row and `unknown`.

**Listed rows.** The root; every match; every ancestor of a match: occurrence rows, with grouping on the group row a match or an
ancestor sits in, the live part's folder a match sits in, and the Mates or Patterns folder a matching item sits in (section 14).
Only the matching members of a group, and the matching items of a folder, are listed under it. Order and depth are section 7's
(and sections 13's and 14's). A Mates or Patterns folder is listed exactly when an item in it matches (before version 3 they were
never listed while a filter is on). A listed row's
`open` is true when some row below it is listed (the root's always); a match with nothing listed below is `open: false`, its
`expandable` as usual. Bubbles follow section 6 with these `open` values.

**The open keys are not changed.** Clearing the filter gives section 7's rows for the same open keys. The chevrons are inert
while a filter is on. Selecting a row and then clearing the filter reveals it (section 8).

**Without `status`,** `:errors` and `:warnings` find only what section 5 lists for that case (missing files, cycles); a client says
the status is still loading.

## 12. Remembered open rows

- **Stored:** the open keys (section 8) of one document's tree, per document, in the client's own storage. The key a client uses
  for the document (a file path, a cloud project and path) is the client's choice; the stored keys are the spec's. At most 2,000
  (`MAX_STORED_KEYS`); beyond that the first 2,000 in the order below are kept and the rest dropped.
- **Restore** (when a document opens, and the refresh rule of section 8): keep a stored key when it names a row of the new tree
  that can open, **under either grouping setting** (a group key is checked as if grouping were on, so switching grouping off and
  on loses nothing); drop the rest. Never kept: the root's `""`, feature, body, surface, curve, plane, (version 7) origin point and axis, and item keys. Folder keys are:
  the Mates and Patterns folders of any level (`#mates`, `mast/arm#mates`...; section 14) when the folder shows, that is when its
  row exists and its level has mates / patterns (whether or not that row is open now), and the live part's folders (section 13: Origin, always, and Bodies, Planes, Surfaces, Curves)
  when the folder shows and a live part is given; and (version 5) a **user folder**'s key (section 15) when that folder is a row of
  the new tree that can open (it has members); a folder that is gone, or is now empty, drops its key. The rollback bar's key never is.
  A key stored before version 4 for the Planes folder (`K#planes`), when Planes held the three
  default planes, **opens nothing** now: the folder is listed only when the part has plane features, so that key is kept only then and
  is dropped otherwise (no key is mapped to `K#origin`). The result is in **the order of the tree's visible rows with every row open and grouping on**, whatever the current
  grouping, so it is deterministic. In the vectors, `grouping` is the client's current setting and does not change the result.
- **Collapse all** empties the open keys (the root stays open). **Expand to selection** adds section 8's reveal keys for the
  selected path. Both are stored.
- Restoring does not move the camera or change the selection. Edit Alone's re-rooted tree (B3) is not stored: it starts with its
  root open and reveals the selection.

## 13. The live part (the build tree)

One row at a time is the **live part**: the root when a part is opened on its own (key `""`), or the focused part's row in the Part
lens inside an assembly. Only its rows are built from the inputs below; feature rows under other parts stay section 7's
(`label` only, no `type`).

**Origin under every part row (version 6;** owner, 5 Dec 2026, scope section 15 answer 2). Every `part` row (not missing; pattern
copies are not rows, section 1), live or not, can open, and lists first, when open, an Origin folder exactly as item 0 below (key
`<row key>#origin`, `count` 7 since version 7 (3 before), collapsed unless open) with its seven rows (version 7: `<row key>#point:origin`,
`<row key>#axis:x` / `y` / `z`, then the three `default_plane` rows `<row key>#plane:xy` / `xz` / `yz`), then its
features as section 7 lists them (fetched on open, as before; the Origin needs no fetch). Away from the live part these rows are
**read-only**: their `hidden` is false and their state `none` (only the live part's `origin_items_hidden` is an input), their `type` is null
when `live` is given, and a client offers **no bar actions on them** (no Hide / Show: a client draws only the live part's default planes;
no Zoom: the live part's own default planes have none either). Version 7: the same for the origin point and axis rows. They match a filter as the live part's do (below), and a part row's
Origin key is an open key (section 12). An assembly row lists an Origin only while it is the live row. A row made live keeps its Origin
key.

**Inputs** (`live`): `key` (the live row's key, `K`); `features`, in build order, each `{id, label, type, lost_reference,
moved_reference, pending_detail, rolled_back, hidden}` (`lost_reference` is the reason as a string, or null when not lost; the
rest are booleans, false when absent; optional `left_out`, a string: why the server left the feature out of the part); `bodies`, `surfaces`, `curves` (`{id, label, hidden}`); `origin_items_hidden`
(`{origin, x, y, z, xy, xz, yz}`, a missing key false; version 7, renamed from `default_planes_hidden` (`{xy, xz, yz}`) with the backend's
`Part.hidden_origin_items`). If `key` names no row of the tree, or a missing row, `live` is ignored: nothing is added (rows still carry a
null `type`). The live row is always `expandable` (its Origin folder is always there), unless it is missing.

**Rows.** With `live` given every row has `type`: the feature's `type` on a feature row, else null. Under the live row, in this order:

0. **First of all (version 4): the Origin folder**, `origin_folder` ("Origin"), at the live row's depth + 1, **above its child
   occurrences** (section 7 item 3). It is always listed, collapsed unless open, with `count` 7 (version 7; 3 before). It holds the origin point,
   the three axes and the three default planes (below), the order Fusion's Origin folder has. Fusion's Origin folder and SOLIDWORKS' planes at the top both read this way. A created plane stays below, in Planes:
   it may depend on earlier features.
1. **After anything sections 7 and 14 list under it** (its child occurrences, then, when it is an assembly or the root, its own Mates and
   Patterns folders): the folders `bodies_folder` ("Bodies"), `planes_folder` ("Planes"), `surfaces_folder` ("Surfaces"),
   `curves_folder` ("Curves"), at the live row's depth + 1. Each is shown only when it has something in it. `count` is its items
   (Planes: **the plane features only**, since version 4; before it Planes always showed and also held the three default planes).
   They start collapsed (section 7's open keys decide).
2. Its **features in build order**, at the same depth as the folders (`kind` `feature`), **replacing** section 7's feature rows of
   that row.
3. **The rollback bar** (version 5), among the features: one row, kind `rollback_bar`, key `K#rollback`, label `Rollback`, at the
   features' depth, listed **whenever the live part has at least one feature**: directly before the first feature whose `rolled_back`
   is true, else after the last feature. It is never in the Planes folder (build order only). No state (`none`), no bubble, cannot
   open (`expandable` and `open` false), `count` and `path` null, `hidden` and `suppressed` false, `type` null. It is never an open
   key, never matches a filter, and **is not listed while a filter is on** (a query that is not empty). A client draws it as a thin
   bar, not a full row (scope rule 1). It is listed always, not only while rolled back, so a desktop pointer has something to grab
   (drag it between feature rows to set the rollback point; double-click to roll forward); the phone uses **Roll back to here** on a
   feature and **Roll forward** on the bar.

Inside an open folder (depth + 2): `body` / `surface` / `curve` rows; in **Origin** (version 7) the `origin_point` row "Origin point"
(`K#point:origin`), the three `origin_axis` rows "X axis", "Y axis", "Z axis" (`K#axis:x` / `y` / `z`), then the three `default_plane` rows
("XY plane", "XZ plane", "YZ plane", in that order); before version 7 only the three planes; in Planes the plane features (`type` `create_plane`, `kind` `feature`) in build order, which also
stay in the build order below. When a row becomes live a client adds its key to the open keys (it shows open); the user can close it.

**Keys** (section 8 has the table): folders `K#origin`, `K#bodies`, `K#planes`, `K#surfaces`, `K#curves`; `K#body:<id>`, `K#surface:<id>`,
`K#curve:<id>`; default planes `K#plane:xy` / `xz` / `yz` (unchanged by version 4: their parent is now `K#origin`); (version 7) the origin point
`K#point:origin` and the axes `K#axis:x` / `y` / `z`; every plane feature in the Planes folder `K#plane:feature:<feature id>`
(always, so the two kinds of plane row can never share a key), its build-order row `K#feature:<id>`. Ids are the backend's: a feature id the backend makes is a UUID (a hand-written file can carry any id); a body id can contain `#` (`<feature id>#<n>`, when a feature makes several bodies). A client appends the whole id after the prefix and never splits a key, so that is harmless.

**A feature id can never be `xy`, `xz` or `yz`.** Every route that
creates a feature mints its id with `uuid.uuid4()` (the one fixed id in the backend, `ImportFeature`'s `convert`, is not a plane
name), and no request body supplies the id of a new feature. One door is not shut: a native `.didsa` file written or edited by
hand can carry any string as a feature id (`native_format._feature_from_dict` takes it as it is) and an import does not check it.
So the spec does not rely on the rule: every plane feature in the Planes folder is keyed `K#plane:feature:<id>`, whatever its id, and
the default planes keep `K#plane:xy` / `xz` / `yz`, so the two can never share a key. The build-order key is `K#feature:<id>`.

**The state slot of a feature row,** one per row, the most severe first:

| State | When | Suggested look |
|---|---|---|
| `lost_reference` | `lost_reference` is not null (the reason is the tooltip and the bar's text), or `left_out` is not null (then "Left out: " and that reason comes first) | red |
| `moved_reference` | `moved_reference` | amber |
| `pending_detail` | `pending_detail` (waiting for detail) | the pending marker |
| `rolled_back` | `rolled_back` (after the rollback point) | dimmed |
| `hidden` | `hidden` | eye-off |
| `none` | none of the above | nothing |

`hidden` is also the row's `hidden` field, whichever state wins. Body, surface, curve and default-plane rows: `hidden` or `none`
by the same rule, and (version 7) origin point and axis rows: `hidden` when `origin_items_hidden` names them, else `none`. Folders (Origin too) never have a state (`none`) or a bubble; feature rows have no bubble. The `hidden` and `suppressed` of
a folder are false.

**What "rolled back" means** (both clients already agree): every feature after the bar in build order is left out of the build (the
client sends their ids as `rollback_excluded_feature_ids` on the mesh and face-owner calls), not only the features that depend on the
first one. A client marks each of them `rolled_back` (the state above).

**The bar's place is view state** (owner, 2 Dec 2026): per live Part, remembered per document on the device beside its open rows
(section 12), not saved in the file and not sent to the backend except as `rollback_excluded_feature_ids`. Saving, exporting and mass
properties use the whole part; a client says so while rolled back.

**A feature made while rolled back** goes in at the bar: the client sends `insert_before=<the first rolled-back feature's id>` (a
query parameter) with the create call and its previews; the new feature is listed just above the bar, and the bar stays where it was
relative to the features after it (they stay rolled back). The backend (tree overhaul D3) checks and builds the new feature with that
feature and every later one left out (as `rollback_excluded_feature_ids` does: a face, edge, body or sketch the user picked on the
rolled-back part is what it names), stores it just before that feature, and the later features rebuild after it: a later feature
that loses a reference shows `lost_reference`, as after any edit upstream of it, not an error. An id that is not a feature of the
Part is a 422 (`detail.type` `insert_before_not_found`); without the parameter, or with it empty (`?insert_before=`), nothing
changes. Only the call's own checks and builds see the history cut at the bar: another request made meanwhile (a GET, a save) and a
background job see the whole history, and see the new feature once the call has stored it. A call that fails changes nothing of the Part: the lists, maps and sets it
changes along the way (appearances, hidden features) are the call's own copies until it succeeds. The create call's answer is the new
feature as built at that point (its `locked` reads false; it is not the last feature once the later ones are back).
- **Which calls take it:** every `POST /parts/{id}/<kind>-features` (and `.../features/sketch`) that makes a feature in the request,
  every `.../coarse-preview` of those, `POST .../ai-plan/validate` (a plan's steps checked at the bar), and the single
  `DELETE /parts/{id}/features/{feature_id}`: a client that previews a create by making the feature and deleting it again sends it
  there too, so the feature just above the bar counts as the last one (the delete refuses any other).
- **Which do not:** `POST .../bevel-pair-features/jobs` and `.../planetary-gear-features/jobs` make their feature later, in a
  background job, so they refuse the parameter (422 `insert_before_unsupported`) rather than append; a client rolls forward first.
  Calls that make no feature (sketch edits, mates, occurrences, imports of whole files) do not take it.
- A backend from before D3 ignores the parameter and appends: a client checks that `GET /health`'s `api_features` lists
  `feature.insert_before` before offering to create while rolled back (and `occurrence_moves` before offering section 16's moves).

**The filter (section 11) on these rows.** Feature, body, surface, curve and plane rows (the default planes under Origin too, under any part
row since version 6: `xy` lists every part row with its Origin open; version 7: the origin point and axis rows the same way, so `axis`
lists the three axes of every part row and `origin` finds the Origin point rows, never the folder) match by `label` and the tokens above;
`:errors` also matches `lost_reference`, `:warnings` `moved_reference`, `:hidden` the `hidden` flag of any of them. A folder never
matches, but a match inside one lists the folder, open, as a group is listed. A plane feature matches in both places it is listed.

**Remembered rows (section 12):** folder keys (Origin's included, any part row's since version 6) can be open keys; feature, body, surface, curve, plane and (version 7)
origin point and axis keys never are,
and neither is the rollback bar's.
A stored `K#planes` from before version 4 that held only the default planes opens nothing: Planes is not listed without plane features,
so the key is dropped (section 12).

**Pickers and the Origin rows (version 7; a client rule, owner decision D5 of 8 Dec 2026, no vectors).** While a **feature picker** is open
(a sketch plane, a Revolve axis, a pattern direction or axis, a mirror plane, a create-plane point, Move Face / Move Body / Surface
directions...), the Origin rows of a part row that is not live are **locked** as a read-only feature row is (a feature can only reference
its own part). While a **mate picker** (New Mate, Edit Mate, Width's sides, Mate to origin) or **Measure** is open, the Origin rows of any
part row are pickable. The live part's own Origin rows are pickable by any picker that takes their kind (a point, an axis, a plane). Away
from pickers the rule above stands: no eye and no bar actions on another part's Origin rows.

## 14. A folder per assembly level

Every assembly level shows its own mates and component patterns where it is, not only the root (scope section 12.2, #7). The
endpoint does not change: the tree answer already carries each assembly node's `mates` and `patterns` counts (section 1), and a
client reads a level's items from the existing listings when its folder opens.

**Where.** Under an **open assembly occurrence row** (kind `assembly`), after its children (section 7 item 3) and before its
features: the **Mates** folder when that node's `mates.count > 0`, then the **Patterns** folder when its `patterns.count > 0`,
both at the row's depth + 1. The root's folders (section 7 item 5) are the same rule at depth 1. A node whose `mates` / `patterns`
is `null` (a part, a missing file, a cycle, a node the depth cap stopped) has no folders; group rows have none (their members, when
open, have their own). Folders are collapsed by default (the open keys decide). Under a **live** assembly row (section 13): its
children, then its Mates and Patterns folders, then the live part's folders and features.

| Row | kind | label | `count` | `bubble` |
|---|---|---|---|---|
| Mates folder | `mates_folder` | `Mates` | the level's `mates.count` | `error` = `mates.broken`, `warning` = `mates.near` (section 6), from the tree answer: it shows before the items are fetched |
| Patterns folder | `patterns_folder` | `Patterns` | the level's `patterns.count` | none |

A folder's `state` is `none`, its `hidden` and `suppressed` false, its `path` null, `expandable` true.

**Keys.** The owning row's key and `#mates` / `#patterns`: `wheel_l#mates`, `mast/arm#patterns`; the root's stay `#mates` and
`#patterns` (section 8). A sub-assembly placed twice has two folders with two keys (`wheel_l#mates`, `wheel_r#mates`) over one
Part's mates. Folder keys can be open keys (section 12).

**The open row's bubble.** An open assembly row shows no bubble of its own while its Mates folder is listed: the folder carries
the level's mates (rule 5 of the scope: not twice). When the folder is not listed (a filter is on and nothing in it matches) the
open row keeps its level's bubble (`error` = `mates.broken`, `warning` = `mates.near`), so a broken mate never vanishes from view.
A collapsed row keeps its rolled-up `problems` bubble (section 6).

**The folder's numbers and its items can differ.** The numbers come from the tree answer: `count` counts every mate,
`broken` / `near` leave out mates touching a suppressed occurrence of the level, and `held` is not in the bubble. The items show
each mate as the `/mates` listing gives it, in the item state order below. The folder's `broken` count includes held mates whose
listing says `broken`, which read amber (`held`) as items. So a folder can say `2` broken and list one red item and one amber (held)
one, say `1` broken and list two red items (one touches a suppressed occurrence), or show no bubble while an item is amber (a held
mate whose listing says `ok`). Neither is wrong.

**Items.** When a folder first opens, the client reads its level's listing: `GET /parts/{owner}/mates` for a Mates folder,
`GET /parts/{owner}/component-patterns` for a Patterns folder, where `owner` is the node's `resolved_part_id` (the root's
`part_id`). A Part placed twice can share one read. It passes the items in per folder key, as features are passed:

- a mate: `{id, label, status, suppressed, held, lost}`: `status` is the listing's (`ok` / `near` / `broken`), `held` the
  listing's, `lost` true when the listing's `lost_references` is not empty, `label` the mate name below;
- a pattern: `{id, label, suppressed}`, `label` the pattern name below.

An open folder lists its items in the listing's order at the folder's depth + 1: kind `mate` / `pattern`, key the folder's key,
`#item:` and the id (`mast/arm#mates#item:m3`; the root's `#mates#item:m3`), `label`, `state` below, `suppressed` the item's,
`hidden` false, `bubble` null, `expandable` and `open` false, `count` and `path` null. Item keys are never open keys. **An open
folder whose items are not fetched lists nothing under it** (a client may show progress on the folder).

**The item state slot,** one value per item row, the most severe first:

| State | When | Suggested look |
|---|---|---|
| `lost` | `lost` (a lost mate is also `broken` in the listing; its state is `lost`) | red |
| `held` | `held`, whatever its `status`: a held mate reads amber even when its listing says `broken` (it sits on the faces it was bound to until the person confirms them; "check this mate") | amber |
| `broken` | `status` is `broken` | red |
| `near` | `status` is `near` | amber |
| `suppressed` | `suppressed` | dimmed |
| `none` | none of the above | nothing |

(Owner, 25 Nov 2026, C1's review: `held` comes before `broken`, as Flutter's tree already draws a held mate.) A pattern item's state
is `suppressed` or `none`. `suppressed` is also the row's `suppressed` field, whichever state wins.

**Mate names.** A mate has no name of its own; its label is made from one level's `/mates` listing, in the listing's order:

1. A **Symmetric** mate is one with exactly two references where the first is a mid-plane reference (`references[0].midplane`
   is not null) and the second is not: `Symmetric N`.
2. Any other mate with a mid-plane reference is a **Width** mate: `Width N`.
3. Every other mate: its type's label and N. Labels: `coincident` Coincident, `concentric` Concentric, `parallel` Parallel,
   `distance` Distance, `angle` Angle, `gear` Gear, `rack_pinion` Rack and pinion, `screw` Screw, `limit_distance` Limit distance,
   `limit_angle` Limit angle; a type not in this list is written as it is.
4. **N** counts, up to and including this mate, the mates of the level named the same way: Symmetric among Symmetric mates, Width
   among Width mates, otherwise the mates of the same `type` that are neither Width nor Symmetric. So `Coincident 1`, `Width 1`,
   `Coincident 2` for a coincident, a coincident with a mid-plane reference and another coincident.

(This is Flutter's `mateDisplayName`, `client/lib/viewport3d/assembly_tree_helpers.dart`. DIDSA-VR's mate type labels
(`mates_tool.gd` `type_label`) agree word for word; VR shows no number today.)

**Pattern names.** From one level's `/component-patterns` listing, in order: `linear` Linear, `circular` Circular, any other
`pattern_type` as it is; then N, counting the level's patterns of that type up to and including this one (`Linear 1`, `Circular 1`,
`Linear 2`). (Flutter's `componentPatternDisplayName`.)

**The filter (section 11).** `:mates` is a known token: any mate item row. `:errors` also matches items in a red state (`lost`,
`broken`), `:warnings` items in an amber state (`held`, `near`); a held mate whose listing says `broken` is `held`, so `:warnings`
finds it and `:errors` does not, `:suppressed` suppressed items (mates and patterns). Items match
by `label` (name terms) like any row. Only fetched items can match (as with features). A match inside a folder lists the folder,
open, and its ancestors, as a group is listed; only the matching items are listed under it. Folders never match themselves (the
word `mates` finds no folder). A folder is listed exactly when an item in it matches.

**Remembered rows (section 12).** The folder keys of any level are open keys: restore keeps one when its folder shows in the new
tree (its row exists and its level still has mates, or patterns), and drops it when the level lost them. Item keys never are.

**Reveal and expand to selection (sections 8 and 12).** Selecting an item and asking to expand to it opens the reveal keys of its
level's row, that row, and its folder; selecting a folder, the reveal keys of its row and the row.

## 15. User folders

Version 5 (tree overhaul scope 14.2, #18; owner, 2 Dec 2026). A user names a folder in one assembly level and puts some of that level's
placed components in it, to tidy a long level. **Display only:** a folder changes nothing in geometry, mates, solving, export or a bill
of materials. Folders hold **placed components only** (no features, mates or other folders; one level deep), and a component is in at
most one folder of its level.

**Stored** on the Part whose level it is (`Part.tree_folders`, saved in its `.didsa` under `tree_folders`, left out when there is none,
so an older file and an older client see nothing new). A Part placed twice shows the same folders under both placements: editing one
edits the Part's, and so both.

**Calls,** on the level's Part (`owner`: the root's `part_id`, or an assembly node's `resolved_part_id`). Usual auth and session headers.

| Call | Body | Answer |
|---|---|---|
| `POST /parts/{owner}/tree-folders` | `{name, occurrence_ids}` (`occurrence_ids` optional, default `[]`) | 201 `{id, name, occurrence_ids}`: the server mints `id`; the folder goes last in the folder order |
| `PATCH /parts/{owner}/tree-folders/{folder_id}` | `{name?, occurrence_ids?}`: an omitted field is unchanged; `occurrence_ids` is the whole member list | 200 the folder |
| `DELETE /parts/{owner}/tree-folders/{folder_id}` | | 204; the members stay where they are in the level |

- `name` is trimmed and must then be 1 to 80 characters, counted as Unicode code points (Python `len`; Dart `name.runes.length`) (else 422, `detail.type` `blank_name` / `name_too_long`). Two folders may share
  a name.
- Every id in `occurrence_ids` must be one of `owner`'s own occurrences (an `occurrence_id` of the level's children: not a path, not a
  pattern copy, not another Part's), else 422 with `detail.type` `occurrence_not_found` and the ids. An id given twice is taken once.
  Members are stored, and answered, in the Part's occurrence order.
- **Adding a member takes it out of any other folder** of that Part (create and PATCH alike).
- A 422 changes nothing (a PATCH whose name is good and whose members are not leaves the name too). An unknown Part or folder is a 404.
- **Deleting an occurrence** (`DELETE /parts/{owner}/occurrences/{id}`) takes it out of its folder; the folder stays, perhaps empty.
- **Its undo** (`POST /parts/{owner}/occurrences`, which restores the occurrence with its id) takes an optional `folder_id`: the
  restored occurrence goes back into that folder of `owner`. A folder `owner` no longer has (deleted since), or `""`, is ignored and the
  occurrence comes back in no folder: folders are display only, and refusing would lose the occurrence. Without `folder_id`, no folder.
  It also takes an optional `before` (D2, item D1-9): the restored occurrence goes just before that occurrence of `owner` (send the one
  that followed it), so the level's order, and with it a folder's place, comes back; an id `owner` no longer has, or none, puts it at
  the end.
- A folder can be made only on a Part that places components (else 422, `detail.type` `not_assembly`): the tree answers no folders
  for a part, so one made there would never show.
- A file may hold what the calls refuse (it is hand-editable): on load a folder id holding `#` or `/` gets a new id (row keys are
  built from it, section 8), and a name is trimmed, cut to 80 code points, and read as "Folder" when blank.
- There is no listing call: the folders come with the tree answer (section 1, `folders`).

**Rows** (section 7). Each user folder of an open level (the root, an open assembly row, a live row's children) is a row:

| Field | Value |
|---|---|
| `kind` | `folder` (not the Mates / Patterns / live part's folders: those have their own kinds) |
| `key` | the level's row key, `#folder:` and the folder's id: `#folder:f1` at the root, `wheel_l#folder:f1` under `wheel_l` (section 8) |
| `label` | the folder's `name` |
| `depth` | the depth of the level's children |
| `state`, `hidden`, `suppressed`, `bubble` | as a group row's (sections 4 to 6), over its members: the worst state of its unsuppressed members (all suppressed: of all); `hidden` / `suppressed` when every member is; collapsed, the bubble counts its unsuppressed members' own rows and everything below them; open, none. An empty folder: `none`, false, false, no bubble |
| `expandable` | when it has members (an open key on an empty folder is ignored) |
| `count` | its members |
| `path` | null |

- **Where:** a folder is listed **where its first member is** in sibling order, as a group row is; an **empty** folder (no member among
  the level's listed children) is listed after the level's children, in the folder order, and before the level's Mates folder. Under
  the live part (section 13), the Origin folder stays first, above the children and their folders.
- **Members:** an open folder lists its members at depth + 1, in sibling order. A member row is its occurrence row as everywhere: its
  key stays its full occurrence path, so selection, reveal and remembered rows keep working, and its name is section 3's (numbers count
  the whole level).
- **Grouping** (section 4) runs inside each folder and among the loose children separately: a group never spans a folder's edge. A
  group inside a folder is listed under it (depth + 1) with its members at depth + 2.
- A client reads a folder's members from the answer's `occurrence_ids`, skipping an id that names none of the level's listed children
  (a node cap can leave some out: such a folder then reads empty, or short, though the Part still has members in it; a client should not
  call it empty while the answer says the tree is truncated), and takes an id listed in two folders (the backend never answers one) in the first only.

**Filter** (section 11). A user folder **matches by its name**: when the query has at least one name term, every name term is in its
label, and the query has **no known token** (tokens test a component's, feature's or item's own fields; users name folders to find
them). A folder is also listed, open, when a row below it is listed (a member, or a group inside it), as a group is. Its members match
as any occurrence row does.

**Reveal** (section 8): for a path whose node is in a folder, the folder's key is opened (before the group inside it, if any).

**Remembered rows** (section 12): folder keys are open keys; restore keeps one when that folder is a row of the new tree that can open.
A folder that is gone, or empty now, drops its key. In the restored order a folder comes where its row is with everything open.

**Not in version 5:** folders of features, folders inside folders (owner, 2 Dec 2026, answer 3; `docs/roadmap.md`). Moving a component to
another level is section 16's: a moved component leaves its old Part's folders, and the move can name a folder of the target level
(`folder_id`).

## 16. Moving an occurrence

Tree overhaul scope 14.2, D2 (#16; owner, 2 Dec 2026). One call reorders a component in its level or moves it into another assembly
level, carrying the mates that reach it. Backend rules only: no new rows and no vectors (the tree after a move is an ordinary tree
answer). Usual auth and session headers.

**Paths** are lists of occurrence ids from the **document's root Part**, the segments of a mate path (`["arm", "link"]` is the mate path
`arm/link`; a pattern copy's segment is `<source>#pattern:<pattern id>:<index>`). The root is always the document's, also inside Make
Focus or Edit Alone, so the mates above the shown tree are seen: a client puts the focus path in front of the shown tree's paths.

| Call | Body | Answer |
|---|---|---|
| `POST /parts/{root}/occurrence-moves?dry_run=false` | `{from, to_parent, before, folder_id}` | 200, the move (below) |
| `POST /parts/{root}/occurrence-moves/undo` | the move answer's `undo`, unchanged | 200 `{restored_part_ids}` |

- `from`: the moved occurrence's path (not empty). `to_parent`: the target assembly occurrence's path, `[]` for the root's own level.
  `before`: an occurrence of the target level to land just before, or null for the end. `folder_id`: a user folder of the target level
  to put it in (section 15), or null (`""` is null).
- **Same Part: a reorder.** When the target level's Part is the moved occurrence's own parent Part, only the order changes (and, with
  `folder_id`, its folder); its transform, id, folder (without `folder_id`) and every mate stay. Two placements of one Part are one
  Part: moving between them is a reorder. `before` equal to the moved occurrence's own id is a no-op (200, `kind` `none`).
- **Another Part: a restructure.** The occurrence leaves its old parent Part (and its folders there) and joins the target Part,
  **keeping its place in the world**: its new transform is the target level's world transform inverted, times its old world transform
  (both composed from the root along the two paths). Its id is kept unless the target Part already has an occurrence with that id;
  then it gets a new one (`occurrence_id` in the answer, and every carried record uses it). `fixed`, `hidden`, `color`, `name_override`,
  `suppressed` and `external_ref` go with it (`external_ref` is relative to the project folder, not to the parent's file, so it does not
  change).
- **Mates are carried.** A mate, on any level along the two paths, with a reference that reaches the moved occurrence **through the
  `from` placement** (its path from the mate's Part continues `from`'s path from that Part) is rewritten to the new path. Its references
  are then read from the lowest level that holds them all (their common path, never into the moved occurrence or through a pattern copy):
  a mate whose level is still that level keeps its id (`mates_rewritten`); one that has to move (up, out of the old parent's branch, or
  down, when both ends now sit under one sub-assembly) gets a new id in its new level (`mates_moved`). A reference that reaches the moved
  occurrence through **another placement** of its old parent Part (which loses the occurrence too) cannot be carried: that mate is
  **dropped** (`mates_dropped`, in full). Mates inside the moved occurrence's own Part are untouched. The mates are not re-solved:
  every pose is kept.
- **Appearance overrides and scenes** follow the same rule: an override held on a level the two paths share is rewritten in place (a
  scene override's transform on the moved occurrence itself is re-expressed in its new parent's frame); an appearance override held
  in the old parent's branch moves to the target level (replacing one there with the same target); a scene override held there, or
  one through another placement, is dropped (counted in `appearance_overrides_dropped` / `scene_overrides_dropped`).
- **Refused** (422, `detail.type`; nothing changes):

| `type` | When |
|---|---|
| `occurrence_not_found` | a segment of `from` or `to_parent` names no occurrence (a pattern copy that is not live), or a path passes through a missing file |
| `not_root` | `{root}` is not the document's root Part (`detail.root_part_id` names it) |
| `target_not_assembly` | the target is a part (has features and places nothing), a missing file or a pattern copy. A Part with neither features nor occurrences (a sub-assembly a move emptied) is an empty assembly and takes a move |
| `cycle` | the moved occurrence's Part **is** the target level's Part or places it at any depth: a target inside the moved occurrence, or one placement of a Part dropped onto another placement of the same Part |
| `before_not_in_target` | `before` is not an occurrence of the target level's Part once the moved one is taken out |
| `pattern_member` | the moved occurrence seeds a component pattern, or `from` ends on a pattern copy (a later phase may carry patterns) |
| `folder_not_found` | `folder_id` is not a folder of the target level's Part |

  The client checks the cycle first and never sends one (the server must not be the only check). Where the tree it holds cannot show
  it (a truncated or `cycle` node in the moved row's subtree or above the target), it asks the dry run before offering the drop.
- **`dry_run=true`** (FastAPI's true values: `true`, `1`, `yes`, `on`, any case) changes nothing and answers what the real call would do (`undo` null; a mate that would move gets an id that the
  real call does not keep).

**The answer:** `dry_run`; `kind` (`reorder`, `restructure` or `none`); `changed`; `occurrence_id` and `path` (the moved occurrence's id
and new path; for a reorder or `none`, the path through `to_parent` as sent, so a reorder between two placements of one Part answers
the target placement's path); `old_parent_part_id`, `target_part_id`, and `old_parent_placements` / `target_placements`, how many times the tree below
the root places each of those Parts (1 for the root; pattern copies count): above 1, the move changes that Part **everywhere it is
placed**, and the client's confirm says so; `mates_rewritten` (`{part_id, mate_id}`), `mates_moved` (`{old_part_id, old_id,
new_part_id, new_id}`), `mates_dropped` (`{part_id, mate}`, the mate as `GET .../mates` lists it, without status);
`appearance_overrides_dropped`, `scene_overrides_dropped`; `changed_part_ids` (every Part whose file the move changes: the client
marks them unsaved); `undo`.

**The undo.** `undo` is `{parts: [{part_id, before, after}]}`: each changed Part's occurrences (ids, order, transforms), mates
(with ids), folders, appearance overrides and scenes as they were (`before`) and as the move left them (`after`), in the native file's
shapes. Sending it back puts every one of those Parts back exactly (ids included: a mate that moved level, or an occurrence renamed by a
clash, gets its old id back), all or none. It is refused with 409 (`stale_undo`, `part_ids`) when one of them has changed since the
move, also with 409 `stale_undo` when putting it back would place a Part inside itself (a Part the move did not change has since
been made to place the old parent), and with 422 (`invalid_undo`) when it does not read. The undo is not re-solved either.
- **Send `undo` back as the raw JSON received** (keep the response body's text, or the parsed value untouched); do not rebuild it from
  typed fields. A client whose JSON reader makes every number a float (GDScript) is read leniently: a whole-number float in an integer
  field (`index: 3.0`) is read as the integer; any other value that does not fit is 422 `invalid_undo`.
- **What counts as a change** for `stale_undo`: anything that differs from `after`, except what a re-validation stores
  (`GET .../mates`, an export or a save re-find references and store them, N1b): a signed reference whose index was re-found (same
  signature), an unsigned one that adopted a signature (same index), a changed `lineage`, and **a new signature at the same index**
  (the face moved and the topology did not: an extrude's depth edited in a child Part). The backend re-validates the references of
  `after` against the geometry as it is now and accepts a Part that equals the result, so listing the mates after a move does not
  make its undo stale, but re-picking a reference (another face) does: a pick names another face, which `after`'s reference is not
  re-found at. (A face that moved again after the read left the earlier signature stored: that undo is refused.) The undo puts the
  references back as they were, and the next listing re-finds them.
- The undo names the document's root Part in its path, as the move does: another Part is 422 `not_root` (table above).
- A Part with neither features nor occurrences reads as an empty assembly, so a blank part just made is a target too: a client
  confirms a drop onto a row that places nothing (D2-6).
- The whole answer, `undo` included, is built before anything is stored: a move whose answer fails changes nothing.

**Not seen:** Parts outside the tree (other files that place the old parent or the target Part, not loaded in this document) are not
changed: their mates into the moved occurrence break when they next open. The client's confirm says that the Part changes for every
file that places it.

**Not in D2:** carrying component patterns (refused), forming a new sub-assembly from rows or dissolving one, moving several rows at
once (owner, 2 Dec 2026, answer 7; `docs/roadmap.md`).
