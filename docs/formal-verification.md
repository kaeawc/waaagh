# Formal verification: modeling language and checker (#479)

The question (#479, epic #478): which language and checker should waaagh's models use? The test
piece: the directory lock of `skills/orchestrate/scripts/main-sync.sh`, modelled once in TLA+
(checked with TLC) and once in Quint, before and after the #475 fix. The models and how to run
them are in [`models/README.md`](../models/README.md). The owner has since chosen TLA+ with TLC
(#485); this write-up records the evidence.

Prior art from other agent skills (pstack's create and maintain formal verification skills,
`statechart`, and `agent-formal-verify`), compared with waaagh's own gates, is in
[`formal-verification-prior-art.md`](formal-verification-prior-art.md) (#484).

Checking real runs against these models (trace validation, #481) is designed in
[`trace-validation.md`](trace-validation.md).

## Tools and versions

| Tool | Version | Source | Size |
|---|---|---|---|
| TLC | tla2tools.jar v1.8.0 (TLC2 2026.12.06, rev ee917f6), sha256 `28db9aef…62d6f1b` | github.com/tlaplus/tlaplus releases, tag v1.8.0 (pre-release, 2026-12-06) | 4.3 MB jar |
| TLC (tried first) | tla2tools.jar v1.7.4 (TLC2 2.19), sha256 `936a2620…50e88` | same, tag v1.7.4 (latest stable) | 2.2 MB jar |
| Quint | @informalsystems/quint 0.35.0 | npm | 42 MB node_modules |
| Apalache | 0.62.4, as downloaded by Quint 0.35.0 into `$HOME/.quint` | github.com/informalsystems/apalache, fetched by Quint | 188 MB |
| Java | OpenJDK 21.0.13 | Homebrew | |
| Node | 26.14.0 | | |

v1.7.4 checks the model fine, but its TLC rejects the `ALIAS` line that gives the one-line-per-step
trace, so the models use v1.8.0.

CI does not download upstream's v1.8.0: it is a rolling pre-release whose jar tlaplus rebuilds from
master, so its checksum drifts. `.github/workflows/models.yml` downloads the same verified jar
(sha256 `28db9aef…62d6f1b`) from the checksum-pinned pre-release `toolchain-tla2tools-1.8.0-20261206` of
this repository and checks that sha256. To refresh it, upload a new jar to a new `toolchain-*`
release and bump the URL and the sha256 there.

## What the checkers found

All three findings below are MutualExclusion violations: two processes between acquiring the
lock and releasing it, which for main-sync.sh means two fetches and fast-forwards at once.

The traces told below are the ones `TLC_WORKERS=1 check.sh <cfg>` prints. With several workers
TLC may print a different counterexample of the same length.

**Before #475 (SESSEE), 36 states.** The lock starts out held by a dead process. A finds it stale,
reclaims it under the mutex and takes the lock. B, which also saw the dead holder, takes the mutex
next and judges the lock again: it reads A's PID from the pid file. A finishes, and its EXIT trap
removes the lock without the mutex; A exits. B now checks A's PID: dead, so the lock is stale.
B's `rm -f` finds nothing. C makes a fresh, still empty lock dir, and B's rmdir removes it. B
releases the mutex and makes the lock itself. C, which never noticed, writes its pid and start
into B's lock and goes on. B and C are both inside. This is the CI trace: A's fetch (SE), then B's
and C's fetches overlapping (SSEE).

**With #475, no stall over 30 s: passes.** Every interleaving of three processes, with any of
them killed at any step: 46,559 states, under a second. This is a bounded result: three
processes, one run each, and time only as the stall flags; not a proof for any number of
processes.

**With #475, the 30 s mutex break: fails.** This is a real finding for the #475 review. The fix
relies on the mutex to keep the release from running while a waiter judges the lock, and breaking
a mutex by age undoes that. Two traces:

1. *The holder's release breaks it (44 states; the #475 reviewer's case).* A holds the lock. B
   takes the mutex, reads A's PID and finds A alive, then stalls for more than 30 s before reading
   the start file. A finishes; its release finds the mutex over 30 s old, breaks it, takes a new
   one, sees its own token and removes the lock (A is still alive, about to release the mutex). C
   makes a fresh lock and writes its pid and start. B resumes and reads the start file, which is
   now C's: it does not match A's start, so B judges the lock stale. This is a torn read across
   two lock dirs, the same cause as in round 2 below. B removes C's lock (the token is not checked
   on the reclaim path), removes A's mutex, and makes its own lock. B and C are both inside. (A
   multi-worker run can instead print a 44-state variant where A exits first and B finds A's PID
   dead.)
2. *A waiter breaks it (37 states; the shortest).* The lock starts out held by a dead process. A
   takes the mutex, judges the lock stale and stalls for more than 30 s before removing it. B and C
   also find the dead holder. B finds the mutex over 30 s old and breaks it. C takes a new mutex
   and reads the dead PID. A resumes, removes the lock, removes the mutex (now C's) and takes the
   lock. C judges the dead PID it read: stale. C removes A's fresh lock, and B takes the lock. A
   and B are both inside. No release is involved, so making only the release refuse to break the
   mutex would not be enough.

What would close it: the reclaimer should remove only the lock it judged. For example, read the
token in the same check, and remove only if the token is unchanged (still a check then act, but a
new holder writes a new token), or rename the lock dir aside atomically (`mv lock lock.dead.$$`)
and then check that what was moved is the lock that was judged. Any fix should go back through
`MkdirLock_fixed_break.cfg`.

**Two smaller findings, with #475.**
- *A holder that stalls over 1 min between mkdir and writing its pid (18 states).* The empty lock
  is judged stale by age, twice (outside and under the mutex). The holder then writes its files
  and goes on; the waiter removes the lock, files and all, and the next waiter takes it. Also a
  double hold, but it needs a minute-long stall between two adjacent lines.
- *PID reuse wedges the lock (5 states).* A holder is killed after writing `pid` but before
  `start`, and its PID is taken by an unrelated process. `lock_stale` treats an empty start file as
  "not stale" while that PID lives, so every waiter gives up with exit 4 until the other process
  exits. This is the bounded proxy for "a dead holder's lock is eventually reclaimable".

## #475 round 2

The lane's second round (uncommitted in the 475 worktree) changes the protocol. The mutex holds
its taker's pid, start and token and is judged by the same `dir_stale` as the lock. It is broken
only when that taker is dead, or when it has no pid and is over 1 min old: the breaker moves it
aside, removes it if its token is the one judged, and puts it back otherwise. The reclaimer
re-reads the lock's token before removing the lock, and `mutex_give` releases only its own
mutex. `Round2 = TRUE` in `MkdirLock.tla` models exactly this.

**(a) MutualExclusion: fails, 77 states (`MkdirLock_round2.cfg`, about 2.5 min).** No stall over
1 min and no failed put-back are needed; one process exits (killed) at the end of its run.
1. A takes the mutex to reclaim a dead holder's lock. B judges A's mutex while A is still
   writing it: B reads its token (empty, not yet written), then A's pid.
2. A reclaims the dead lock and gives the mutex. C takes a new mutex and writes its pid and
   start, but not yet its token.
3. B reads the start file, which is now C's, so A's PID and C's start do not match: B says
   "stale". B moves C's mutex aside. Its token is empty, the same as the empty token B judged, so
   B deletes it. C still thinks it holds the mutex.
4. A takes the lock and writes pid and start. C, under its deleted mutex, judges A's lock: it
   reads the token (empty, not yet written), then A's pid.
5. A finishes its fetch. Its release takes a new mutex, removes its own lock, and A is gone.
6. B makes a new lock and writes pid and start. C finds A's PID dead, so the lock is stale.
   C re-reads the token: still empty, the same as judged. B writes its token and starts its
   fetch. C removes B's lock and takes the lock itself. B and C are both inside.

Two root causes. First, an empty judged token "matches" an empty token, so a dir caught between
its mkdir and its token write passes the unchanged-token test, for the mutex and the lock alike.
Second, `dir_stale` reads pid and start at different moments, so they can come from two different
dirs (step 3).

**(b) Move-aside and put-back.**
- *A breaker discards a live taker's mutex, with no put-back ever failing: yes, 50 states*
  (`MkdirLock_round2_noputfail.cfg`). A holds the lock. Its release takes the mutex and writes
  its pid, and A is killed before writing start and token. B and C both judge A's mutex: an empty
  token, then A's dead PID. B moves it aside, its empty token matches, and B deletes it, rightly.
  B takes a new mutex, which has no token yet. C moves B's mutex aside; its empty token matches
  the empty token C judged, so C deletes it. C then takes a new mutex. B and C both hold it. Two
  breakers cannot both move the same mutex (mv is atomic), but this has the same effect.
- *A put-back brings back a mutex its taker already gave up: yes, 49 states*
  (`MkdirLock_round2_orphan.cfg`; nobody is killed). C holds the lock, and its release finds the
  mutex taken by A, so it judges A's mutex. A gives the mutex and exits normally, and B takes it.
  C finds A's PID dead and moves the mutex, now B's, aside. The tokens differ, so C will put it
  back. Meanwhile B finishes and calls `mutex_give`, which finds no mutex and does nothing. C puts
  B's mutex back. It now names B, alive and no longer using it, and no one breaks a live taker's
  mutex. C's release waits 35 s, gives up and leaves its lock. B then needs the mutex to reclaim
  that lock and waits on its own mutex until `--wait` runs out (exit 4). That is a stall of up
  to `--wait`, not a double hold.
- A put-back never overwrites a fresh mutex taken by mkdir: it mkdirs its own. But a taker whose
  mutex was moved away keeps writing pid, start and token into whatever mutex dir is there.

**(c) Are the documented windows the only ones? No.** The 77-state double hold in (a) and the
50-state mutex double hold in (b) need neither a stall over 1 min nor a failed put-back. The
documented window is also there: with a holder stalled over 1 min between mkdir and writing its
pid, a double hold in 26 states (`MkdirLock_round2_lockage.cfg`). A makes the lock and stalls.
B finds the pid-less lock over 1 min old, takes the mutex and judges it stale again, reading an
empty token. A writes its pid and start. B re-reads the token: still empty, so it matches. A
writes its token and starts its fetch. B removes A's complete lock, and C takes the lock. A and C
are both inside. The same
window exists for the mutex, and the lane does not document it: with a mutex taker stalled over
1 min between its mkdir and its pid write, a double hold in 59 states
(`MkdirLock_round2_mutexage.cfg`, about a minute; 10.5 min with one worker). A takes the
mutex to reclaim a dead holder's lock and stalls before writing its pid. B finds the pid-less
mutex over 1 min old and moves it aside, so A's remaining writes into it fail silently (`set -e`
is off inside `if mutex_take`) and A goes on as if it held the mutex. C takes a new mutex. A and
C both judge the same dead lock stale, and both token checks pass. A removes the lock and takes
it. C, still working from its earlier judgement, removes A's lock. B then takes the lock. A and B
are both inside.

**A candidate fix, also checked: still fails** (`R2Fix = TRUE`, `MkdirLock_round2_fix.cfg`,
75 states, 36 s). It writes the token first, so a dir with a pid always has a token. `dir_stale`
then says "stale" only if a re-read token equals the judged one, is non-empty when a pid was read,
and the dir still exists. This closes both root causes above, but TLC finds a third. `$token` is
one value per process, reused for each of that process's mutex takes. B judges A's first mutex
(token A), A gives it and later takes the mutex again to release, and B's re-read sees token A
again and breaks A's live mutex. So a fix also needs a fresh nonce for each mutex take (and each
lock take). That variant is not modelled yet.

