# How we build a feature: planner, manager, workers

**The standard method for any feature that needs more than two sessions.** Set by the owner on 22 Dec 2026. It applies to DIDSA-CAD and DIDSA-VR. For one or two sessions' work,
skip the manager: plan, build, review, merge.

It gathers what earlier work taught us (section 9). Older plans describe their own arrangements; for new work, this one wins.

## 1. Who does what

| Role | Reads | Does | Does not |
|---|---|---|---|
| **Owner** | Summaries, pictures, PRs | Decides, merges, tries it on real devices | |
| **Planner** (one session) | Whatever the question needs | Investigates, writes the scope and the first briefs, then stops | Build |
| **Manager** (one at a time) | **All of the feature's documents, in full** | Checks the plan and each PR, keeps the briefs true, runs the whole-plan review, keeps the owner informed | Build features, merge, read code it has no reason to |
| **Worker** (a fresh session per brief) | Its brief and **only what the brief names** | Builds, tests, reviews its own work, opens the PR, reports | Widen the job, read around it |

"In full" means this file, the feature's scope documents and its briefs. It does **not** mean `docs/status.md` or whole source files.

## 2. The documents

| Document | Holds | Kept true by |
|---|---|---|
| `docs/<feature>-scope.md` | Evidence, the owner's decisions, stages, what was not tested | Planner, then manager |
| `docs/<feature>-worker-briefs.md` | Progress table, facts every worker needs, anything two sessions must agree on, one brief per session, the manager's hand-over | Manager. Workers update their own row. |
| `docs/roadmap.md` | A short entry pointing to both | Planner, manager |
| `docs/status.md` | At most 8 lines per finished session, added at the end | Workers |

Everything lives in the repo. A decision that exists only in a chat is lost when that session ends.

## 3. The order of work

1. **Plan.** The planner writes the scope with the owner. Whatever could sink the idea is tried first, before anyone builds.
2. **Brief.** The planner writes full briefs **only for sessions whose shape is known.** Later ones get a line each, and are written once the earlier results are in.
3. **Merge the documents to `main`,** because workers start from `main`.
4. **Check the plan** (manager, section 5) before the first worker starts.
5. **Build,** one brief per session. Every session gets its own code review (section 6).
6. **Check each PR** (manager), then the owner merges.
7. **Review the whole plan** (section 7) when the last session is merged.
8. **Close.** Fixes merged, documents say what was really built, the owner's device checks listed, the manager's session ended.

## 4. The planner's briefs

A good brief lets a session start with no questions and no exploring. Each has:

- **Goal,** in a sentence or two, and what is **not** its job
- **Read:** the exact documents, section numbers and line ranges, and nothing else
- **Where:** a table of files with line **ranges** and symbol names (line numbers drift, so always give the symbol, and say which commit they are for)
- **Build:** numbered steps, with names and data shapes that other sessions rely on written out exactly
- **Tests:** new test files and the cases each must cover
- **Done when:** something that can be checked
- **Say what you could not verify**

And around them:

- **What two sessions must agree on** (an API, a file format) goes in one place in the briefs document, not in both briefs.
- **Group work that touches the same files** into one session. Sessions that share a large file run one after another, never side by side.
- **A session should end in one PR per repo** that can be reviewed in one go. If it needs more than about ten numbered steps, split it.
- **Rules every worker follows** are in section 8. Briefs do not repeat them.
- **Every briefs document has "Reading as little as possible"** (section 11). Before you hand over, check it: each brief has line ranges, each big file it names is listed, and no brief says to read a big file or a long document whole.

## 5. The manager

**Starting.** Read this file, the feature's scope and its briefs in full. Then check the plan against the code, cheaply:

- Every file, symbol, route and test named in the next briefs exists on `main`.
- Names and shapes match between the briefs that share them.
- Each of the owner's decisions appears in a brief, or in the list of later work.
- No two sessions running together change the same large file.

Fix the documents, then record the **base commit** of each repo in the Progress table. The whole-plan review starts from it.

**For each PR:**

1. CI ran on the PR's latest commit and passed. A run that never started is not a pass.
2. Only files the brief covers are changed.
3. The worker's two reviews are in the PR body, with what was fixed and what was left.
4. Each "Done when" line is met or openly marked as not done.
5. Spot-check the one or two riskiest claims by reading that code or running that test. Do not review the whole diff again.
6. Tell the owner **merge** or **not yet, because...** in plain words, with what to try on a device.
7. Update the later briefs with what was learned.

Go back to a worker only for important findings. Small ones go to the next session in that area. If each round finds rarer problems than the last, stop and merge.

**A second full review of a PR** is worth it only for a shared format or API, or where a mistake could lose the user's work. The manager asks for it and says why.

**Reporting to the owner:** what is done, what is next, what needs a decision. Short, and without session jargon.

**Hand over early.** A long session is re-read on every turn, and that was once most of the cost. Hand over after three or four merged PRs, or sooner if the session has been
summarised once: write what is in flight, what the owner owes and the next step into the briefs document, bring it to `main`, and have the owner start a new manager.

**Starting workers.** The owner pastes the start line (section 10). The manager may start them itself only if the owner has said so for that feature.

## 6. A code review for every session

The worker does both, before saying it is finished:

1. `/code-review high` on the whole PR. Fix the important findings in **one** commit.
2. `/code-review medium` on that commit only. Fix what is important.

A small, narrow session may use `medium` then `low` if its brief says so. Anything that touches saved files, a shared format, safety or keys always uses `high`.

- **Name the target exactly:** repo path, PR number, base and commits. With two repos cloned, a review once looked at the wrong one.
- **Check that every finding is in a file the PR changes.**
- List findings you chose not to fix in the PR, with the reason.

