// The directory lock of skills/orchestrate/scripts/main-sync.sh, in Quint: a minimal twin of
// MkdirLock.tla, written for the #479 comparison. It has holder death and the 30 s mutex break,
// but not PID reuse or the pid-less lock's 1 min age (MkdirLock.tla has both).
// One step = one file-system operation or one test of a value read earlier.
module mkdir_lock {
  const FIXED: bool  // false = before #475, true = with the #475 fix
  const BREAK: bool  // may a <lock>.reclaim over 30 s old be broken?
  const DEATH: bool  // may a process be killed (kill -9, no EXIT trap) at any step?

  pure val PROCS = Set(1, 2, 3)
  pure val GHOST = 0   // a holder that died before the run starts
  pure val NONE = -1   // an absent file or an empty read

  type Fs = { lock: bool, pid: int, start: int, token: int, mutex: bool, mutexOld: bool }
  type Proc = { pc: str, inner: bool, h: int, alive: bool }

  var fs: Fs
  var ps: int -> Proc

  pure def emptyLock(f: Fs): bool = f.pid == NONE and f.start == NONE and f.token == NONE
  val holders = PROCS.filter(p => ps.get(p).pc == "cs")

  // At most one process between acquiring the lock and releasing it.
  val mutualExclusion = holders.size() <= 1

  // ---- helpers ------------------------------------------------------------------------------
  def goto(p: int, l: str): int -> Proc = ps.setBy(p, q => { ...q, pc: l })
  def exit(p: int): int -> Proc = ps.setBy(p, q => { ...q, pc: "done", alive: false })
  // The end of lock_stale: where to go from a stale / not-stale verdict.
  def verdict(p: int, stale: bool): int -> Proc =
    ps.setBy(p, q => { ...q, h: NONE, pc:
      if (not(q.inner)) (if (stale) "mx_take" else "try") else (if (stale) "rc_rm" else "mx_rel") })
  def at(p: int, l: str): bool = ps.get(p).pc == l
  // mkdir <lock>.reclaim; on failure, stat it, and if it is over 30 s old, go rmdir it.
  action mutexTake(p: int, won: str, lost: str, brk: str): bool =
    if (not(fs.mutex)) all { fs' = { ...fs, mutex: true, mutexOld: false }, ps' = goto(p, won) }
    else all { fs' = fs, ps' = goto(p, if (fs.mutexOld) brk else lost) }

  // ---- acquire --------------------------------------------------------------------------------
  action try_(p: int): bool = all {
    at(p, "try"),
    if (not(fs.lock)) all { fs' = { ...fs, lock: true }, ps' = goto(p, "wpid") }
    else all { fs' = fs, ps' = ps.setBy(p, q => { ...q, pc: "chk_dir", inner: false }) },
  }
  // A write into a lock dir that is gone fails, and set -e ends the script.
  action write(p: int, src: str, dst: str, f: Fs): bool = all {
    at(p, src),
    if (fs.lock) all { fs' = f, ps' = goto(p, dst) }
    else all { fs' = fs, ps' = if (FIXED) goto(p, "rel_take") else exit(p) },
  }
  action writePid(p: int): bool = write(p, "wpid", "wstart", { ...fs, pid: p })
  action writeStart(p: int): bool = write(p, "wstart", if (FIXED) "wtoken" else "cs", { ...fs, start: p })
  action writeToken(p: int): bool = all { FIXED, write(p, "wtoken", "cs", { ...fs, token: p }) }
  action leave(p: int): bool = all { at(p, "cs"), fs' = fs, ps' = goto(p, if (FIXED) "rel_take" else "rel_read") }

  // ---- lock_stale: -d, read pid, is that PID alive, read start ----------------------------------
  action chkDir(p: int): bool = all {
    at(p, "chk_dir"), fs' = fs, ps' = if (fs.lock) goto(p, "chk_pid") else verdict(p, false),
  }
  action chkPid(p: int): bool = all {
    at(p, "chk_pid"), fs' = fs,
    ps' = if (fs.pid == NONE) verdict(p, false)  // no pid yet: young (no 1 min age here)
          else ps.setBy(p, q => { ...q, h: fs.pid, pc: "chk_live" }),
  }
  // A dead PID is stale. A live one is not: its start is always its own here (no PID reuse).
  action chkLive(p: int): bool = all {
    at(p, "chk_live"), fs' = fs,
    ps' = verdict(p, if (ps.get(p).h == GHOST) true else not(ps.get(ps.get(p).h).alive)),
  }

