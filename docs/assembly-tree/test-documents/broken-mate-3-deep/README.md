# Broken mate, three levels down (X9, finding F10)

A small project for checking the assembly tree's problem roll-up and the Mates folders on a real device: one mate is `broken`
three levels below the root, and each of the three assemblies has an `ok` mate (Wrist has both kinds), so the folders show `ok` and
`broken` side by side.
Written by `tools/test_documents/broken_mate_deep.py` (run it in the backend's environment; `--check` fails when these files
differ from what it writes). Never edit the `.didsa` files by hand. The backend test `test_broken_mate_deep_document.py` loads a
copy of them and asserts what is listed below.

```
Rover (root assembly)                     mate: Base top = Upper bottom                    ok
  Base                                    part, fixed
  Arm (sub-assembly)                      mate: Upper top = Hand bottom                    ok
    Upper                                 part, fixed
    Wrist (sub-assembly)                  mate: Hand top = Pin bottom                      ok
      Hand                                part, fixed                                      mate: Hand +X face = Finger -X face
      Finger                              part, stored 8 mm off the Hand's +X face         BROKEN
      Pin                                 part
```

Eight files, one `.didsa` per Part, with the `external_ref`s relative to the project folder, as Save All writes them:
`Rover.didsa` (open this one), `Arm.didsa`, `Wrist.didsa`, `Base.didsa`, `Upper.didsa`, `Hand.didsa`, `Finger.didsa`, `Pin.didsa`.

## Put it on a device

- **DeX / desktop:** copy this whole folder's eight `.didsa` files (not this README) into one empty folder. In the app use
  *File > Open...*, and choose `Rover.didsa` in it.
- **Phone, as a project folder:** copy the same eight files into one folder on the phone's storage (for example under Documents),
  open the app, *File > Open...*, grant that folder when asked, and choose `Rover.didsa`.
- **As a server project:** open it from a folder first (as above), then *File > Copy this project to cloud storage...* (shown
  when a server is configured), and open it from the server's list on the other device.

Open `Rover.didsa`, not another file: only the root's file pulls the others in. Do not save the project over these files.

## What the check should show (C2's broken-mate check)

Open the tree (the tree button on a phone, the tree panel on desktop). What the backend answers for this project is fixed (the
backend test asserts it); how each client draws it is what you are checking (spec section 6, the bubble rules).

| Level | Its Mates folder | Rolled-up `problems.broken` (on the row while it is collapsed) |
|---|---|---|
| Rover (the root) | one mate, `ok` | 1 |
| Arm | one mate, `ok` | 1 (from Wrist) |
| Wrist | two mates: Hand to Pin `ok`, Hand to Finger **broken** | 1 |

- Collapsed, the `Arm` row (and `Wrist`, once Arm is open) shows a **1 error** bubble: the broken mate is below it.
- Open, a level's own mates are on its Mates folder, so only **Wrist's Mates folder** carries the error bubble; the folders above
  it show none.
- The root counts the broken mate **once**, not once per level.
- In the viewport the Finger sits 8 mm away from the Hand's +X face and nothing else is off. Moving the Finger so that it
  solves pulls it to the Hand and the mate turns `ok` (do not save that).

If the numbers differ, the files were probably edited or re-saved: copy the eight files in again.
