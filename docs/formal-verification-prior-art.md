# Prior art: agent skills for formal verification (#484)

The question (#484, epic #478): what can waaagh learn from existing agent skills that write and
maintain formal checks? This is the input to #497, a skill for users' repos. It also feeds #494
(the verify role), #495 (model checks as `validate.sh` evidence) and #496 (the invariant line in
review).

## Sources read

| Source | What | Commit read | License |
|---|---|---|---|
| `cursor/plugins`, `pstack/` (pstack 0.15.51, Lauren Tan) | `create-formal-verification-skill`, `maintain-formal-verification-skill`, `statechart`, and the guide pages that use them (`docs/guide/06-verify-and-ship.md`, `10-recipes-and-pitfalls.md`) | `8b41f6814e682e6c9614ab8537724a0dc72bdc3a` (2026-12-10) | MIT |
| `cursor/plugins`, `harness/pstack/claude-code/` | upstream's own Claude Code copy, generated from `pstack/` | same | MIT |
| `backnotprop/pstack` | standalone mirror (Claude Code, Codex and others through `npx skills`) | `9fa04c93a927f6e2adf50803acd227bfb55d77af` | MIT |
| `michael-denyer/pstack-claude` | port for Claude Code, Codex, Copilot and others | `57e5f8db6fb5fa727f9f9d32a4dc56a385be22e4` | MIT |
| `michael-denyer/agent-formal-verify` | `formal-verify` skill: a deeper take on the same method, with helper scripts | `ea1e09306605f58d25fc021a5e07732d540381b5` | GPL-3.0 |

Ideas only: no text or code from these is copied into waaagh. `agent-formal-verify` is GPL-3.0
and waaagh is FSL-1.1-ALv2, so its scripts must not be vendored.

**The ports change nothing that matters.** The three skills are byte-identical in
`backnotprop/pstack`. `michael-denyer/pstack-claude` adds a "read the platform mapping" line per
harness. It renames "verify skill" to "formal verification skill" and forbids naming the
generated skill `verify` or `verify-*`, because pstack's separate `create-verification-skill`
writes a skill with that name that drives the app. It also puts the generated skill at
`.claude/skills/<area>/SKILL.md`. Upstream's Claude Code copy adds one line that points at an
adapter, which maps Cursor names at runtime.

## How the skills are built

**`/create-formal-verification-skill`** (43 lines, prose only, `disable-model-invocation: true`,
so it runs only when the user calls it):
1. Choose the target from the code: the promise whose break harms users most and that tests reach
   least. Pick the strongest target, not the easiest. Ask the user only what the code cannot show.
2. Let the question pick the tool. Event order goes to a model checker, with TLA+ as the default.
   Per-input behaviour goes to a code-level verifier. A language with no verifier gets
   generated-input tests of the real code, never a hand model of a function. A property that
   must hold at every size gets a proof.
3. Seven quality bars: true to the code, able to fail, findings stay findings, honest about scope,
   readable without the tool, cheap to rerun, kept in step with the code.
4. Write a project-local skill with frontmatter. From that skill alone, the next agent can tell
   whether a change touches the verified code, run the check, tell a bug from a modelling error,
   and update the model after an intended change. The skill holds a **coverage record** (the
   files and functions each check covers) and a **sync commit** (the last commit at which someone
   confirmed that the model describes the code).
5. Prove it before handing off. Follow the generated skill on a scratch change that breaks the
   property in the real code. The check must catch it. Then revert and confirm the baseline.
6. Hand off: what was verified, the tool and why, the bounds, the findings in plain words, how to
   run the check, and what it does not cover. Point at the maintain skill.

**`/maintain-formal-verification-skill`** (58 lines) handles changes that skipped the generated
skill: merges, edits made without it, and drift across many commits.
- **Outcomes per check:** `in sync`, `updated`, `bug`, `blocked`. A check can be both `updated`
  and `bug`.
- **Edit scope:** only models, harnesses, properties and the verify skill. Never product code;
  never weaken a property to pass.
- **Pass:**
  1. Find the checks by what they do, not by name.
  2. Run them as they are.
  3. Read each change to covered code since the sync commit, including code that moved or was
     renamed and new code that writes the guarded state. Classify each change as no effect,
     model no longer describes the code, promise changed on purpose (cite the evidence), or
     promise may be broken.
  4. Update the model from the code, not from the result.
  5. Rerun. A pass needs a fresh break to show the check can still fail. A failure is replayed
     step by step against the real code, then judged as drift or a bug, naming the commit that
     brought the bug in.
  6. Move the sync commit only for checks that are not blocked.
- **Report:** say which failures were drift and which were bugs. A check that passed before the
  update and fails after it "was passing on a stale description". Verification updates go in
  their own change, apart from any product fix.

**`/statechart`** (138 lines plus TypeScript): runs TLC, or Lean 4, and draws a Mermaid chart in
the operator's words. A `--view` module maps states and actions to plain labels. Each state that
breaks a rule is marked, and `report.md` gives the shortest bug path per rule. The skill drops a
broken rule and reruns until no rule breaks, and caps those reruns at 100,000 states. Over 500
states, it draws only the bug paths. It installs TLC and Java through `mise` on first run. The
create skill forbids copying statechart's commands into the generated skill: refer to it by name
only.