  // ---- reclaim under the mutex -----------------------------------------------------------------
  // The mutex is taken: judge the lock again, now as the reclaimer.
  action mxTake(p: int): bool = all {
    at(p, "mx_take"), fs.mutex, mutexTake(p, "chk_dir", "try", "mx_break"),
  }
  action mxTakeInner(p: int): bool = all { at(p, "mx_take"), not(fs.mutex),
    fs' = { ...fs, mutex: true, mutexOld: false },
    ps' = ps.setBy(p, q => { ...q, pc: "chk_dir", inner: true }) }
  action mxBreak(p: int): bool = all { at(p, "mx_break"), fs' = { ...fs, mutex: false, mutexOld: false }, ps' = goto(p, "try") }
  action rcRm(p: int): bool = all { at(p, "rc_rm"), fs' = { ...fs, pid: NONE, start: NONE, token: NONE }, ps' = goto(p, "rc_rmdir") }
  action rcRmdir(p: int): bool = all { at(p, "rc_rmdir"), fs' = { ...fs, lock: fs.lock and not(emptyLock(fs)) }, ps' = goto(p, "mx_rel") }
  action mxRel(p: int): bool = all { at(p, "mx_rel"), fs' = { ...fs, mutex: false, mutexOld: false }, ps' = goto(p, "try") }

  // ---- release through the EXIT trap -----------------------------------------------------------
  // Before #475: if the pid file names me, rm -f pid start; rmdir.
  action relRead(p: int): bool = all { not(FIXED), at(p, "rel_read"), fs' = fs,
    ps' = if (fs.pid == p) goto(p, "rel_rm") else exit(p) }
  // With #475: take the mutex (breaking one over 30 s old); if the token is mine, remove; rmdir mutex.
  action relTake(p: int): bool = all { FIXED, at(p, "rel_take"), mutexTake(p, "rel_tok", "rel_take", "rel_break") }
  action relBreak(p: int): bool = all { at(p, "rel_break"), fs' = { ...fs, mutex: false, mutexOld: false }, ps' = goto(p, "rel_take") }
  action relTok(p: int): bool = all { at(p, "rel_tok"), fs' = fs,
    ps' = goto(p, if (fs.lock and fs.token == p) "rel_rm" else "rel_unmutex") }
  action relRm(p: int): bool = all { at(p, "rel_rm"), fs' = { ...fs, pid: NONE, start: NONE, token: NONE }, ps' = goto(p, "rel_rmdir") }
  action relRmdir(p: int): bool = all { at(p, "rel_rmdir"), fs' = { ...fs, lock: fs.lock and not(emptyLock(fs)) },
    ps' = if (FIXED) goto(p, "rel_unmutex") else exit(p) }
  action relUnmutex(p: int): bool = all { at(p, "rel_unmutex"), fs' = { ...fs, mutex: false, mutexOld: false }, ps' = exit(p) }

  // ---- the environment ---------------------------------------------------------------------------
  action die(p: int): bool = all { DEATH, ps.get(p).alive, fs' = fs, ps' = ps.setBy(p, q => { ...q, pc: "dead", alive: false }) }
  // The process in the mutex has stalled over 30 s (or died): the mutex may now be broken.
  action mutexAges: bool = all { BREAK, fs.mutex, not(fs.mutexOld), fs' = { ...fs, mutexOld: true }, ps' = ps }

  action init = all {
    nondet held = Set(true, false).oneOf()
    fs' = { lock: held, pid: if (held) GHOST else NONE, start: if (held) GHOST else NONE,
            token: if (held and FIXED) GHOST else NONE, mutex: false, mutexOld: false },
    ps' = PROCS.mapBy(p => { pc: "try", inner: false, h: NONE, alive: true }),
  }
  action stutter = all { fs' = fs, ps' = ps }
  action procStep = {
    nondet p = PROCS.oneOf()
    any {
      try_(p), writePid(p), writeStart(p), writeToken(p), leave(p),
      chkDir(p), chkPid(p), chkLive(p),
      mxTakeInner(p), mxTake(p),
      mxBreak(p), rcRm(p), rcRmdir(p), mxRel(p),
      relRead(p), relTake(p), relBreak(p), relTok(p), relRm(p), relRmdir(p), relUnmutex(p),
      die(p),
    }
  }
  action step = any { procStep, mutexAges }
}

// Random simulation finds little when death is enabled at every step (most runs end in deaths),
// so each variant also comes without it.
module prefix { import mkdir_lock(FIXED = false, BREAK = false, DEATH = true).* }
module prefix_nodeath { import mkdir_lock(FIXED = false, BREAK = false, DEATH = false).* }
module fixed { import mkdir_lock(FIXED = true, BREAK = false, DEATH = true).* }
module fixed_break { import mkdir_lock(FIXED = true, BREAK = true, DEATH = true).* }
module fixed_break_nodeath { import mkdir_lock(FIXED = true, BREAK = true, DEATH = false).* }