The PID-reuse wedge is unchanged in round 2 (`MkdirLock_round2_pidreuse.cfg`, 5 states).
Modelling round 2 took about 150 lines of TLA+ and TLC found each counterexample in seconds to
2.5 minutes (the largest state space is about 30 million states).

## Comparison

| | TLA+ / TLC | Quint |
|---|---|---|
| Time to the first counterexample (pre-fix) | 0.85 s wall, exhaustive BFS, shortest trace (36 states) | `quint run`: none in 100,000 random runs (80 s) with kill-anywhere on; 9 to 17 s with it off (53-step trace). `quint verify --backend tlc`: 7.9 s, 36 states. `quint verify` (Apalache): did not finish at depth 36 in 160 s |
| Proof that the fix holds (no break) | 0.7 s, all 46,559 states | only through `--backend tlc` (4.6 s); simulation cannot show absence |
| The #475 mutex-break bug | 1.0 s | `run`: 0.6 s; `verify --backend tlc`: 7.7 s |
| Invariant, as the owner reads it | `Cardinality({p \in Procs : pc[p] = "cs"}) <= 1` | `PROCS.filter(p => ps.get(p).pc == "cs").size() <= 1` |
| Counterexample | one full state dump per step by default; with `ALIAS` and `check.sh`, one line per step with the action name, e.g. `State 26: <RelRmdir(1)> pc = <<"done", "chk_live", "try">> lock = "absent" mutex = "fresh"` | `run`: full state per step, no action names, not the shortest; `--backend tlc`: TLA+ dump of the translated module |
| CI install | a JDK (preinstalled on GitHub's ubuntu-latest and macos-latest images) and one 4.3 MB jar | Node plus 42 MB of npm packages; `verify` adds a 188 MB Apalache download and a JVM, even for `--backend tlc` |
| CI run time | about 1 s per configuration on an M-series Mac (16 workers), the seven round-1 configurations in under 10 s, and all 19 (round 2 and flock included) in about 5 min; Linux not measured here, expect a few seconds on a 2- or 4-core runner (the state spaces are small) | `run` and `verify --backend tlc` a few seconds to a minute each, plus the Apalache download unless cached |
| Writing it unaided (this lane) | about 240 lines for round 1 (463 with round 2); parsed and ran on the first try, the only fix was the TLC version for `ALIAS` | about 150 lines; two rounds of fixes (`to` is a reserved word; where `nondet` may go), and the "every variable assigned in every action" rule pushed the state into two records. The bigger cost: random simulation did not find the bug until kill-anywhere was turned off, so a Quint model needs the TLC or Apalache backend to be trusted |

How hard each was, honestly: neither was hard at this size. TLA+ was easier for me to get right,
because TLC answers "every interleaving" in a second and the frame conditions (`UNCHANGED`) are
explicit; the cost is verbosity, and the bookkeeping of which variables each action keeps is where
a mistake would hide. Quint reads more like the bash it models and its type checker catches
slips early, but its default tool, `quint run`, is a random walk that gave a false "no violation"
on the pre-fix model with deaths enabled. Its exhaustive answer comes from translating to TLA+
and running TLC, the same engine, behind a 188 MB download.

**P and Alloy.** Neither wins here. P suits message-passing state machines (the orchestrator to
engine messaging) better than shared file-system races. Alloy fits structural rules such as
lane-safety's path rules (#467), not protocols over time.

## Recommendation

TLA+ checked with TLC, plain TLA+ rather than PlusCal for small file-system protocols like this
one (one action per file-system operation maps one to one onto the script). It found the #475
bug, showed the fix holds in the no-stall case (three processes, bounded) and found the 30 s mutex-break hole, each in about a
second, with the smallest CI footprint (a JDK and a 4 MB jar), shortest counterexamples, and a
one-line-per-step trace through `ALIAS`. Pin tla2tools.jar by version and sha256 and cache it in
CI. Quint stays an option for owners who prefer its syntax, but only with `--backend tlc`, which
brings the same engine plus Node and Apalache.

## The flock replacement

After round 2 the owner chose to replace the mkdir lock with a kernel flock on an fd.
`FlockLock.tla` models it in about 60 lines. The kernel owns the lock, try-lock is atomic, and
the lock goes when the last fd to it closes, which a process's death does. With the fd closed for
children, all three properties pass in under a second (`FlockLock.cfg`): MutualExclusion, a
dead holder's lock is free at once (DeadHolderFree), and the lock is held only while a run is in
its critical section (NoOrphanHold). If a child inherits the fd, safety still holds
(`FlockLock_inherit.cfg`), but in 4 states (`FlockLock_inherit_orphan.cfg`) the holder starts a
child, then exits, and the child keeps the lock. Every waiter then times out until the child exits:
a liveness problem, not a double hold.

The limits of this claim:
- It covers one open file description on one lock file. Unlinking or recreating the lock file is
  not modelled, and that is the classic flock double hold: two holders, each locking a different
  inode at the same path. The path also changes kind, from today's directory to a plain file, so
  a leftover `main-sync.lock/` dir from an older run needs handling.
- DeadHolderFree and NoOrphanHold (without Inherit) hold by construction. Only Try adds a holder,
  and Leave, Die and KidExit remove one. So the check confirms the kernel axioms as modelled, not
  the script.
- The result is bounded: three processes, one run each.

How the #475 implementation keeps children off the lock. macOS has no flock(1), so the script
opens the lock file on fd 9 (`exec 9>>"$lock"`) and takes the lock with a perl one-liner that
calls `flock(LOCK_EX|LOCK_NB)` on that inherited fd. The lock belongs to the open file
description, so it stays held after perl exits. Every child that outlives a moment must not
inherit fd 9: the fetch and the merge run as `$(exec 9>&-; ...)`. Any new long-lived child
(the `orch_timeout` watchdog included) needs the same `9>&-`, or the orphan trace above happens.

## What the pilot showed

- **Bugs found, each by TLC in seconds.**
  - Before #475: the SESSEE double hold, reproduced as a 36-state trace.
  - #475 round 1: correct as long as no process stalls 30 s. Breaking the mutex by age, by the
    holder's release or by a waiter, gives a double hold (the reviewer's case, and a shorter one
    with no release in it).
  - Round 2: a double hold with no long stall and no failed put-back, from two causes. An empty
    judged token matches any dir with no token yet, and pid and start can be read from two
    different dirs. A breaker can also delete a live taker's mutex, and a put-back can bring
    back a mutex its taker already gave up.
  - Round 2, minor: the 1 min stall windows for the lock and (undocumented) for the mutex, and a
    PID-reuse wedge.
  - A candidate repair still failed, because `$token` is reused for each of a process's mutex
    takes.
  - The flock replacement: no double hold for three processes on one lock file, and a lock left
    held by a child when it inherits the fd (a liveness problem).