## 7. A code review of the whole plan

Each session's review sees only its own change. Problems **between** sessions show up only when everything is together, and earlier plans found real ones this way.

When the last session is merged, the manager (a fresh one, if the current session is long) does two things:

**A. Review the code as one change.** In each repo, `/code-review high` from the recorded base commit to `main`. If unrelated work was merged in between, limit it to this plan's
files. Look hardest at what two sessions share: an API and its caller, the same rule written twice, a flag one sets and another reads, and errors passed from one to the other.

**B. Check it against the scope,** line by line:

| Question | Where the answer goes |
|---|---|
| Is every decision the owner made really built? | Briefs, "Whole-plan review" |
| Is every "Done when" met? | Same |
| What did we build differently, and does the scope say so? | Scope |
| What was never tested, or only on a computer? | The owner's list of checks |

One session fixes the important findings in one PR, then `/code-review medium` on it. For a feature of ten sessions or more, also do this at the end of each stage.

## 8. Rules for every worker

**Start**

- Start from the latest `main`, after the sessions your brief depends on are merged. Attach only the repos your brief names.
- Read `CLAUDE.md`, your brief, and what it lists under **Read**. Stop there and begin.
- If the brief is wrong about the code, follow the code and say so in the PR. If it is wrong about the **goal**, stop and ask.

**Keep tokens down**

- **Never read `docs/status.md`** (about 275,000 tokens). Add your entry after `tail -30`.
- **Never read a very large file whole;** `CLAUDE.md` lists them. `grep -n` the symbol, then read about 200 lines around it.
- Run only the tests you are working on. Run the whole suite **once** at the end, or leave it to CI if the brief says so. Keep the last lines only: `2>&1 | tail -30`.
- Do not print whole files, logs or generated output. Search or cut them first.
- Do not repeat an investigation the scope already reports.
- No separate write-up: at most 8 lines in `docs/status.md`, plus a note in the scope if you departed from it.

**Finish**

- The two reviews in section 6.
- Your row in the Progress table, in the same PR.
- One PR per repo. DIDSA-CAD merges first when both change.
- The PR says what was built, tests run with counts, what the reviews found, and **Not verified**. Never claim that something works on a phone, printer or headset unless the
  owner says it does.
- Then stop. Further work is a new session.

## 9. Which model, and why these rules

- **Strongest model:** writing scopes and briefs, open-ended or risky work (native code, solvers, shared formats, a new interaction), and the whole-plan review.
- **Mid-tier model:** work where the answer is settled and the brief is exact, and managing once every brief is written.
- The briefs' table names one for each session, with a reason. Reviews keep their level whatever the model.

| Rule | What taught us |
|---|---|
| Hand over early, keep managers light | Long manager sessions were most of the cost of the assembly tree's Phase B (`docs/assembly-tree-overhaul-scope.md` section 11) |
| Workers review the whole PR at `high`, not just their last commit | Important bugs were getting through (same section, "Owner-run chunks") |
| Group work by file | Sessions that shared a file paid to read it twice (same document, 13.1) |
| Never read the giant files | `docs/bug-report-2026-12-18-plan.md`, "Keeping tokens down" |
| Review everything together at the end | It found five more problems after each part had passed its own review (same plan, "Combined review") |

**Why there is a manager again.** Phases C and D of the tree ran without one, because a standing manager was expensive. The owner wants someone who holds the whole plan in view, so
it is back, but with a small reading list, no second full review and early hand-overs. If the manager starts costing more than a worker, that is a fault to fix.

## 10. Start lines to paste

**Manager**

```
You are the manager for <feature>. Read docs/how-we-build.md, docs/<feature>-scope.md (and any scope it names as part of the feature) and
docs/<feature>-worker-briefs.md in full, and nothing else yet. Do section 5 of how-we-build ("Starting"), or continue from the hand-over
if there is one. Then tell me in plain words: where we are, what to start next, and anything you need me to decide.
```

**Worker**

```
You are a worker for brief <X> of docs/<feature>-worker-briefs.md. Do not read that file whole. Print your part with:
awk '/^## /{p=/^## (Reading|Facts|Agreed|Brief <X>)/} p' docs/<feature>-worker-briefs.md
Follow it and section 8 of docs/how-we-build.md. Read only what the brief names. You may commit and push to your session's branch and open the PR.
Do both code reviews (how-we-build section 6) before you report back.
```

**Whole-plan review**

```
All of <feature>'s sessions are merged. Read docs/how-we-build.md, the feature's scope and its briefs, then do section 7: the combined code
review and the check against the scope. Write the result into the briefs document and tell me what must be fixed.
```

## 11. Skeleton for a briefs document

```
# <Feature>: worker briefs
Scope: ...   Method: docs/how-we-build.md

## Progress        | Session | Work | Model, effort, why | Repos | Starts when | State, PR |   (and each repo's base commit)
## Reading as little as possible  (below)
## Facts every worker needs
## Agreed between sessions        (API, file formats, names)
## Brief A ... Brief B ...
## Not yet briefed                (one line each, and what they are waiting for)
## Hand-over                      (manager: in flight, owner owes, next step)
## Whole-plan review
```

Keep the headings as they are: the worker's start line (section 10) prints its part by them. Under "Reading as little as possible":

```
The rules are in docs/how-we-build.md, section 8. For this plan:
- Do not read this document whole. Your start line prints the part you need.
- Read only the line ranges your brief gives. They are for <commit>. If a line has moved, grep -n the symbol and read as many lines from there.
- Files too big to read whole, besides those in CLAUDE.md: <file (size in tokens), ...>      (about 10k tokens or more; bytes / 4)
- Tests: only your own while working. <Letters> leave the whole suite to CI; <letters> run it once at the end, because they touch shared code.
```
