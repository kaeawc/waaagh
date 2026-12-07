------------------------------ MODULE MkdirLock ------------------------------
(***************************************************************************)
(* The directory lock of skills/orchestrate/scripts/main-sync.sh.          *)
(*                                                                         *)
(* Fixed = FALSE: the lock as on main before #475. The holder's EXIT trap  *)
(*   removes the lock when its pid file names it, without the mutex.       *)
(* Fixed = TRUE: the #475 fix. The holder writes a per-acquisition token,  *)
(*   and its release takes the <lock>.reclaim mutex and removes the lock   *)
(*   only if the token is still its own.                                   *)
(*                                                                         *)
(* Round2 = TRUE (needs Fixed): the #475 lane's second round. The mutex    *)
(*   holds its taker's pid, start and token and is broken only when that   *)
(*   taker is dead (or, pid-less, over 1 min old), by moving it aside and  *)
(*   removing it only if its token is the one judged dead, else putting it *)
(*   back; the reclaimer re-reads the lock's token before removing it;     *)
(*   mutex_give releases only its own mutex.                               *)
(*                                                                         *)
(* One step = one file-system operation or one test of a value read       *)
(* earlier. Time is not modelled: "older than 30 s" (mutex) and "older     *)
(* than 1 min" (pid-less lock) are flags that may turn on at any moment,   *)
(* which stands for "the process that made it stalled that long".          *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,           \* number of main-sync.sh processes (3)
  Fixed,       \* FALSE = before #475, TRUE = with the #475 fix
  BreakIn,     \* where a <lock>.reclaim over 30 s old is broken: a subset of
               \* {"reclaim", "release"}; {} = no process ever stalls 30 s
  LockAging,   \* may a pid-less lock grow older than 1 min (and so be stale)?
  PidReuse,    \* may a dead process's PID be taken by an unrelated process?
  Round2,      \* the #475 round-2 protocol (Fixed must be TRUE)
  MutexAging,  \* Round2: may a pid-less mutex grow older than 1 min?
  PutBackMayFail, \* Round2: FALSE assumes a put-back's mkdir never loses a race
  R2Fix        \* Round2 plus a proposed fix: write token first (lock and mutex), and
               \* dir_stale re-reads the token and says stale only if it is unchanged

Procs  == 1..N
Ghost  == 0                 \* a holder that died before the model starts
Pids   == {Ghost} \cup Procs
None   == -1                \* an absent file / empty read
Reused == -2                \* lstart_of a PID that an unrelated process now has

VARIABLES
  lock, lpid, lstart, ltoken, lockOld,  \* <lock>/ and its pid, start, token files
  mutex, mutexOld,                      \* <lock>.reclaim/
  alive, reused,                        \* per PID
  pc, phase, h, cur,                    \* per process: where it is, what it read
  \* Round2 only:
  mpid, mstart, mtoken,                 \* the mutex's pid, start, token files
  aside,     \* per process: the mutex it moved to <lock>.reclaim.broken.$$.N
  jt,        \* per process: judged_token, the token read as dir_stale began
  ctx,       \* per process: "acq" or "rel", who called mutex_take
  target,    \* per process: "lock" or "mutex", the dir dir_stale is judging
  hasMx      \* ghost, per process: mutex_take returned 0 and mutex_give not yet done

R2vars == <<mpid, mstart, mtoken, aside, jt, ctx, target, hasMx>>
vars == <<lock, lpid, lstart, ltoken, lockOld, mutex, mutexOld,
          alive, reused, pc, phase, h, cur, mpid, mstart, mtoken, aside, jt, ctx,
          target, hasMx>>

LockEmpty  == lpid = None /\ lstart = None /\ ltoken = None
MutexEmpty == mpid = None /\ mstart = None /\ mtoken = None
NoAside    == [ex |-> FALSE, pid |-> None, start |-> None, token |-> None]
StartOf(x) == IF reused[x] THEN Reused ELSE IF alive[x] THEN x ELSE None

Init ==
  /\ lock \in BOOLEAN                   \* free, or left by a dead holder
  /\ lpid   = IF lock THEN Ghost ELSE None
  /\ lstart = IF lock THEN Ghost ELSE None
  /\ ltoken = IF lock /\ Fixed THEN Ghost ELSE None
  /\ lockOld = FALSE /\ mutex = FALSE /\ mutexOld = FALSE
  /\ alive  = [x \in Pids |-> x # Ghost]
  /\ reused = [x \in Pids |-> FALSE]
  /\ pc = [p \in Procs |-> "try"]
  /\ phase = [p \in Procs |-> "out"]
  /\ h = [p \in Procs |-> None]
  /\ cur = [p \in Procs |-> None]
  /\ mpid = None /\ mstart = None /\ mtoken = None
  /\ aside = [p \in Procs |-> NoAside]
  /\ jt = [p \in Procs |-> None]
  /\ ctx = [p \in Procs |-> "acq"]
  /\ target = [p \in Procs |-> "lock"]
  /\ hasMx = [p \in Procs |-> FALSE]

Go(p, l)  == pc' = [pc EXCEPT ![p] = l]
Exit(p)   == /\ pc' = [pc EXCEPT ![p] = "done"]
             /\ alive' = [alive EXCEPT ![p] = FALSE]
\* The actions above the Round2 section keep its variables (R2vars) unchanged.
KeepLock  == UNCHANGED <<lock, lpid, lstart, ltoken, lockOld>> /\ UNCHANGED R2vars
KeepMutex == UNCHANGED <<mutex, mutexOld>> /\ UNCHANGED R2vars
KeepRead  == UNCHANGED <<phase, h, cur>> /\ UNCHANGED R2vars
RelStart  == IF Round2 THEN "r_rel" ELSE "rel_take"   \* where the EXIT trap begins

\* ---- acquire: mkdir, then write pid, start (and token) -------------------
Try(p) == /\ pc[p] = "try"
          /\ IF ~lock
               THEN /\ lock' = TRUE /\ lockOld' = FALSE /\ Go(p, IF R2Fix THEN "wtoken" ELSE "wpid")
                    /\ UNCHANGED <<lpid, lstart, ltoken, phase>>
               ELSE /\ Go(p, IF Round2 THEN "r_out" ELSE "chk_dir")
                    /\ phase' = [phase EXCEPT ![p] = "out"]
                    /\ KeepLock
          /\ KeepMutex /\ UNCHANGED <<alive, reused, h, cur>>

\* A write into a lock dir that is gone fails, and set -e ends the script.
Write(p, from, to, file) ==
  /\ pc[p] = from
  /\ IF lock
       THEN /\ Go(p, to) /\ UNCHANGED <<alive, lock, lockOld>>
            /\ CASE file = "pid"   -> lpid' = p   /\ UNCHANGED <<lstart, ltoken>>
                 [] file = "start" -> lstart' = p /\ UNCHANGED <<lpid, ltoken>>
                 [] file = "token" -> ltoken' = p /\ UNCHANGED <<lpid, lstart>>
       ELSE /\ IF Fixed THEN Go(p, RelStart) /\ UNCHANGED alive ELSE Exit(p)
            /\ KeepLock
  /\ KeepMutex /\ KeepRead /\ UNCHANGED reused

WritePid(p)   == Write(p, "wpid", "wstart", "pid")
WriteStart(p) == Write(p, "wstart", IF Fixed /\ ~R2Fix THEN "wtoken" ELSE "cs", "start")
WriteToken(p) == Fixed /\ Write(p, "wtoken", IF R2Fix THEN "wpid" ELSE "cs", "token")

\* The critical section: the fetch and fast-forward.
Leave(p) == /\ pc[p] = "cs"
            /\ Go(p, IF Fixed THEN RelStart ELSE "rel_read")
            /\ KeepLock /\ KeepMutex /\ KeepRead /\ UNCHANGED <<alive, reused>>

\* ---- lock_stale: -d, read pid, lstart_of(pid), read start ----------------
Verdict(p, stale) ==
  /\ pc' = [pc EXCEPT ![p] =
              IF phase[p] = "out" THEN (IF stale THEN "mx_take" ELSE "try")
                                  ELSE (IF stale THEN "rc_rm" ELSE "mx_rel")]
  /\ h' = [h EXCEPT ![p] = None] /\ cur' = [cur EXCEPT ![p] = None]

ChkDir(p) == /\ pc[p] = "chk_dir"
             /\ IF lock THEN Go(p, "chk_pid") /\ UNCHANGED <<h, cur>>
                        ELSE Verdict(p, FALSE)
             /\ KeepLock /\ KeepMutex /\ UNCHANGED <<phase, alive, reused>>

ChkPid(p) == /\ pc[p] = "chk_pid"
             /\ IF lpid = None
                  THEN Verdict(p, lock /\ lockOld)   \* no pid yet: stale if > 1 min
                  ELSE /\ h' = [h EXCEPT ![p] = lpid] /\ Go(p, "chk_live")
                       /\ UNCHANGED cur
             /\ KeepLock /\ KeepMutex /\ UNCHANGED <<phase, alive, reused>>

ChkLive(p) == /\ pc[p] = "chk_live"
              /\ IF StartOf(h[p]) = None
                   THEN Verdict(p, TRUE)             \* that PID is dead
                   ELSE /\ cur' = [cur EXCEPT ![p] = StartOf(h[p])]
                        /\ Go(p, "chk_start") /\ UNCHANGED h
              /\ KeepLock /\ KeepMutex /\ UNCHANGED <<phase, alive, reused>>

ChkStart(p) == /\ pc[p] = "chk_start"
               /\ Verdict(p, ~(lstart = None \/ lstart = cur[p]))
               /\ KeepLock /\ KeepMutex /\ UNCHANGED <<phase, alive, reused>>

\* ---- the reclaim mutex ---------------------------------------------------
\* mkdir <lock>.reclaim; on failure, stat it and, if over 30 s old, rmdir it.
MutexTake(p, from, won, lost, break, where) ==
  /\ pc[p] = from
  /\ IF ~mutex THEN /\ mutex' = TRUE /\ mutexOld' = FALSE /\ Go(p, won)
               ELSE /\ Go(p, IF mutexOld /\ where \in BreakIn THEN break ELSE lost)
                    /\ KeepMutex

\* The rmdir after the stat: it removes whatever mutex is there now.
MutexBreakStep(p, from, to) ==
  /\ pc[p] = from
  /\ mutex' = FALSE /\ mutexOld' = FALSE /\ Go(p, to)
  /\ KeepLock /\ KeepRead /\ UNCHANGED <<alive, reused>>

MxTake(p) == /\ MutexTake(p, "mx_take", "chk_dir", "try", "mx_break", "reclaim")
             /\ phase' = [phase EXCEPT ![p] = "in"]
             /\ KeepLock /\ UNCHANGED <<h, cur, alive, reused>>
MxBreak(p) == MutexBreakStep(p, "mx_break", "try")

\* Under the mutex, the lock was judged stale again: rm -f files, then rmdir.
RcRm(p) == /\ pc[p] = "rc_rm"
           /\ lpid' = None /\ lstart' = None /\ ltoken' = None /\ Go(p, "rc_rmdir")
           /\ UNCHANGED <<lock, lockOld>> /\ KeepMutex /\ KeepRead
           /\ UNCHANGED <<alive, reused>>
RcRmdir(p) == /\ pc[p] = "rc_rmdir"
              /\ IF lock /\ LockEmpty THEN lock' = FALSE ELSE UNCHANGED lock
              /\ Go(p, "mx_rel")
              /\ UNCHANGED <<lpid, lstart, ltoken, lockOld>> /\ KeepMutex /\ KeepRead
              /\ UNCHANGED <<alive, reused>>
MxRel(p) == /\ pc[p] = "mx_rel"
            /\ mutex' = FALSE /\ mutexOld' = FALSE /\ Go(p, "try")
            /\ KeepLock /\ KeepRead /\ UNCHANGED <<alive, reused>>

\* ---- release through the EXIT trap ----------------------------------------
\* Before #475: if the pid file names me, rm -f pid start; rmdir.
RelRead(p) == /\ ~Fixed /\ pc[p] = "rel_read"
              /\ IF lpid = p THEN Go(p, "rel_rm") /\ UNCHANGED alive ELSE Exit(p)
              /\ KeepLock /\ KeepMutex /\ KeepRead /\ UNCHANGED reused

\* With #475: take the mutex (breaking one over 30 s old); if the token is
\* mine, rm -f pid start token; rmdir; then rmdir the mutex. Gives up after
\* 35 s and leaves the lock, stale once this process is gone.
RelTake(p) == /\ Fixed
              /\ MutexTake(p, "rel_take", "rel_tok", "rel_take", "rel_break", "release")
              /\ KeepLock /\ KeepRead /\ UNCHANGED <<alive, reused>>
RelBreak(p) == Fixed /\ MutexBreakStep(p, "rel_break", "rel_take")
RelGiveUp(p) == /\ Fixed /\ pc[p] = "rel_take" /\ mutex /\ Exit(p)
                /\ KeepLock /\ KeepMutex /\ KeepRead /\ UNCHANGED reused
RelTok(p) == /\ Fixed /\ pc[p] = "rel_tok"
             /\ Go(p, IF lock /\ ltoken = p THEN "rel_rm" ELSE "rel_unmutex")
             /\ KeepLock /\ KeepMutex /\ KeepRead /\ UNCHANGED <<alive, reused>>

RelRm(p) == /\ pc[p] = "rel_rm"
            /\ lpid' = None /\ lstart' = None /\ ltoken' = None /\ Go(p, "rel_rmdir")
            /\ UNCHANGED <<lock, lockOld>> /\ KeepMutex /\ KeepRead
            /\ UNCHANGED <<alive, reused>>
RelRmdir(p) == /\ pc[p] = "rel_rmdir"
               /\ IF lock /\ LockEmpty THEN lock' = FALSE ELSE UNCHANGED lock
               /\ IF Fixed THEN Go(p, "rel_unmutex") /\ UNCHANGED alive ELSE Exit(p)
               /\ UNCHANGED <<lpid, lstart, ltoken, lockOld>> /\ KeepMutex /\ KeepRead
               /\ UNCHANGED reused
RelUnmutex(p) == /\ Fixed /\ pc[p] = "rel_unmutex"
                 /\ mutex' = FALSE /\ mutexOld' = FALSE /\ Exit(p)
                 /\ KeepLock /\ KeepRead /\ UNCHANGED reused

\* ---- the environment -------------------------------------------------------
\* kill -9 at any step: no EXIT trap runs.
Die(p) == /\ pc[p] \notin {"done", "dead"}
          /\ pc' = [pc EXCEPT ![p] = "dead"] /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ KeepLock /\ KeepMutex /\ KeepRead /\ UNCHANGED reused
ReusePid(x) == /\ PidReuse /\ ~alive[x] /\ ~reused[x]
               /\ reused' = [reused EXCEPT ![x] = TRUE]
               /\ UNCHANGED <<lock, lpid, lstart, ltoken, lockOld, mutex, mutexOld,
                              alive, pc, phase, h, cur>> /\ UNCHANGED R2vars
MutexAges == /\ (BreakIn # {} \/ (Round2 /\ MutexAging)) /\ mutex /\ ~mutexOld /\ mutexOld' = TRUE
             /\ UNCHANGED <<lock, lpid, lstart, ltoken, lockOld, mutex,
                            alive, reused, pc, phase, h, cur>> /\ UNCHANGED R2vars
LockAges == /\ LockAging /\ lock /\ ~lockOld /\ lockOld' = TRUE
            /\ UNCHANGED <<lock, lpid, lstart, ltoken, mutex, mutexOld,
                           alive, reused, pc, phase, h, cur>> /\ UNCHANGED R2vars

Step(p) == \/ Try(p) \/ WritePid(p) \/ WriteStart(p) \/ WriteToken(p) \/ Leave(p)
           \/ ChkDir(p) \/ ChkPid(p) \/ ChkLive(p) \/ ChkStart(p)
           \/ MxTake(p) \/ MxBreak(p) \/ RcRm(p) \/ RcRmdir(p) \/ MxRel(p)
           \/ RelRead(p) \/ RelTake(p) \/ RelBreak(p) \/ RelGiveUp(p) \/ RelTok(p)
           \/ RelRm(p) \/ RelRmdir(p) \/ RelUnmutex(p)

\* ==== Round2: the #475 lane's second round =================================
\* The dir dir_stale is judging, as one record.
Dir(t) == IF t = "lock"
            THEN [ex |-> lock, pid |-> lpid, start |-> lstart, token |-> ltoken, old |-> lockOld]
            ELSE [ex |-> mutex, pid |-> mpid, start |-> mstart, token |-> mtoken, old |-> mutexOld]
KeepL  == UNCHANGED <<lock, lpid, lstart, ltoken, lockOld>>
KeepM  == UNCHANGED <<mutex, mutexOld, mpid, mstart, mtoken>>
KeepE  == UNCHANGED <<alive, reused>>
Set(f, p, v) == [f EXCEPT ![p] = v]

\* Where mutex_take returns to.
MtWon(p)  == IF ctx[p] = "acq" THEN "r_in" ELSE "r_rel_tok"
MtLost(p) == IF ctx[p] = "acq" THEN "try" ELSE "r_rel"
\* Where dir_stale returns to.
R2Dispatch(p, stale) ==
  /\ pc' = Set(pc, p,
        IF target[p] = "mutex" THEN (IF stale THEN "r_mv" ELSE MtLost(p))
        ELSE IF phase[p] = "out" THEN (IF stale THEN "r_mt" ELSE "try")
        ELSE (IF stale THEN "r_rc_tok" ELSE "r_give"))
  /\ h' = Set(h, p, None) /\ cur' = Set(cur, p, None)
\* With R2Fix, a stale verdict stands only if the dir is still there with the
\* judged token, and that token is non-empty unless the verdict was by age
\* (h[p] = None: no pid was read).
R2Verdict(p, stale) ==
  IF stale /\ R2Fix THEN Go(p, "r_ds_re") /\ UNCHANGED h /\ cur' = Set(cur, p, None)
                    ELSE R2Dispatch(p, stale)
DsRe(p) == /\ Round2 /\ pc[p] = "r_ds_re"
           /\ LET d == Dir(target[p]) IN
                R2Dispatch(p, d.ex /\ d.token = jt[p] /\ (h[p] # None => jt[p] # None))
           /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, aside, jt, ctx, target, hasMx>>

\* The outer check, after a failed mkdir of the lock.
ROut(p) == /\ Round2 /\ pc[p] = "r_out"
           /\ target' = Set(target, p, "lock") /\ ctx' = Set(ctx, p, "acq")
           /\ Go(p, "r_ds_dir")
           /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, jt, hasMx>>
\* The inner check, under the mutex.
RIn(p) == /\ Round2 /\ pc[p] = "r_in"
          /\ target' = Set(target, p, "lock") /\ phase' = Set(phase, p, "in")
          /\ Go(p, "r_ds_dir")
          /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<h, cur, aside, jt, ctx, hasMx>>

\* ---- dir_stale DIR: -d, read token (judged_token), read pid, lstart_of, read start
DsDir(p) == /\ Round2 /\ pc[p] = "r_ds_dir"
            /\ IF Dir(target[p]).ex THEN Go(p, "r_ds_tok") /\ UNCHANGED <<h, cur>>
                                    ELSE R2Verdict(p, FALSE)
            /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, aside, jt, ctx, target, hasMx>>
DsTok(p) == /\ Round2 /\ pc[p] = "r_ds_tok"
            /\ jt' = Set(jt, p, Dir(target[p]).token) /\ Go(p, "r_ds_pid")
            /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, ctx, target, hasMx>>
DsPid(p) == /\ Round2 /\ pc[p] = "r_ds_pid"
            /\ LET d == Dir(target[p]) IN
                 IF d.pid = None
                   THEN R2Verdict(p, d.ex /\ d.old)   \* pid-less: stale if over 1 min
                   ELSE /\ h' = Set(h, p, d.pid) /\ Go(p, "r_ds_live") /\ UNCHANGED cur
            /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, aside, jt, ctx, target, hasMx>>
DsLive(p) == /\ Round2 /\ pc[p] = "r_ds_live"
             /\ IF StartOf(h[p]) = None
                  THEN R2Verdict(p, TRUE)
                  ELSE /\ cur' = Set(cur, p, StartOf(h[p])) /\ Go(p, "r_ds_start")
                       /\ UNCHANGED h
             /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, aside, jt, ctx, target, hasMx>>
DsStart(p) == /\ Round2 /\ pc[p] = "r_ds_start"
              /\ LET s == Dir(target[p]).start IN R2Verdict(p, ~(s = None \/ s = cur[p]))
              /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, aside, jt, ctx, target, hasMx>>

\* ---- mutex_take: mkdir the mutex and write pid, start, token; else judge it,
\* and if its taker is dead, break it. The writes run inside `if mutex_take`,
\* where set -e is off: a failed write is ignored, and a write lands in
\* whatever mutex dir is there.
MtMkdir(p) == /\ Round2 /\ pc[p] = "r_mt"
              /\ IF ~mutex
                   THEN /\ mutex' = TRUE /\ mutexOld' = FALSE /\ Go(p, IF R2Fix THEN "r_mt_wtoken" ELSE "r_mt_wpid")
                        /\ hasMx' = Set(hasMx, p, TRUE) /\ UNCHANGED target
                   ELSE /\ target' = Set(target, p, "mutex") /\ Go(p, "r_ds_dir")
                        /\ UNCHANGED <<mutex, mutexOld, hasMx>>
              /\ UNCHANGED <<mpid, mstart, mtoken>>
              /\ KeepL /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, jt, ctx>>
MtWrite(p, from, to, file) ==
  /\ Round2 /\ pc[p] = from /\ Go(p, to)
  /\ IF ~mutex THEN UNCHANGED <<mpid, mstart, mtoken>>
     ELSE CASE file = "pid"   -> mpid' = p   /\ UNCHANGED <<mstart, mtoken>>
            [] file = "start" -> mstart' = p /\ UNCHANGED <<mpid, mtoken>>
            [] file = "token" -> mtoken' = p /\ UNCHANGED <<mpid, mstart>>
  /\ UNCHANGED <<mutex, mutexOld>> /\ KeepL /\ KeepE
  /\ UNCHANGED <<phase, h, cur, aside, jt, ctx, target, hasMx>>
MtWPid(p)   == MtWrite(p, "r_mt_wpid", "r_mt_wstart", "pid")
MtWStart(p) == MtWrite(p, "r_mt_wstart", IF R2Fix THEN MtWon(p) ELSE "r_mt_wtoken", "start")
MtWToken(p) == MtWrite(p, "r_mt_wtoken", IF R2Fix THEN "r_mt_wpid" ELSE MtWon(p), "token")

\* mv <lock>.reclaim <lock>.reclaim.broken.$$.N: atomic, takes whatever mutex is there now.
MtMv(p) == /\ Round2 /\ pc[p] = "r_mv"
           /\ IF mutex
                THEN /\ aside' = Set(aside, p, [ex |-> TRUE, pid |-> mpid, start |-> mstart,
                                                token |-> mtoken])
                     /\ mutex' = FALSE /\ mutexOld' = FALSE
                     /\ mpid' = None /\ mstart' = None /\ mtoken' = None
                     /\ Go(p, "r_cmp")
                ELSE /\ Go(p, MtLost(p)) /\ UNCHANGED <<aside, mutex, mutexOld, mpid, mstart, mtoken>>
           /\ KeepL /\ KeepE /\ UNCHANGED <<phase, h, cur, jt, ctx, target, hasMx>>
\* The moved mutex is the one judged dead: remove it. Else put it back.
MtCmp(p) == /\ Round2 /\ pc[p] = "r_cmp"
            /\ IF aside[p].token = jt[p]
                 THEN aside' = Set(aside, p, NoAside) /\ Go(p, MtLost(p))
                 ELSE Go(p, "r_put") /\ UNCHANGED aside
            /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, h, cur, jt, ctx, target, hasMx>>
\* Put back: mkdir the mutex; if that fails, the moved mutex is removed anyway.
MtPut(p) == /\ Round2 /\ pc[p] = "r_put"
            /\ IF ~mutex
                 THEN /\ mutex' = TRUE /\ mutexOld' = FALSE /\ Go(p, "r_put_mv")
                      /\ UNCHANGED aside
                 ELSE /\ PutBackMayFail
                      /\ aside' = Set(aside, p, NoAside) /\ Go(p, MtLost(p))
                      /\ UNCHANGED <<mutex, mutexOld>>
            /\ UNCHANGED <<mpid, mstart, mtoken>>
            /\ KeepL /\ KeepE /\ UNCHANGED <<phase, h, cur, jt, ctx, target, hasMx>>
\* mv -f the moved pid, start, token into it, then remove the moved dir.
MtPutMv(p) == /\ Round2 /\ pc[p] = "r_put_mv"
              /\ IF mutex THEN /\ mpid' = aside[p].pid /\ mstart' = aside[p].start
                               /\ mtoken' = aside[p].token
                          ELSE UNCHANGED <<mpid, mstart, mtoken>>
              /\ aside' = Set(aside, p, NoAside) /\ Go(p, MtLost(p))
              /\ UNCHANGED <<mutex, mutexOld>>
              /\ KeepL /\ KeepE /\ UNCHANGED <<phase, h, cur, jt, ctx, target, hasMx>>

\* ---- under the mutex: re-read the lock's token; remove only if unchanged
RcTok(p) == /\ Round2 /\ pc[p] = "r_rc_tok"
            /\ Go(p, IF ltoken = jt[p] THEN "r_rc_rm" ELSE "r_give")
            /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, jt, ctx, target, hasMx>>
\* rm_dir: rm -f pid start token, then rmdir.
LockRm(p, from, to) ==
  /\ Round2 /\ pc[p] = from /\ Go(p, to)
  /\ lpid' = None /\ lstart' = None /\ ltoken' = None /\ UNCHANGED <<lock, lockOld>>
  /\ KeepM /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, jt, ctx, target, hasMx>>
LockRmdir(p, from, to) ==
  /\ Round2 /\ pc[p] = from /\ Go(p, to)
  /\ IF lock /\ LockEmpty THEN lock' = FALSE ELSE UNCHANGED lock
  /\ UNCHANGED <<lpid, lstart, ltoken, lockOld>>
  /\ KeepM /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, jt, ctx, target, hasMx>>
RcRm2(p)    == LockRm(p, "r_rc_rm", "r_rc_rmdir")
RcRmdir2(p) == LockRmdir(p, "r_rc_rmdir", "r_give")

\* ---- mutex_give: remove the mutex only if its token is mine ------------------
AfterGive(p) == IF ctx[p] = "acq" THEN Go(p, "try") /\ UNCHANGED alive ELSE Exit(p)
Give(p) == /\ Round2 /\ pc[p] = "r_give"
           /\ IF mutex /\ mtoken = p THEN Go(p, "r_give_rm") /\ UNCHANGED <<alive, hasMx>>
                                    ELSE AfterGive(p) /\ hasMx' = Set(hasMx, p, FALSE)
           /\ KeepL /\ KeepM /\ UNCHANGED <<reused, phase, h, cur, aside, jt, ctx, target>>
GiveRm(p) == /\ Round2 /\ pc[p] = "r_give_rm" /\ Go(p, "r_give_rmdir")
             /\ mpid' = None /\ mstart' = None /\ mtoken' = None /\ UNCHANGED <<mutex, mutexOld>>
             /\ KeepL /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, jt, ctx, target, hasMx>>
GiveRmdir(p) == /\ Round2 /\ pc[p] = "r_give_rmdir"
                /\ IF mutex /\ MutexEmpty THEN mutex' = FALSE /\ mutexOld' = FALSE
                                          ELSE UNCHANGED <<mutex, mutexOld>>
                /\ AfterGive(p) /\ hasMx' = Set(hasMx, p, FALSE)
                /\ UNCHANGED <<mpid, mstart, mtoken>>
                /\ KeepL /\ UNCHANGED <<reused, phase, h, cur, aside, jt, ctx, target>>

\* ---- release_lock (EXIT trap): mutex_take (retried; gives up after 35 s),
\* then rm_dir the lock if its token is mine, then mutex_give.
Rel2(p) == /\ Round2 /\ pc[p] = "r_rel"
           /\ ctx' = Set(ctx, p, "rel") /\ Go(p, "r_mt")
           /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, jt, target, hasMx>>
RelGiveUp2(p) == /\ Round2 /\ pc[p] = "r_rel" /\ ctx[p] = "rel" /\ mutex /\ Exit(p)
                 /\ KeepL /\ KeepM /\ UNCHANGED <<reused, phase, h, cur, aside, jt, ctx, target, hasMx>>
RelTok2(p) == /\ Round2 /\ pc[p] = "r_rel_tok"
              /\ Go(p, IF lock /\ ltoken = p THEN "r_rel_rm" ELSE "r_give")
              /\ KeepL /\ KeepM /\ KeepE /\ UNCHANGED <<phase, h, cur, aside, jt, ctx, target, hasMx>>
RelRm2(p)    == LockRm(p, "r_rel_rm", "r_rel_rmdir")
RelRmdir2(p) == LockRmdir(p, "r_rel_rmdir", "r_give")

R2Step(p) == \/ ROut(p) \/ RIn(p) \/ DsDir(p) \/ DsTok(p) \/ DsPid(p) \/ DsLive(p) \/ DsStart(p) \/ DsRe(p)
             \/ MtMkdir(p) \/ MtWPid(p) \/ MtWStart(p) \/ MtWToken(p)
             \/ MtMv(p) \/ MtCmp(p) \/ MtPut(p) \/ MtPutMv(p)
             \/ RcTok(p) \/ RcRm2(p) \/ RcRmdir2(p)
             \/ Give(p) \/ GiveRm(p) \/ GiveRmdir(p)
             \/ Rel2(p) \/ RelGiveUp2(p) \/ RelTok2(p) \/ RelRm2(p) \/ RelRmdir2(p)

Next == \/ \E p \in Procs : Step(p) \/ R2Step(p) \/ Die(p)
        \/ \E x \in Pids : ReusePid(x)
        \/ MutexAges \/ LockAges

Spec == Init /\ [][Next]_vars

TypeOK == /\ lock \in BOOLEAN /\ mutex \in BOOLEAN
          /\ lpid \in Pids \cup {None} /\ lstart \in Pids \cup {None}
          /\ ltoken \in Pids \cup {None}

\* ---- properties --------------------------------------------------------------
\* At most one process between acquiring the lock and releasing it.
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

\* Round2: at most one live process believes it holds <lock>.reclaim (between
\* mutex_take returning 0 and mutex_give). Two breakers that both succeed, or
\* a put-back that destroys or overwrites a live taker's mutex, break this.
MutexExclusion == Cardinality({p \in Procs : alive[p] /\ hasMx[p]}) <= 1

\* Round2: <lock>.reclaim never names a live process that does not believe it
\* holds it (a put-back that resurrects a mutex its taker already gave up
\* breaks this: everyone then waits for that process to exit).
NoOrphanMutex == ~(mutex /\ mpid \in Procs /\ mtoken = mpid /\ alive[mpid] /\ ~hasMx[mpid])

\* Bounded proxy for "a dead holder's lock is eventually reclaimable": a lock
\* whose pid file names a dead process is judged stale by the next check (a
\* pid-less lock always is, once it is a minute old).
DeadHolderReclaimable ==
  (lock /\ lpid # None /\ ~alive[lpid]) =>
     \/ StartOf(lpid) = None
     \/ (lstart # None /\ StartOf(lpid) # lstart)

\* A short trace view (ALIAS in the .cfg): where each process is, and the lock.
Show(x) == IF x = None THEN "-" ELSE IF x = Reused THEN "reused" ELSE x
Alias == [ pc    |-> pc,
           lock  |-> IF lock THEN <<"pid", Show(lpid), "start", Show(lstart),
                                    "token", Show(ltoken)>> ELSE "absent",
           mutex |-> IF ~mutex THEN "absent"
                     ELSE IF Round2 THEN <<"pid", Show(mpid), "token", Show(mtoken)>>
                     ELSE IF mutexOld THEN "over 30 s" ELSE "fresh",
           alive |-> [p \in Procs |-> alive[p]],
           aside |-> [p \in Procs |-> IF aside[p].ex THEN Show(aside[p].token) ELSE "-"] ]
=============================================================================