- **Time.** The first model and its pre-fix and round-1 checks took about an hour, much of it
  installing tools and comparing with Quint. Each later protocol change took 15 to 30 minutes to
  model, and TLC answered in 1 s to 2.5 min. Three rounds of review on #475 found one cause each;
  the model found the round-2 holes before that round was reviewed.
- **Recommendation.** Use TLA+ with TLC, as decided in #485. Model a concurrency protocol before
  its review, and keep the model and its configurations next to the script. Run `check.sh` in CI
  on each configuration that should pass. A protocol simple enough to verify in a page, like flock,
  is better than a clever one that needs a 30-million-state search to find its holes.

## approval-refresh.sh's lock (#486)

`models/approval-refresh-lock/ApprovalRefreshLock.tla` (about 200 lines) models `take_lock` and
the lock part of `cleanup` in `skills/orchestrate/scripts/approval-refresh.sh`, before #502, step by step. The
lock is `<git-dir>/approval-refresh.lock`, a directory with a `pid` file. A run tries three
rounds. In each, it mkdirs the lock and writes its pid; with `set -e`, a write into a missing dir
ends the run. If the mkdir fails, it reads `lock/pid` up to five times, 0.2 s apart, until it is
non-empty, and fails if `kill -0` says that PID is alive. Otherwise it renames the lock to a
unique tombstone. If the tombstone's pid is the one it read, it removes the tombstone; if not, it
moves it back (onto a lock dir made in the meantime, `mv` puts it inside that dir). The EXIT trap
removes `lock/pid` and the dir when `lock/pid` is its own PID. Paths are read as the script names
them: `lock/pid` is whatever dir is at the lock path at that moment. The model has three runs on
one worktree, any of them killed at any step, and the lock may start out left by a dead run. The
five reads are the only timing: with `PidStall = FALSE` they come back empty only when the first
and the last read saw the same thing with no stall needed, either a pid-less dir left by a dead run
or no lock dir at all while no other run is about to mkdir (the holder released and nobody took
the path for 0.8 s, an ordinary case).
`PidStall = TRUE` adds a live run stalled 0.8 s between its mkdir and its pid write. Every
configuration runs in under a second.

