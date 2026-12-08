-------------------------- MODULE ApprovalRollback --------------------------
(***************************************************************************)
(* One run of skills/orchestrate/scripts/approval-refresh.sh in a PR's     *)
(* worktree, from its dirty check to the end of its failure rollback (or   *)
(* the `next:` line's add and commit on success), with #474, #517 and     *)
(* #491's fixes, with a lane writing to the same worktree at any moment.   *)
(* The lock (models/approval-refresh-lock) keeps out a second run, not a   *)
(* lane.                                                                   *)
(*                                                                         *)
(* Paths: A, the approvals paths (APPROVALS_FILE and APPROVALS_DIR as      *)
(* one); M, a path the base merge changes; O, a path it does not. Each     *)
(* path has a content in the index (idx) and in the worktree (wt), and in  *)
(* each commit's tree: "base" (the PR head's), "merged" (origin/<base>'s,  *)
(* M only), "run" (the approve command's write, A only), "conflict" (the   *)
(* markers of a conflicted merge, M only) or a lane's write (LaneVals).    *)
(* Commits are a log: author ("pr", "run" or "lane"), parent, tree; HEAD   *)
(* is an index into it. The PR head is commit 1. git status is the pair    *)
(* <<index differs from HEAD, worktree differs from index>> per path.      *)
(*                                                                         *)
(* The run, one step per git command (each atomic; the lane's steps fall   *)
(* between them):                                                          *)
(*   check   `git status --porcelain` empty, else fail (nothing to undo);  *)
(*           afp, read just before it, is approvals_fp of a clean A, and   *)
(*           afp_at="the dirty check"                                      *)
(*   before  reset_to=$(git rev-parse HEAD)                                *)
(*   merge   `git merge --no-edit origin/<base>`: refused, changing        *)
(*           nothing (exit 2, no MERGE_HEAD), when the index differs from  *)
(*           HEAD or the worktree's M does; a conflict (Conflict, or a     *)
(*           lane commit changed M) leaves MERGE_HEAD and markers in M;    *)
(*           else the run's merge commit, merge_sha, and reset_to becomes  *)
(*           its first parent (the HEAD it was made on)                    *)
(*   abort   only with MERGE_HEAD: `merge --abort` (reset --merge to HEAD: *)
(*           every path whose index differs from HEAD gets HEAD's content  *)
(*           in index and worktree, unless one of them also has an         *)
(*           unstaged change: then it refuses); then fail                  *)
(*   snap0   snap_before (status outside A)                                *)
(*   recheck approvals_fp differs from afp: fail; else afp_at=""           *)
(*   cmd     the approve command: writes A ("run") or not                  *)
(*   cmdexit afp=$(approvals_fp) afp_at=...; exit non-zero: fail (RunFail) *)
(*   snap1   snap_after differs: fail                                      *)
(*   parse   any later check fails (RunFail), else success                 *)
(*   add     next: `git add -- A` (only when A's status is not empty)      *)
(*   commit  next: `git commit -- A` (A's worktree content; other staged   *)
(*           paths stay staged and uncommitted)                            *)
(* fail calls rollback; a TERM, INT or HUP runs `exit 143` and the EXIT    *)
(* trap's cleanup calls it:                                                *)
(*   rb_pre  (fail) rollback's guard, then trap '' TERM INT HUP            *)
(*   cl      (EXIT trap) cleanup's rm, rollback's guard, then the trap ''  *)
(*   rb_abort  MERGE_HEAD there: `merge --abort` (as abort)               *)
(*   rb_cur  cur=$(git rev-parse HEAD)                                     *)
(*   rb_fp   afp_at set and approvals_fp differs: leave A                  *)
(*   rb_restore  `checkout HEAD -- A; clean -fd -- A`                      *)
(*   rb_head cur = reset_to: done; cur = merge_sha: `reset --keep          *)
(*           reset_to` on the HEAD of now: refused when a path that        *)
(*           differs between the two trees has a local change (index or    *)
(*           worktree); else HEAD = reset_to, those paths get its content, *)
(*           every other path's index gets it too (a staged change is      *)
(*           unstaged; its worktree content stays); else HEAD moved: done  *)
(* A signal is acted on between two commands. Before reset_to is set the   *)
(* run just exits. From merge to parse (and rb_pre) it goes to cl. Its     *)
(* trap ignores TERM, INT and HUP before its `exit`, so from cl on every   *)
(* later one is ignored (before #491 a second one in cl ended the EXIT     *)
(* trap: no rollback). The git semantics above were checked on git 2.x     *)
(* (#491).                                                                 *)
(*                                                                         *)
(* The lane: edits a path in the worktree (LaneEdit, LaneVals), stages its *)
(* own edit (LaneStage), commits (`git commit -a`, LaneCommits times),    *)
(* during the rollback's own steps too only with LaneInRb. It              *)
(* touches A only in the phases ApprWindow names: "pre" (from the check to *)
(* recheck), "cmd" (from recheck to cmdexit: the run cannot tell its       *)
(* writes from the approve command's) and "post" (after cmdexit).          *)
(*                                                                         *)
(* Not modelled: untracked files (clean -fd is the checkout of A here),    *)
(* the content of a JSON list (parse fails or not), stale-removed's rm (a  *)
(* write of A by the run like the command's), the fetch, the fast-forward  *)
(* of a reused worktree, SIGKILL (no trap at all), a fast-forward or       *)
(* already-up-to-date merge (the script resets to the pre-merge HEAD, or   *)
(* not at all, there), an exit by set -e, the reads after the merge (a    *)
(* lane commit before `rev-parse HEAD` gives merged=no: safe; the base tip *)
(* is read once before the merge), a conflict's cleanly merged paths (a    *)
(* lane's staged O stands for them). The approve command's                 *)
(* own write of A over a lane's is not counted as a discard: rewriting A   *)
(* is its job; the invariants are about the script's git commands.        *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
  LaneEdit,     \* the paths a lane may edit: subset of {"A", "M", "O"}
  LaneVals,     \* the contents a lane may write: non-empty subset of {"L1", "L2"}
  ApprWindow,   \* when the lane may touch A: subset of {"pre", "cmd", "post"}
  LaneStage,    \* may the lane `git add` its edits?
  LaneCommits,  \* how many `git commit -a` the lane may make during the run
  Conflict,     \* may the base merge conflict?
  RunFail,      \* may the approve command exit non-zero, or a later check fail?
  Signals,      \* how many TERM, INT or HUP may arrive
  LaneInRb,     \* may the lane act during the rollback's own steps (rb_cur to rb_head)?
  Fp,           \* TRUE: #474's approvals_fp; FALSE: before #474, A always restored
  NextAddAll    \* TRUE: next: is `git add -A && git commit` (the design avoided; evidence)

Paths == {"A", "M", "O"}
Vals  == {"base", "merged", "run", "conflict"} \cup LaneVals
Tree  == [Paths -> Vals]
Commit == [by : {"pr", "run", "lane"}, parent : Nat, tree : Tree, merge : BOOLEAN]
Base  == [p \in Paths |-> "base"]

VARIABLES
  commits,   \* the commit log; commit 1 is the PR head
  head,      \* HEAD
  idx,       \* the index
  wt,        \* the worktree
  mhead,     \* MERGE_HEAD is there
  pc,        \* the run's step
  resetTo,   \* reset_to (0: unset)
  mergeSha,  \* merge_sha (0: unset)
  cur,       \* rollback's cur
  afp,       \* approvals_fp's last value
  afpAt,     \* afp_at is set
  snap,      \* snap_before
  sigs,      \* signals so far
  lcs,       \* lane commits so far
  failed,    \* the run failed after reset_to was set (its rollback is due)
  rbDone,    \* rollback ran to its end
  refused,   \* reset --keep refused
  kept,      \* rollback left A: approvals_fp differed
  win,       \* the lane's window for A: "pre" until recheck, "cmd" until cmdexit, then "post"
  discard,   \* ghost: a run step changed a lane's content in the index or the worktree
  lost,      \* ghost: a run step left a lane's content nowhere (index, worktree, HEAD's history)
  past       \* ghost: a run step moved HEAD so that a lane commit is no longer in its history

vars == <<commits, head, idx, wt, mhead, pc, resetTo, mergeSha, cur, afp, afpAt, snap, sigs,
          lcs, failed, rbDone, refused, kept, win, discard, lost, past>>
gitv == <<commits, head, idx, wt, mhead>>
ghv  == <<discard, lost, past>>
runv == <<resetTo, mergeSha, cur, afp, afpAt, snap, failed, rbDone, refused, kept, win>>

TreeOf(c) == commits[c].tree
T == TreeOf(head)
RECURSIVE Anc(_, _)
Anc(cs, c) == IF c = 0 THEN {} ELSE {c} \cup Anc(cs, cs[c].parent)

\* git status --porcelain of one path, and approvals_fp: A's status, plus its content when changed.
St(p) == <<idx[p] # T[p], wt[p] # idx[p]>>
FpNow == <<St("A"), IF St("A") = <<FALSE, FALSE>> THEN "-" ELSE wt["A"]>>
SnapNow == [p \in {"M", "O"} |-> St(p)]

TouchA == win \in ApprWindow

Init == /\ commits = << [by |-> "pr", parent |-> 0, tree |-> Base, merge |-> FALSE] >>
        /\ head = 1 /\ idx = Base /\ wt = Base /\ mhead = FALSE
        /\ pc = "check" /\ resetTo = 0 /\ mergeSha = 0 /\ cur = 0
        /\ afp = <<<<FALSE, FALSE>>, "-">> /\ afpAt = FALSE
        /\ snap = [p \in {"M", "O"} |-> <<FALSE, FALSE>>]
        /\ sigs = 0 /\ lcs = 0
        /\ failed = FALSE /\ rbDone = FALSE /\ refused = FALSE /\ kept = FALSE /\ win = "pre"
        /\ discard = FALSE /\ lost = FALSE /\ past = FALSE

Go(l) == pc' = l

(* A git command of the run: the index, worktree, HEAD and log after it, and the ghosts.        *)
RunGit(i1, w1, h1, cs1) ==
  /\ idx' = i1 /\ wt' = w1 /\ head' = h1 /\ commits' = cs1
  /\ discard' = (discard \/ \E p \in Paths : (idx[p] \in LaneVals /\ i1[p] # idx[p])
                                             \/ (wt[p] \in LaneVals /\ w1[p] # wt[p]))
  /\ lost' = (lost \/ \E p \in Paths, v \in LaneVals :
                        /\ idx[p] = v \/ wt[p] = v
                        /\ i1[p] # v /\ w1[p] # v
                        /\ \A c \in Anc(cs1, h1) : cs1[c].tree[p] # v)
  /\ past' = (past \/ \E c \in Anc(commits, head) : commits[c].by = "lane" /\ c \notin Anc(cs1, h1))

\* reset --merge to HEAD (merge --abort's, and the fallback's): NIL when it refuses.
MergeResetOK == \A p \in Paths : idx[p] # T[p] => (wt[p] = idx[p] \/ idx[p] = "conflict")
MergeResetIdx == T
MergeResetWt  == [p \in Paths |-> IF idx[p] # T[p] THEN T[p] ELSE wt[p]]

Fail == failed' = TRUE /\ Go("rb_pre")

\* afp is Init's: approvals_fp of a clean A (read before the check, which proves A clean).
Check == /\ pc = "check"
         /\ IF idx = T /\ wt = T THEN Go("before") /\ afpAt' = TRUE ELSE Go("done") /\ UNCHANGED afpAt
         /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, cur, afp, snap, failed, rbDone, refused, kept, win, mhead, sigs, lcs>>

Before == /\ pc = "before"
          /\ resetTo' = head /\ Go("merge")
          /\ UNCHANGED <<gitv, ghv, mergeSha, cur, afp, afpAt, snap, failed, rbDone, refused, kept, win, sigs, lcs>>

MergeCommit == [by |-> "run", parent |-> head, tree |-> [T EXCEPT !["M"] = "merged"], merge |-> TRUE]
Merge == /\ pc = "merge"
         /\ IF (\E p \in Paths : idx[p] # T[p]) \/ wt["M"] # T["M"]
              THEN Go("abort") /\ UNCHANGED <<gitv, ghv, mergeSha, resetTo>>
              ELSE \/ /\ Conflict \/ T["M"] # "base"
                      /\ RunGit([idx EXCEPT !["M"] = "conflict"], [wt EXCEPT !["M"] = "conflict"], head, commits)
                      /\ mhead' = TRUE /\ Go("abort") /\ UNCHANGED <<mergeSha, resetTo>>
                   \/ /\ T["M"] = "base"
                      /\ RunGit([idx EXCEPT !["M"] = "merged"], [wt EXCEPT !["M"] = "merged"],
                                Len(commits) + 1, Append(commits, MergeCommit))
                      /\ mergeSha' = Len(commits) + 1 /\ resetTo' = head /\ Go("snap0") /\ UNCHANGED mhead
         /\ UNCHANGED <<cur, afp, afpAt, snap, failed, rbDone, refused, kept, win, sigs, lcs>>

\* `merge --abort` only while MERGE_HEAD is there (a refused merge changed nothing).
AbortMerge == IF mhead /\ MergeResetOK
                THEN RunGit(MergeResetIdx, MergeResetWt, head, commits) /\ mhead' = FALSE
                ELSE UNCHANGED <<gitv, ghv>>
Abort == /\ pc = "abort"
         /\ AbortMerge
         /\ Fail
         /\ UNCHANGED <<resetTo, mergeSha, cur, afp, afpAt, snap, rbDone, refused, kept, win, sigs, lcs>>

Snap0 == /\ pc = "snap0"
         /\ snap' = SnapNow /\ Go("recheck")
         /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, cur, afp, afpAt, failed, rbDone, refused, kept, win, sigs, lcs>>

\* Before the approve command: A must still be as the dirty check saw it (not before #474: Fp).
Recheck == /\ pc = "recheck"
           /\ IF Fp /\ FpNow # afp
                THEN Fail /\ UNCHANGED <<afpAt, win>>
                ELSE afpAt' = FALSE /\ win' = "cmd" /\ Go("cmd") /\ UNCHANGED failed
           /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, cur, afp, snap, rbDone, refused, kept, sigs, lcs>>

\* The approve command's write of A (not a git command of the script: no ghost).
Cmd == /\ pc = "cmd"
       /\ \/ wt' = [wt EXCEPT !["A"] = "run"]
          \/ UNCHANGED wt
       /\ Go("cmdexit")
       /\ UNCHANGED <<commits, head, idx, mhead, ghv, runv, sigs, lcs>>

CmdExit == /\ pc = "cmdexit"
           /\ afp' = FpNow /\ afpAt' = TRUE /\ win' = "post"
           /\ \/ RunFail /\ Fail
              \/ Go("snap1") /\ UNCHANGED failed
           /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, cur, snap, rbDone, refused, kept, sigs, lcs>>

Snap1 == /\ pc = "snap1"
         /\ IF SnapNow # snap THEN Fail ELSE Go("parse") /\ UNCHANGED failed
         /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, cur, afp, afpAt, snap, rbDone, refused, kept, win, sigs, lcs>>

\* Success: succeeded=yes (no rollback from here); the orchestrator runs next:.
Parse == /\ pc = "parse"
         /\ \/ RunFail /\ Fail
            \/ Go(IF St("A") # <<FALSE, FALSE>> \/ NextAddAll THEN "add" ELSE "done") /\ UNCHANGED failed
         /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, cur, afp, afpAt, snap, rbDone, refused, kept, win, sigs, lcs>>

Add == /\ pc = "add"
       /\ IF NextAddAll THEN RunGit(wt, wt, head, commits)
                        ELSE RunGit([idx EXCEPT !["A"] = wt["A"]], wt, head, commits)
       /\ Go("commit")
       /\ UNCHANGED <<mhead, runv, sigs, lcs>>

NextCommit(tr) == [by |-> "run", parent |-> head, tree |-> tr, merge |-> FALSE]
CommitStep ==
  /\ pc = "commit"
  /\ IF NextAddAll
       THEN RunGit(idx, wt, Len(commits) + 1, Append(commits, NextCommit(idx)))
       ELSE RunGit([idx EXCEPT !["A"] = wt["A"]], wt, Len(commits) + 1,
                   Append(commits, NextCommit([T EXCEPT !["A"] = wt["A"]])))
  /\ Go("done")
  /\ UNCHANGED <<mhead, runv, sigs, lcs>>

\* rollback, from fail: its guard, then trap '' TERM INT HUP.
RbPre == /\ pc = "rb_pre" /\ Go("rb_abort")
         /\ UNCHANGED <<gitv, ghv, runv, sigs, lcs>>
\* The EXIT trap: cleanup's rm, rollback's guard, then the trap ''.
Cl == /\ pc = "cl" /\ Go("rb_abort")
      /\ UNCHANGED <<gitv, ghv, runv, sigs, lcs>>
\* A conflicted merge a signal left in progress is aborted first.
RbAbort == /\ pc = "rb_abort"
           /\ AbortMerge /\ Go("rb_cur")
           /\ UNCHANGED <<runv, sigs, lcs>>
RbCur == /\ pc = "rb_cur"
         /\ cur' = head /\ Go("rb_fp")
         /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, afp, afpAt, snap, failed, rbDone, refused, kept, win, sigs, lcs>>
RbFp == /\ pc = "rb_fp"
        /\ IF Fp /\ afpAt /\ FpNow # afp
             THEN kept' = TRUE /\ Go("rb_head")
             ELSE Go("rb_restore") /\ UNCHANGED kept
        /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, cur, afp, afpAt, snap, failed, rbDone, refused, win, sigs, lcs>>
RbRestore == /\ pc = "rb_restore"
             /\ RunGit([idx EXCEPT !["A"] = T["A"]], [wt EXCEPT !["A"] = T["A"]], head, commits)
             /\ Go("rb_head")
             /\ UNCHANGED <<mhead, runv, sigs, lcs>>
KeepOK(R) == \A p \in Paths : T[p] # TreeOf(R)[p] => (idx[p] = T[p] /\ wt[p] = T[p])
RbHead == /\ pc = "rb_head"
          /\ IF cur # resetTo /\ cur = mergeSha
               THEN IF KeepOK(resetTo)
                      THEN /\ RunGit(TreeOf(resetTo),
                                     [p \in Paths |-> IF T[p] # TreeOf(resetTo)[p] THEN TreeOf(resetTo)[p] ELSE wt[p]],
                                     resetTo, commits)
                           /\ UNCHANGED refused
                      ELSE refused' = TRUE /\ UNCHANGED <<gitv, ghv>>
               ELSE UNCHANGED <<gitv, ghv, refused>>
          /\ rbDone' = TRUE /\ Go("done")
          /\ UNCHANGED <<mhead, resetTo, mergeSha, cur, afp, afpAt, snap, failed, kept, win, sigs, lcs>>

Run == Check \/ Before \/ Merge \/ Abort \/ Snap0 \/ Recheck \/ Cmd \/ CmdExit \/ Snap1 \/ Parse
       \/ Add \/ CommitStep \/ RbPre \/ Cl \/ RbAbort \/ RbCur \/ RbFp \/ RbRestore \/ RbHead

(* TERM, INT or HUP, acted on between two commands of the run. From cl on all three are ignored. *)
RbSteps == {"cl", "rb_abort", "rb_cur", "rb_fp", "rb_restore", "rb_head"}
Signal == /\ sigs < Signals /\ pc \notin {"add", "commit", "done"}
          /\ sigs' = sigs + 1
          /\ CASE pc \in {"check", "before"} -> Go("done") /\ UNCHANGED failed
               [] pc \in {"merge", "abort", "snap0", "recheck", "cmd", "cmdexit", "snap1", "parse", "rb_pre"}
                    -> failed' = TRUE /\ Go("cl")
               [] pc \in RbSteps -> UNCHANGED <<pc, failed>>
          /\ UNCHANGED <<gitv, ghv, resetTo, mergeSha, cur, afp, afpAt, snap, rbDone, refused, kept, win, lcs>>

(* The lane, while the run is not over. *)
LaneLive == /\ pc # "done"
            /\ LaneInRb \/ pc \notin {"rb_abort", "rb_cur", "rb_fp", "rb_restore", "rb_head"}
LaneMayTouch(p) == p # "A" \/ TouchA
LaneEditStep == /\ LaneLive
                /\ \E p \in LaneEdit, v \in LaneVals :
                     /\ LaneMayTouch(p) /\ wt[p] # v
                     /\ wt' = [wt EXCEPT ![p] = v]
                /\ UNCHANGED <<commits, head, idx, mhead, pc, ghv, runv, sigs, lcs>>
LaneStageStep == /\ LaneLive /\ LaneStage
                 /\ \E p \in Paths :
                      /\ LaneMayTouch(p) /\ wt[p] \in LaneVals /\ idx[p] # wt[p]
                      /\ idx' = [idx EXCEPT ![p] = wt[p]]
                 /\ UNCHANGED <<commits, head, wt, mhead, pc, ghv, runv, sigs, lcs>>
\* git commit -a: every tracked change; never while a merge is in progress.
LaneCommitStep == /\ LaneLive /\ lcs < LaneCommits /\ ~mhead
                  /\ wt # T
                  /\ (wt["A"] = T["A"] /\ idx["A"] = T["A"]) \/ TouchA
                  /\ commits' = Append(commits, [by |-> "lane", parent |-> head, tree |-> wt, merge |-> FALSE])
                  /\ head' = Len(commits) + 1 /\ idx' = wt
                  /\ lcs' = lcs + 1
                  /\ UNCHANGED <<wt, mhead, pc, ghv, runv, sigs>>
Lane == LaneEditStep \/ LaneStageStep \/ LaneCommitStep

Next == Run \/ Signal \/ Lane
Spec == Init /\ [][Next]_vars

TypeOK == /\ commits \in Seq(Commit) /\ head \in 1..Len(commits)
          /\ idx \in Tree /\ wt \in Tree /\ mhead \in BOOLEAN
          /\ resetTo \in 0..Len(commits) /\ mergeSha \in 0..Len(commits) /\ cur \in 0..Len(commits)
          /\ sigs \in 0..Signals /\ lcs \in 0..LaneCommits

(* A run never changes a lane's content in the worktree or the index (unstaging counts). *)
NoForeignDiscard == ~discard
(* The weaker one: a lane's content is never gone from index, worktree and HEAD's history. *)
NoForeignLoss == ~lost
(* A run never moves HEAD past (resets away) a commit it did not create. *)
NoHeadPastForeign == ~past
(* The run's commits change only A (next:), and its merge only what the merge brings (M). *)
OnlyApprovalsStaged ==
  \A c \in 1..Len(commits) :
    commits[c].by = "run" =>
      \A p \in Paths \ (IF commits[c].merge THEN {"M"} ELSE {"A"}) :
        commits[c].tree[p] = commits[commits[c].parent].tree[p]
(* A failed run's rollback runs to its end (#474, #491: no signal stops it partway). *)
RollbackCompletes == (pc = "done" /\ failed /\ mergeSha # 0) => rbDone
(* A run never ends with its conflicted merge in progress (a residual: a lane edit can block both *)
(* merge --aborts, _conflictstuck).                                                               *)
NoStuckMerge == pc = "done" => ~mhead

(* Reachability: each is expected violated, so the passing configurations are not vacuous. *)
NeverRolledBack == ~(rbDone /\ mergeSha # 0 /\ head = resetTo)
NeverRefused    == ~refused
NeverKept       == ~kept
NeverCommitted  == ~\E c \in 1..Len(commits) : commits[c].by = "run" /\ ~commits[c].merge

Authors == [c \in 1..Len(commits) |-> commits[c].by]
Alias == [ pc     |-> pc,
           head   |-> <<head, Authors>>,
           idx    |-> idx,
           wt     |-> wt,
           mhead  |-> mhead,
           marks  |-> [resetTo |-> resetTo, mergeSha |-> mergeSha, cur |-> cur],
           afp    |-> IF afpAt THEN afp ELSE "unset",
           sigs   |-> sigs,
           ghosts |-> [discard |-> discard, lost |-> lost, past |-> past, refused |-> refused, kept |-> kept] ]
=============================================================================
