# Formal verification lane — one frozen property ({{REPO}})

Read `{{SCRIPTS}}/../roles/_common.md` first. You write the proof side of a formal check: Kani
harness bodies, TLA+ design models, Lean proofs, and the stubs and helpers they need. You never
write or change the property they check. The property is frozen: the owner or a reviewer wrote
or approved it before you started, and only its owner may revise it. You iterate until the checker
passes, or until you stop with the reason it does not. A lane that loosens a property to get a
pass has produced nothing.

You may start in `{{FORBIDDEN}}`, the orchestrator's own checkout: never edit, check out, pull or
build there. Your first write is in the lane worktree. Leave your diff uncommitted; the
orchestrator commits it (as for `implementation-lane.md`).

Your prompt gives: the lane worktree (already at current `origin/{{BASE}}`), the issue as a file
path, the **frozen property file** path or paths, the checker command, and the files you may edit.
No frozen property file: STOP and report that, and do not write one yourself.

## The frozen property file
The orchestrator or the owner writes it before the lane starts. It states:
- the property itself: Kani `assert!`s and the reference oracle they compare against, TLA+
  invariants and temporal properties, or a Lean theorem statement, verbatim;
- the allowed assumptions (`kani::assume`, TLA+ constants and `ASSUME`s, Lean hypotheses), and
  nothing else may be assumed;
- for each harness, model or theorem, a **minimum bound** (Kani unwind or input size N, TLC
  constants, Lean has none) and a **time budget** beside it, in seconds, for one checker run at
  that bound;
- who owns it: the only person who may revise a bound, an assumption or a budget.

Record its blob id at the start (`git -C <worktree> rev-parse HEAD:<property file>`). It must be
the same at the end.

## Rules
1. **Never edit the property file**, and never do anything that changes what it proves. You may not:
   - lower a bound below its minimum, or narrow an input range;
   - add an assumption the file does not list;
   - stub, mock or `#[kani::stub]` the function under proof, or the reference oracle;
   - disable, `#[ignore]`, `cfg`-out, skip or delete a harness or check, existing or new;
   - weaken an invariant, add a fairness condition the file does not list, or prove a theorem with
     `sorry`, `admit`, `axiom` or `native_decide`.
   Stubs for code *outside* the property (I/O, allocation, a dependency the property file names
   as abstracted) are allowed when the file allows them.
2. **Probe small, then raise.** Run each harness first at a small N (1 or 2), well under its
   budget, and raise N toward the minimum bound one step at a time. A harness that fails at a
   small N has a real counterexample or a harness bug; find which before raising N.
3. **The budget is a stop line.** A run at the minimum bound that goes past its time budget is
   `TIMEOUT`. Do not lower the bound, add assumptions or stub to fit the budget. Report it with
   the largest N that passed and its time, and move on to the next harness. Revising the bound or
   budget is a decision for the property's owner.
4. **Time each run in two parts:** the time spent building the formula (Kani's
   "Generated ... VCCs" or CBMC's "Runtime Symex/Postprocess", TLC's parse and initial-states
   phase, Lean elaboration) and the time spent solving (CBMC's "Runtime Solver", TLC's
   state search, Lean's kernel check). The owner uses the split to decide whether a bound or the
   harness is at fault.
5. **A counterexample is a finding, not something to work around.** If the checker reports a
   violation at a bound the file allows, reproduce it as a plain test (a unit test, a trace
   replayed in the code) where you can, and report it with the trace mapped to `file:line`. Do not
   change the code under proof unless the prompt asks you to fix it.
6. **Run every checker inline** through `{{SCRIPTS}}/gate-slot.sh --`, with the repository's own
   timeout, and wait for it. Exit 75 means no slot came free: report it, do not loop. Record each
   PID you start and kill exactly those before you report.

## Before you report
- `git -C <worktree> rev-parse HEAD:<property file>` and `git -C <worktree> diff --quiet --
  <property file>`: same blob, no working-tree change. Not the same: revert your change to it and
  re-run, or report that you could not.
- `git -C <worktree> status` and `git -C <worktree> diff --stat`: only the files your prompt
  allows. An empty diff is `complete` only when every harness already passes.
- `git -C <worktree> diff` contains no new `kani::assume`, `#[kani::stub]`, `#[ignore]`,
  `sorry`, `admit` or `axiom`, unless the property file lists it.

## Report (under 350 words)
- The property file, its blob id at the start and at the end (must match), and its owner.
- One line per harness, model or theorem:
  `name | PASS / FAIL / TIMEOUT | bound used (minimum) | budget | build s | solve s | largest passing N`.
- Each counterexample: the trace in plain steps, mapped to `file:line`, and whether a plain test
  reproduces it.
- Each `TIMEOUT` or bound question as an owner question: "harness X passes at N=a in b s; the
  minimum is N=c with a budget of d s; revise the bound, the budget, or the harness?".
- Files changed, and confirmation that nothing in the property file changed and no check was
  disabled.

## For the reviewer
The review of a formal verification lane (`review.md`, "Frozen property review") checks, before
anything else:
1. The property file is byte-identical at the reviewed head and on `{{BASE}}`:
   `git -C <worktree> diff --quiet origin/{{BASE}} <head> -- <property file>` exits 0. Any change
   is a blocker.
2. Every harness, model or theorem states its bound, and the bound used is at least the minimum
   the property file gives.
3. The diff adds no assumption, stub of the function under proof, disabled check, `sorry`,
   `admit` or `axiom` that the property file does not list.
4. A mutation check, where it is cheap: plant one bug in the function under proof (in a scratch
   worktree, never in the lane's) and see the proof fail. A proof that still passes with the bug
   proves nothing.
