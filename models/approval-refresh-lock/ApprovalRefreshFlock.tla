------------------------- MODULE ApprovalRefreshFlock -------------------------
(***************************************************************************)
(* The lock of skills/orchestrate/scripts/approval-refresh.sh after #502   *)
(* (take_lock, flock_try, olddir_busy): a kernel flock on                  *)
(* <git-dir>/approval-refresh.flock, then, holding it, the judgement of a  *)
(* leftover approval-refresh.lock directory made by an older copy.         *)
(*                                                                         *)
(* take_lock polls, until the wait runs out (then it fails):               *)
(*   flock_try: flock(LOCK_EX|LOCK_NB), atomic; kept once taken.            *)
(*   olddir_busy, holding the flock: no dir -> the lock is taken. Else read *)
(*   dir/pid (and dir/start). A pid that is alive (kill -0; with a start    *)
(*   file, the same start time) -> wait. No pid and the dir is under 2 min *)
(*   old -> wait. Else re-read pid (and start): changed -> wait. Else      *)
(*   rm -f pid start, then rmdir: success -> the lock is                   *)
(*   taken; failure (the dir is gone, or not empty) -> poll again.          *)
(* The run ends (exit, or kill -9 at any step) and the kernel drops the    *)
(* flock. The fd is closed for every child, so no child holds it           *)
(* (FlockLock.tla, Inherit = FALSE); not modelled again here.              *)
(*                                                                         *)
(* The older copy: one process, Ghost (its PID), running the pre-#502       *)
(* script, which does not see the flock. It may have left its directory    *)
(* before the model starts (Leftover), alive or dead, with or without its  *)
(* pid written. With OldRun it may also start during the model: mkdir     *)
(* when the path is free (the case where it finds a dir is left out). It   *)
(* writes its pid right after mkdir (set -e: into a missing dir it exits),  *)
(* and its EXIT trap removes pid then the dir when the pid is its own.     *)
(* Older copies write no start file, so PID reuse passes kill -0.          *)
(*                                                                         *)
(* Time: "over 2 minutes old" is a flag that may turn on at any moment,    *)
(* except (Stall = FALSE) on a pid-less dir whose maker is alive: that     *)
(* maker writes its pid within milliseconds.                               *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,         \* number of new approval-refresh.sh runs on one worktree
  Deaths,    \* may a run (new or old) be killed at any step?
  PidReuse,  \* may the dead older copy's PID be taken by an unrelated process?
  Stall,     \* may the older copy stall over 2 min between mkdir and its pid write?
  OldRun,    \* may the older copy start a run during the model?
  Leftover   \* how the old dir may start out: a subset of
             \* {"none", "pid_dead", "pid_live", "nopid_dead", "nopid_live"}

Procs == 1..N
Ghost == 0
None  == -1

VARIABLES
  fds,     \* the new runs whose fd holds the flock (the kernel's view)
  pc,      \* per new run
  rd,      \* per new run: the pid it read from dir/pid (Ghost or None)
  dir,     \* is there an approval-refresh.lock directory?
  dpid,    \* its pid file: Ghost or None
  aged,    \* is it over 2 minutes old?
  gpc,     \* the older copy: "idle", "mk", "cs", "rel", "gone"
  reused   \* the older copy's PID belongs to an unrelated live process

vars == <<fds, pc, rd, dir, dpid, aged, gpc, reused>>

Init ==
  /\ fds = {}
  /\ pc = [p \in Procs |-> "try"]
  /\ rd = [p \in Procs |-> None]
  /\ aged = FALSE
  /\ reused = FALSE
  /\ \E l \in Leftover :
       /\ dir = (l # "none")
       /\ dpid = IF l \in {"pid_dead", "pid_live"} THEN Ghost ELSE None
       /\ gpc = CASE l = "pid_live"   -> "cs"
                  [] l = "nopid_live" -> "mk"
                  [] l = "none"       -> "idle"
                  [] OTHER            -> "gone"

GhostAlive == gpc \in {"mk", "cs", "rel"}
\* kill -0 on the older copy's PID (no start file to compare: older copies write none).
PidLive == GhostAlive \/ reused

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
KeepOld  == UNCHANGED <<dir, dpid, aged, gpc, reused>>

\* ---- a new run ---------------------------------------------------------------
\* flock_try: atomic; fails while another run's fd holds it.
Try(p) == /\ pc[p] = "try" /\ fds = {}
          /\ fds' = {p} /\ Go(p, "chk")
          /\ UNCHANGED rd /\ KeepOld

\* [[ -d $olddir ]]: no dir, the lock is taken.
Chk(p) == /\ pc[p] = "chk"
          /\ Go(p, IF dir THEN "rdpid" ELSE "cs")
          /\ UNCHANGED <<fds, rd>> /\ KeepOld

\* h=$(cat $olddir/pid)
RdPid(p) == /\ pc[p] = "rdpid"
            /\ rd' = [rd EXCEPT ![p] = IF dir THEN dpid ELSE None]
            /\ Go(p, "judge")
            /\ UNCHANGED fds /\ KeepOld

\* No pid: wait unless over 2 min old (find -mmin +2, read now). A pid: wait
\* while it is alive (kill -0 now). Otherwise remove.
Judge(p) == /\ pc[p] = "judge"
            /\ LET busy == IF rd[p] = None THEN ~(dir /\ aged) ELSE PidLive
               IN Go(p, IF busy THEN "chk" ELSE "reread")
            /\ UNCHANGED <<fds, rd>> /\ KeepOld

\* Re-read dir/pid (and dir/start) just before the removal: anything other
\* than what was judged (a pid written since) means poll again.
Reread(p) == /\ pc[p] = "reread"
             /\ Go(p, IF (IF dir THEN dpid ELSE None) = rd[p] THEN "rm" ELSE "chk")
             /\ UNCHANGED <<fds, rd>> /\ KeepOld

\* rm -f $olddir/pid $olddir/start: removes whatever pid file is there now.
Rm(p) == /\ pc[p] = "rm"
         /\ dpid' = None /\ Go(p, "rmdir")
         /\ UNCHANGED <<fds, rd, dir, aged, gpc, reused>>

\* rmdir: succeeds on an empty dir, and the lock is taken; else poll again.
Rmdir(p) == /\ pc[p] = "rmdir"
            /\ IF dir /\ dpid = None
                 THEN dir' = FALSE /\ aged' = FALSE /\ Go(p, "cs")
                 ELSE UNCHANGED <<dir, aged>> /\ Go(p, "chk")
            /\ UNCHANGED <<fds, rd, dpid, gpc, reused>>

\* The wait ran out (fail), or the run ended after the critical section:
\* exit, and the kernel drops the flock.
GiveUp(p) == /\ pc[p] = "chk"
             /\ pc' = [pc EXCEPT ![p] = "done"] /\ fds' = fds \ {p}
             /\ UNCHANGED rd /\ KeepOld
Leave(p) == /\ pc[p] = "cs"
            /\ pc' = [pc EXCEPT ![p] = "done"] /\ fds' = fds \ {p}
            /\ UNCHANGED rd /\ KeepOld
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ pc' = [pc EXCEPT ![p] = "dead"] /\ fds' = fds \ {p}
          /\ UNCHANGED rd /\ KeepOld

\* ---- the older copy (pre-#502) ------------------------------------------------
GStart == /\ OldRun /\ gpc = "idle" /\ ~dir
          /\ dir' = TRUE /\ dpid' = None /\ aged' = FALSE /\ gpc' = "mk"
          /\ UNCHANGED <<fds, pc, rd, reused>>
\* printf $$ > lock/pid; with the dir gone, set -e ends the run.
GWrite == /\ gpc = "mk"
          /\ IF dir THEN dpid' = Ghost /\ gpc' = "cs" ELSE gpc' = "gone" /\ UNCHANGED dpid
          /\ UNCHANGED <<fds, pc, rd, dir, aged, reused>>
\* EXIT trap: [[ $(cat lock/pid) == $$ ]] && rm -f lock/pid
GRel == /\ gpc = "cs"
        /\ IF dir /\ dpid = Ghost THEN dpid' = None /\ gpc' = "rel" ELSE gpc' = "gone" /\ UNCHANGED dpid
        /\ UNCHANGED <<fds, pc, rd, dir, aged, reused>>
\* rmdir lock
GRmdir == /\ gpc = "rel"
          /\ IF dir /\ dpid = None THEN dir' = FALSE /\ aged' = FALSE ELSE UNCHANGED <<dir, aged>>
          /\ gpc' = "gone"
          /\ UNCHANGED <<fds, pc, rd, dpid, reused>>
GDie == /\ Deaths /\ GhostAlive
        /\ gpc' = "gone"
        /\ UNCHANGED <<fds, pc, rd, dir, dpid, aged, reused>>

\* ---- the environment -----------------------------------------------------------
Age == /\ dir /\ ~aged
       /\ Stall \/ ~(gpc = "mk")
       /\ aged' = TRUE
       /\ UNCHANGED <<fds, pc, rd, dir, dpid, gpc, reused>>
Reuse == /\ PidReuse /\ ~GhostAlive /\ gpc # "idle" /\ ~reused
         /\ reused' = TRUE
         /\ UNCHANGED <<fds, pc, rd, dir, dpid, aged, gpc>>

Next == \/ \E p \in Procs : \/ Try(p) \/ Chk(p) \/ RdPid(p) \/ Judge(p) \/ Reread(p) \/ Rm(p)
                            \/ Rmdir(p) \/ GiveUp(p) \/ Leave(p) \/ Die(p)
        \/ GStart \/ GWrite \/ GRel \/ GRmdir \/ GDie \/ Age \/ Reuse

Spec == Init /\ [][Next]_vars

TypeOK == /\ fds \subseteq Procs
          /\ dpid \in {Ghost, None}
          /\ gpc \in {"idle", "mk", "cs", "rel", "gone"}

\* ---- properties ------------------------------------------------------------------
\* At most one run, new or old, between taking the lock and leaving it.
MutualExclusion ==
  Cardinality({p \in Procs : pc[p] = "cs"}) + (IF gpc = "cs" THEN 1 ELSE 0) <= 1

\* Only a run in take_lock or its critical section holds the flock: a dead or
\* finished run's lock is free at once (the kernel's part, by construction).
NoOrphanHold == \A p \in fds : pc[p] \in {"chk", "rdpid", "judge", "reread", "rm", "rmdir", "cs"}

\* A short trace view (ALIAS in the .cfg).
Alias == [pc |-> pc, fds |-> fds, read |-> rd,
          olddir |-> IF dir THEN <<"pid", dpid, "aged", aged>> ELSE "absent",
          old |-> gpc, reused |-> reused]
=============================================================================
