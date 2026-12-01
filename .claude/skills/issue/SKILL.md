---
name: issue
description: 'Take a GitHub issue from ticket to merged PR — scope note, branch, implement, tiered verification, PR. Use when asked to pick up, plan, or implement a numbered issue (e.g. "/issue 62", "implement #62", "pick a fun open issue and build it").'
---

# Issue → PR

The standard delivery loop for this repo. `$ARGUMENTS` is the issue number, if given.

If no number was given, run `gh issue list --state open` and propose one, ranked
by what unblocks the most other work. Wait for a pick before step 1.

## 1. Read the whole ticket

`gh issue view $ARGUMENTS --comments`

Comments frequently contain the real acceptance criteria and revisions to the
original body. Read them.

## 2. Scope note

Post this, then carry on to step 3:

- **Scope**: 2–3 bullets of what you will change.
- **Also fixing**: cleanups you expect to make in the files this change touches.
- **Acceptance checklist**: functional requirements as testable bullets; every
  tvOS focus path that must still work; visual details that must not regress;
  exactly what the user needs to check on device.
- **Open questions**, if any.

Stop and wait only if an open question is a product or design call that is the
owner's, or if the answer would change what gets built. Otherwise keep going;
the owner can redirect from the note.

## 3. Branch

```bash
git checkout main && git pull && git checkout -b <type>/<slug>
```

`<type>` is `feat`, `fix`, `perf`, or `chore` — match the recent history.

## 4. Implement

- Load the `swiftui-specialist` skill before writing SwiftUI.
- Match the surrounding code's idiom, comment density, and naming.
- Finish every acceptance criterion and every real gap you find. Nothing is
  deferred for convenience.
- Improve the files you are already editing: fix the smell, in its own commit.
- Leave unrelated files alone. If one needs work, ask whether to do it now.
- No new abstractions for one-time operations.

## 5. Verify — cheapest tier that can fail on this change

See the tier table at the top of the `Makefile`.

- `make test-host` (~5s) after edits to JellyfinKit logic.
- `make test-only ONLY=<target>` (~23s) for DesignSystem/Features changes.
- `make build` for anything that could break the tvOS build.
- `make format` before you call the change done. Non-negotiable — CI lints it.

**Never run `make test` mid-iteration.** CI runs both venues on every PR
(`.github/workflows/tests.yml`); the full local suite is a pre-merge check only.

**Do not** write probe tests, print-based measurement harnesses, or key-event
robots to verify visual or focus-feel behavior. None of them work on this
codebase and each one has cost a session. To measure a threshold, bisect the
constant and read pass/fail.

For a tvOS or visionOS change whose result is a flow or on-screen text, run
the `sim-ui-check` skill first and hand the screenshots over. Ask for device
time only for appearance, focus feel, or what the check couldn't reach.

### Focus-engine check

If the change touched scrolling, opacity/fades, snapping, layout offsets,
`.disabled`, or navigation state, list in your summary which elements remain
focusable and where default focus lands on appear. This class of regression is
invisible to every test in the repo.

### Two-strike rule

If two attempts at the same bug have failed, **stop**. Do not attempt a third
blind fix. Summarize what's been ruled out, state the top remaining hypotheses
with the cheapest discriminating test for each, and hand back for a screen
recording or a direction call.

## 6. Commit

Split into clean logical commits — one concern each. Show `git diff --staged`
before writing the message if there's any ambiguity about what's included.

## 7. PR, then stop

```bash
gh pr create --fill   # link the issue in the body: "Closes #N"
```

Then **stop and hand over for review**: the `sim-ui-check` screenshots if
step 5 ran one, plus exactly what still needs a device check, if anything.
Do not start the next thing,
chase a tangent, or open follow-up investigations before the PR exists.

## 8. After merge

Leave the local branch in place; the owner cleans up merged branches.

Nothing should be left over. If the owner chose to postpone something you
asked about in step 4, file it as an issue with repro steps, acceptance
criteria, and a size estimate.

## Conventions

- To update an issue, `gh issue edit` the **body**. Only comment if asked to comment.
- Milestones are horror-movie names and are fun groupings, not versions or dates.
  Sequencing comes from Priority/Size on project board #4.
- Never remove an existing accessibility trait or modifier (`.isButton`, etc.)
  unless explicitly asked — several are placeholders for planned work.