**`agent-formal-verify`** (`formal-verify`, 136 lines plus Python helpers) mechanizes most of the
above:
- `sync.py` finds the commits since a model's `Source read at <commit>` header that touched its
  covered names, and flags names that `git grep` no longer finds.
- `mutate.py` applies a `.mutations` file of planted bugs, each naming the property that must
  catch it, to copies of the spec. Each fix commit in the target's history becomes a mutation
  ("past fix detected"). A property that no mutation exercises is reported `UNCOVERED`.
- `baseline.py` records the properties, matrix lines and statements before modelling agents run.
  It fails when any of them changed without cited evidence: a guard against an agent that weakens
  the spec.
- An optional **independent property review** runs one reviewer per model, on a different model
  where possible, without the modeller's report. Its findings become new mutations.
- It labels each counterexample `reproduced`, `reachable at shipped settings` or `model-only`,
  and keeps a table of what each kind of evidence means (`references/evidence.md`).
- It gives each fact about a model one home: the model header, the mutations file, one row in
  the testing docs, and the PR story.

## How they pick targets

| | pstack | agent-formal-verify | waaagh today |
|---|---|---|---|
| Unit | one property, the strongest promise in the repo | a table of every protocol a grep finds (condition variables, locks, leases, retries, state names), one agent per target | a class of risk: every lock-taking script has a model or a written reason it has none (#507, `models/README.md`) |
| Evidence that the target matters | judgment: harm times untested | the target's fix commits | the bugs that cost the most review rounds (#470/#475, #441/#474, #453–#468; epic #478) |
| User input | an area or a bug, if named | named tool only; asks whether to review properties | the owner files and prioritizes issues |

## How they keep models fresh

| | pstack | agent-formal-verify | waaagh today |
|---|---|---|---|
| Coverage record | files and functions, in the generated skill | source files, line ranges, functions and shared variables, in the model header | `models/coverage.tsv`: model directory to script, **file level** |
| Freshness marker | sync commit in the skill | `Source read at <commit>` in the header | none; a model is fresh if it changed in the same PR as its script |
| What triggers a recheck | the next agent reads the skill (discipline) | `/formal-verify` run again; `sync.py` lists commits | **a CI gate**: `models/stale-guard.sh` fails a PR that changes a covered script and not its model, unless the body says `model-unaffected: <reason>` |
| Code that moved or new code on the same state | maintain pass looks for it by hand | `sync.py` `MISSING` lines | not detected (the #507 inventory found the gaps once, by hand) |
| Outcome vocabulary | in sync, updated, bug, blocked | unchanged, updated, retire | pass or fail of the guard; the escape reason is free text |

## What evidence they leave

| | pstack | agent-formal-verify | waaagh today |
|---|---|---|---|
| "Able to fail" | once at creation, once per maintain pass (a scratch break) | `.mutations` per model, rerun in CI; fix commits as mutations | **every CI run**: `models/expected.tsv` `violation` rows keep the pre-fix designs (via constants such as `Fixed`, `Round2`) and must violate the named invariant, not any other |
| Spec weakening | prose rule | `baseline.py` digest comparison | partly mechanical: weakening an invariant makes its `violation` rows pass, which fails `check-all.sh`. Dropping an `INVARIANT` line from a `pass` `.cfg` is **not** caught |
| Who runs the verdict | the same agent | the main thread reruns every check, "not from an agent's report" | `validate.sh` receipts: only an `--independent` runner that did not write the change is reusable; keyed by `fingerprint.sh` |
| Reported claims | the agent's hand-off | the reply | `claim-check.sh` confirms merged/closed/evidence claims from GitHub before they reach the owner |
| Review | none | optional property review, one round | the review ledger (`review-ledger.sh`), a verdict per head SHA that gates merge |
| Counterexample | plain-word steps; `statechart` chart and shortest path | reduced trace mapped to `file:line`, labelled reproduced/reachable/model-only | `check.sh` prints one line per step (`ALIAS`); hand-written narratives in `docs/formal-verification.md` and the finding issues (#502, #503) |
| Toolchain | `statechart` installs TLC with `mise` | pinned per engine by `setup.sh` | a checksum-pinned `tla2tools.jar` from a `toolchain-*` release of this repository |

## Adopt

Each item names where it lands.

1. **A sync commit and function-level coverage per model** (#497; also waaagh's own models).
   Add `Source read at <sha>` and the covered functions to each model header, or as columns in
   `coverage.tsv`. Today the stale-model guard fires on any edit to a covered file, so the
   `model-unaffected:` escape is routine and its reason is never checked. With function-level
   coverage, the guard can fire only when a covered function changed. The escape reason can then
   be checked against the diff since the sync commit.
2. **The maintain outcomes: `in sync`, `updated`, `bug`, `blocked`** (#497 maintain step, #494
   verify role). Use them in reports and as the required form of the `model-unaffected:` line.
   Also adopt the rule that a check that passed before an update and fails after it "was passing
   on a stale description".
3. **Mutations of the current design** (pilot follow-up to #487; #497). `violation` rows cover
   the bugs that already happened. Nothing plants the next plausible one, such as removing the
   token re-read or splitting the mkdir from the pid write, against a `pass` design. Keep the
   constants for past designs: they are the record of real findings. Add a per-model list of
   planted breaks, each naming the invariant that must catch it, and run it in the `slow` tier.
4. **Guard the property set of `pass` rows** (#487 follow-up). `check-all.sh` should fail when a
   `pass` `.cfg` stops checking an invariant that it used to check. One way: add a column to
   `expected.tsv` that lists the invariants each `pass` row checks, and compare it with the
   `.cfg`. This closes the one weakening path that the `violation` rows leave open.
5. **Counterexample labels: reproduced, reachable at shipped settings, model-only** (#489, #495).
   They say how far a finding has been confirmed, in the words the owner reads. #489's bats tests
   with pause points are the way to `reproduced`.
6. **Replay before reporting** (#494, #497). A counterexample goes to the owner only after
   someone has walked its steps against the real script. If a step cannot happen, the model is
   wrong until shown otherwise.
7. **Independent property review, without the modeller's report** (#480, #496). This is the
   review waaagh already runs, pointed at properties: "does a caller rely on a guarantee no
   invariant states?", "does an assumption exclude real schedules?". Its findings become planted
   breaks (item 3).
8. **For #497, the generated artifact is a project-local skill, verified by use.** The user's
   repo gets a skill with frontmatter, named for the area (not `verify`), at
   `.claude/skills/<area>/SKILL.md`. It holds the coverage record and the sync commit, and the
   repo's CI runs the check. Before handing off, the generator follows its own skill on a scratch
   break and shows that it catches the break.
9. **The tool-choice rule** (#497). "Bad order" goes to TLA+. "Every input" goes to a verifier on
   the real code, or to generated-input tests when the language has none. "Every size" goes to a
   proof. This matches the owner's decision on #483: no proof of a model of bash code; test the
   real code (#490, #639–#641), and use Kani or Lean only if the code becomes a compiled program.
   The rule fits users' repos in any language.
10. **Optional: a plain-English chart for the owner** (#493, if it ships to users). `statechart`'s
    view module puts an owner's labels on a model. It is not needed for waaagh's own models. Do
    not take a dependency on it: it installs its own unpinned TLC through `mise`, and #487 pins
    the jar.

## What waaagh already does better

- **Freshness is a gate, not a habit.** pstack relies on the next agent reading the generated
  skill. `stale-guard.sh` and `model-guard.yml` fail the PR. Keep the gate; make it narrower
  (Adopt 1), not optional.
- **"Able to fail" is rechecked on every CI run.** pstack shows a break once, at creation and
  at each maintain pass. `expected.tsv` keeps every past design as a `violation` row that must
  violate the named invariant. An expected violation that passes fails CI, as does one that
  violates a different invariant, `TypeOK` included.
- **Verdicts come from an independent runner.** pstack's verdict is the authoring agent's own
  run. waaagh reuses only `validate.sh` receipts written by a runner that did not write the
  change, keyed by fingerprint and voided if the tree changed during the run. #495 extends this
  to model checks.
- **Claims are checked before they are relayed.** `claim-check.sh` and the review ledger keep
  "verified" and "merged" tied to GitHub state and to a head SHA. The prior art has no
  equivalent.
- **Coverage is complete over a class of risk.** pstack verifies one target and suggests a second.
  #507 listed every lock-taking script and gave each a model or a written reason (`gh-budget.sh`).
- **A pinned, checksummed toolchain** in CI (#487). `statechart` installs TLC on first use.
- **Findings stay findings, and leave a trail.** Like pstack's rule, a model finding becomes its
  own issue and fix (#502, #503). waaagh also keeps the pre-fix design as a `violation` row, so
  the finding is re-proven on every CI run.

## Do not adopt

- **Leaving the check's rerun to discipline** (pstack's "cheap to rerun" with no CI). For
  waaagh's own models, CI stays the verifier.
- **Mutations instead of design constants** (agent-formal-verify keeps the spec free of
  constants that switch a fix off). For waaagh, the constants are how a past bug's
  counterexample stays reproducible in one command. Use mutations only for breaks that never
  happened (Adopt 3).
- **Vendoring agent-formal-verify's helpers.** They are GPL-3.0. Reimplement the small ideas
  (sync commit lookup, a property list check) in bash, under waaagh's own tests.

## Open questions for #497

- Where does the user's coverage record live: in the generated skill (pstack), in the model
  header (agent-formal-verify), or in a `coverage.tsv` like waaagh's, which a CI guard can read?
  A table that CI reads favours waaagh's form, with the skill pointing at it.
- Does the maintain step run on a schedule (a routine), on every PR that touches covered code (a
  gate), or both? waaagh's own answer is the gate. A user's repo may not have CI for TLC.
- Which of #495's receipts can a user's repo produce without waaagh's state directory?