**MutualExclusion fails: 15 states, with no stall and no death during the run**
(`ApprovalRefreshLock.cfg`). The lock was left by a dead run X.
1. A's mkdir fails and A reads X's PID from `lock/pid`. B's mkdir fails and B reads X's PID too.
2. A's `kill -0` fails. A moves the lock to its tombstone, the pid matches, and A removes it. A
   makes the lock and writes its pid. A holds the lock.
3. B's `kill -0` on the PID it read (X) fails, so B moves the lock, which is now A's, to its own
   tombstone.
4. The lock path is free. C's mkdir succeeds and C writes its pid. A and C both hold the lock.
   (B then finds A's pid in its tombstone, not X's, and moves it back, into C's lock dir.)

This is the same class of bug as main-sync's: the stale verdict and the act on the path are
separate steps, so the act hits a lock the verdict never saw. The tombstone check catches the
wrong dir, but only after the rename has already freed the path. The script's comment says only
one contender's rename wins, and that is true. The trouble is that B's rename wins on a
different lock.

**Other questions.**
- *The lock starts out without a pid* (its run was killed between mkdir and the pid write;
  `ApprovalRefreshLock_empty.cfg`): the same trace, 15 states, with both readers going on after
  five empty reads.
- *Nobody killed, lock free at the start, 3 runs* (`_nodeath.cfg`): fails in 17 states, with no
  crash and no stall.
  1. A holds the lock and releases it. B's mkdir failed just before A's rmdir.
  2. B reads `lock/pid` five times and finds no lock dir each time, so it goes on with an empty
     pid, which skips `kill -0`.
  3. C's mkdir succeeds. Before C writes its pid, B moves C's dir to its tombstone. The empty pid
     "matches" the empty tombstone, so B removes it.
  4. B makes the lock and writes its pid. C's pid write lands in B's dir. B and C both hold the
     lock.

  C only has to sit between its mkdir and its printf while B runs about five commands. (An
  earlier version of the model did not let the reads end on an absent path, and this
  configuration passed; that pass was an artefact.)
- *The same with 4 runs* (`_nodeath4.cfg`): fails in 15 states, also with no crash and no stall.
  As above, B finds the path free and moves C's pid-less dir aside, but D makes the lock before B
  removes it. C's pid write lands in D's dir, and then D writes its own pid. C and D both hold the
  lock.
- *A run stalls 1 s between mkdir and its pid write; nobody killed* (`_nodeath_empty.cfg`):
  fails, 9 states. B reads five empty pids and goes on with an empty pid, which skips the
  `kill -0` test. A writes its pid. B moves A's lock aside and C takes the free path. (Had B moved
  it before A's write, the empty pid would have "matched" the empty tombstone, and B would have
  deleted A's lock outright.)
- *PID reuse* (`_pidreuse.cfg`): DeadHolderReclaimable fails, 2 states. An unrelated process
  takes the dead holder's PID, so `kill -0` succeeds, and every run fails with "another
  approval-refresh run is working" until that process exits. main-sync's old lock and
  device-lock compare start times; this lock does not. The invariant here only restates that
  `kill -0` passes a reused PID; the finding is that consequence, read from the script.

**The fix (#502).** The flock that replaced main-sync's lock (#499, `FlockLock.tla`), done the
way #499 did it. A run opens a new file, `<git-dir>/approval-refresh.flock`, on fd 9 and takes
`flock(LOCK_EX|LOCK_NB)` on it: once by default (a busy lock is refused at once, as before), or
polled every 0.1 s for `ORCHESTRATE_APPROVAL_REFRESH_WAIT` seconds when that is set; the old path could not be reused, because a leftover `approval-refresh.lock`
directory makes opening it as a file fail. Every child and `$(...)` run while the lock is held has
fd 9 closed, the approve command above all, so neither it nor anything it leaves in the background
keeps the lock. The mkdir, tombstone and stale-reclaim code is gone. Holding the flock, a run
judges a leftover `approval-refresh.lock` directory by its holder, as main-sync's `olddir_busy`
does: it waits while that PID is alive (and, when a start file is there, has that start time), or
while the directory has no pid file and is under 2 minutes old. Otherwise it re-reads the pid and
start, and only when they are unchanged removes them and the directory.

`models/approval-refresh-lock/ApprovalRefreshFlock.tla` models this, with an older copy that may
have left its directory alive or dead, with or without its pid. `ApprovalRefreshFlock.cfg` (deaths
anywhere, every kind of leftover) passes MutualExclusion and NoOrphanHold in 6,947 states, and
`_pidreuse.cfg` passes too: a reused PID only makes runs wait and then fail. The re-read matters.
Without it, MutualExclusion fails in 10 states: a run reads no pid, the older copy writes its pid
and the directory turns 2 minutes old, and the run removes a live holder's lock. Two residuals
with an older copy remain, as with main-sync: an older copy does not see the flock, so one
started while a new run holds it gets in (`_mixed.cfg`, 5 states), and one stalled over 2 minutes
between its mkdir and its pid write has its directory removed under it (`_stall.cfg`, 10 states).
The lock shipped shortly before the fix, so few older copies exist; the script header says to
update every copy together.

## device-lock.sh (#486)

`models/device-lock/DeviceLock.tla` (about 400 lines) models
`skills/orchestrate/scripts/device-lock.sh`. The lock is a file, `<path>`: pid, time, name, token
and start. `claim` and `release` read and write it under the guard `<path>.guard`, a mkdir mutex
with a pid file.
- `take_guard` tries up to 100 times: mkdir the guard and write `$$` to its pid file (inside
  `take_guard || exit 3`, `set -e` is off, so a failed write is ignored). If the mkdir fails, it
  reads the guard's pid, and if that pid is non-empty and fails `kill -0`, it runs `rm -rf` on the
  guard.
- `drop_guard`, the EXIT trap, runs `rm -rf` on the guard.
- `read_lock` reads the file. A lock is stale when it is older than `--stale-hours`, when its
  pid fails `kill -0`, or when that PID's start time differs from the recorded one. An empty or
  vanished file reads as time 0, so as stale.
- `claim` refuses a live lock with another name. Otherwise it runs `rm -f` on the file, creates
  it with noclobber (O_EXCL), writes it, and reads it back: name and pid its own means "claimed".
- `release` removes the file when `--token` matches, or when the name matches without
  `--token`.
- `check` reads the lock without taking the guard.

In the model, three agents each claim once, check, run a device command and release. Each
device-lock.sh run has its own PID, which is what the guard records. Death kills an agent and
its run at any step.

**MutualExclusion fails: 28 states** (`DeviceLock.cfg`, 29 s with one worker). The guard was left
by a run killed while holding it, so its pid file names a dead PID.
1. A's and B's mkdirs of the guard both fail. Both read the dead PID, and `kill -0` fails for
   both.
2. A runs `rm -rf` on the guard, makes its own, and writes its pid. A finds no lock file, so it
   creates one with noclobber. The file is still empty.
3. B, acting on its earlier verdict, runs `rm -rf` on the guard, which is now A's, and makes its
   own. A and B are both inside the guard.
4. B reads the lock file before A's write lands. An empty file reads as time 0, so B judges it
   stale.
5. A writes the lock and reads it back: "claimed". A's EXIT trap runs `rm -rf` on the guard,
   which is B's.
6. B, still acting on its stale verdict, runs `rm -f` on A's lock, creates its own and reads it
   back: "claimed". A and B both hold the device.

Three faults combine here. The guard is broken on a verdict that may be out of date by the time
of the `rm -rf`. `drop_guard` and the break both remove whatever guard is there. And `read_lock`
judges a claim caught between its create and its write as stale. noclobber does not help,
because the claim runs `rm -f` first.

**No crash is needed** (`DeviceLock_nodeath.cfg`, 45 states, 6 s). A run that exits normally
leaves a dead PID too. A claims, checks, runs its command and releases. B reads the guard's pid,
which belongs to A's release run, just before that run drops the guard and exits. B's `kill -0`
then fails. C makes a new guard, and B runs `rm -rf` on it and makes its own. C's pid write lands
in B's guard. B and C are both inside the guard. Then steps 4 to 6 above repeat with B and C: C
reads B's half-written lock as stale, removes it after B has claimed, and claims. B and C both
hold the device.

**The other questions.**
- *check* (`_check.cfg`, UseExclusion, 40 states, 111 s): two agents run a device command at
  once, each having passed `check`. A's check passes, then B replaces A's lock as above and passes
  its own. `check` is a read without the guard, so it cannot prevent this, only notice it on the
  next call.
- *Release by token or name* (`_release.cfg`, NoForeignRelease, 40 states, 100 s): yes. Steps 1
  to 5 above, and A checks and runs its command. A's release takes the guard, which is free again,
  reads its own lock, and its token matches. B, still inside its broken guard, removes A's lock,
  creates its own and claims. A's release then runs `rm -f` and removes B's lock. B goes on using
  the device with no lock file, so the next claimer gets it too. A release never frees another
  agent's claim while the guard holds, but the guard does not hold.
- *`--no-pid`* (`_nopid.cfg`): the same 28-state double hold, because the guard does not depend
  on `--pid`. By design, a `--no-pid` lock is stale only after `--stale-hours`, so a dead agent's
  lock waits that long, and a live agent's lock expires after that long.
- *PID reuse of a dead agent* (`_pidreuse.cfg`, 2 agents): DeadHolderReclaimable says no
  read_lock verdict, as its `kill -0` and start-time steps run, ever calls a dead agent's lock
  live. It passes, 1,468,560 states, 31 s. With the start-time comparison removed from the model
  it fails in 8 states (the dead holder's PID is reused between the read and `kill -0`), so the
  recorded start time is what catches reuse. A `--no-pid` lock has no such steps and is not
  covered. Three agents with PID reuse did not finish within a few minutes (over 13 GB of heap),
  so this result is bounded at two.
- *The guard wedges for good* (`_guard.cfg`, 3 states). A run killed between the guard's mkdir
  and its pid write leaves a guard with no pid. `take_guard` never breaks a pid-less guard, so
  every claim and release exits 3 until someone removes `<path>.guard` by hand.
  `_guard_pidreuse.cfg` (2 states) shows the same while an unrelated process holds the dead
  owner's PID: the guard records no start time.
- *Two agents with the same `--name`* (`_sharedname.cfg`, 30 states): one claims over the other's
  live lock, and the other's release by name removes it. This is by design (a name is one
  holder), recorded here so that it is not mistaken for a guard bug.

**What would fix it.** Make the guard a kernel flock, as main-sync did in #499: open a new file,
`<path>.flock`, on a spare fd and take `flock(LOCK_EX)` with a bounded wait. Not `<path>.guard`
itself: the wedge above, or any older copy of the script, leaves a directory there, and opening
it as a file fails. While a `<path>.guard` directory is there, judge it by its holder's liveness
as main-sync's `olddir_busy` does: wait while its pid is alive (an older copy does not see the
flock), and remove it once its holder is gone or it has no pid and is old. The guard is held only
for a few file operations, so the flock fits it well. That removes the stale break, the
`rm -rf` of another run's guard, the pid-less wedge and the guard's PID-reuse wedge. Once the
guard really excludes, the empty-file read can no longer race a claim, because only `check`
reads without the guard, and for `check` a "not owned" during a claim is a safe false negative.
The lock file itself, which outlives the run, keeps its PID and start-time liveness test.
**The fix (#503), as implemented and modelled.** `FlockGuard = TRUE` runs the new script for every
agent not in `Old`.
- `take_guard` polls `flock(LOCK_EX|LOCK_NB)` on `<path>.flock` (fd 9). Holding the flock, it also
  takes the old guard directory, so older copies still exclude against it. It runs `mkdir`, writes
  `start` (its start time; older copies ignore it), writes `pid` (`$$`, the format older copies
  read), and reads both back. If the `mkdir` fails, it judges the directory that is there:
  - With no pid file, it waits until the directory is 10 s old, then runs `rm start` and `rmdir`.
    The `rmdir` fails if a pid has landed in the meantime.
  - If the pid's holder is alive (`kill -0` or `ps -p`, and the start time matches when one is
    recorded), it waits.
  - Otherwise it re-reads pid and start, and removes them and the directory only if they are still
    the ones it judged.
- `drop_guard` removes the directory only while its pid and start are the run's own. The kernel
  drops the flock when the run ends, by `kill -9` too.
- `read_lock` treats an empty or partly written lock file as held until it is 10 s old.
- `claim` and `release` remove the lock file only if it still reads as it did when judged.
  `claim` writes the whole lock to a temp file and `link(2)`s it into place, and its read-back
  also compares the token.

The 10 s ages are environment steps. They are allowed only once no live run is between its
`mkdir` and its pid write, or between its create and its write of the lock. Every child and
`$(...)` closes fd 9 while the flock is held; device-lock-gaps.bats checks this with a stub per
command that leaves a sleeping child behind.

Results with one worker:
- `DeviceLock_flock.cfg` passes MutualExclusion, UseExclusion, GuardExclusion (at most one run
  inside the guard), NoForeignRelease, DeadHolderReclaimable and DeadGuardBreakable: 536,952
  states, 12 s. It has three agents, deaths at every step, and every kind of leftover guard
  directory (an old run's, a pid-less one, a new run's). The lock starts as a dead agent's lock,
  an empty file, or no file.
- `DeviceLock_flock_pidreuse.cfg` passes the same properties with PID reuse: two agents, 865,072
  states, 23 s.
- With the flock taken away (the directory alone, as the new script handles it), GuardExclusion
  fails in 18 states: two runs both break one aged pid-less directory. So the flock is what
  excludes, and the directory is only for older copies.

**Residual with older copies** (`DeviceLock_flock_mixed.cfg`: agent 1 runs the old script, 2 and 3
the fix; nobody is killed): MutualExclusion fails in 53 states. The old copy reads the pid of new
run B's guard just before B exits, so its `kill -0` verdict is out of date. A new run takes the
flock and makes its guard, and the old copy's `rm -rf` removes it. The old copy and the new run
are then both inside. The same race exists between two old copies (`DeviceLock_nodeath.cfg`), and
the new script cannot close it, because it lives in the old copy's break. Two more paths lead to
the same double hold:
- The reverse, in the new copy's break. Between its re-read of a dead guard's pid and start and
  its `rm -f pid start; rmdir`, an old copy can rightly break that guard and take it again. The
  new copy then deletes the old copy's fresh guard. The model has this window (`NChk`, then
  `NRm`).
- The 10 s rule for a pid-less guard. It assumes an old copy writes its pid within 10 s of its
  `mkdir`. An old copy stopped longer in between (SIGSTOP, a suspended host) has its guard
  removed, and its later pid write fails without the old copy noticing. `GuardAges` encodes the
  assumption, so the model does not cover a stopped old copy.

Update every copy together. The device-lock.sh header says so.

Limits: `Die` always kills an agent together with its run, so a device-lock.sh run killed or timed
out while its agent lives is not covered. An old-format guard (pid, no start) whose PID was reused
is still waited on while the unrelated process lives, because that format has no start time.

