# Hive pool: one fair share of the account's slots

Several orchestrators share one Hive account (#718): each campaign's orchestrator, the traveling
routines, and the owner launching by hand. Hive Cloud allows 15 sessions running at once on the
account. A session counts while it is starting, working or waiting for an answer; idle, archived,
stopped and failed sessions do not. Without a shared view, one busy campaign takes every slot and
the next orchestrator gets "Session limit reached".

`scripts/hive-pool.sh` splits the slots by weighted max-min fairness. Its header is the reference
for flags, files and exit codes; this page is how the orchestrator uses it.

## Each tick

1. **Read usage from Hive.** Call `hive_workers` (`limit: 50`, no repository filter: every
   repository counts) and save its text to a file. Usage always comes from Hive, never from local
   launch records, so workers that other hosts, cloud routines or the owner started count too.
2. **Publish demand.**
   `hive-pool.sh beat --repo O/R --demand N`, where N is the number of cloud-ready issues
   `engine-route.sh` would give Hive with unlimited slots, plus the PRs waiting on a Hive repair.
   Beat every tick, with 0 when there is nothing for Hive: a beat older than 30 minutes counts as
   no demand, so a campaign that stops beating gives its share back.
3. **Plan.** `engine-route.sh plan --free local=N,hive=auto,cloud=K --hive-workers FILE`. It asks
   `hive-pool.sh free` for this repository. When Hive has no free slot, the cloud-ready issues go
   to cloud routines (the engine with more free slots wins).
4. **Report.** Add `hive-pool.sh report --repo O/R --workers FILE` to the tick report. It prints
   one line, for example
   `hive: running 6/15 (o/big 6) share o/big 11 o/small 3 free o/small 3`.

## The share

- The pool is `cap - reserve`: `hive-cap` (default 15) minus `hive-reserve` (default 1, kept for
  the owner's own workers), both files in the pool directory.
- Repositories with a fresh beat and demand of at least 1 take part. Each gets 1 first; then slots
  go one at a time to the repository with the lowest `(share + 1) / weight` that is still below
  its demand. No repository gets more than it asked for.
- `hive-weights` holds `owner/repo weight` lines; a repository without one weighs 1.
- `free = max(0, min(share - running_repo, cap - reserve - running_total))`.

## Reclaim without cancelling

A repository running more than its share gets free 0 and launches nothing until its own workers
finish. Nothing is cancelled to rebalance: cancelling a worker needs the owner's yes. The share is
recomputed every tick, so it follows demand within one tick.

## Races and "Session limit reached"

Two orchestrators can both see a free slot and launch in the same minute. Hive's own limit settles
that race. A launch answered "Session limit reached" means the account is **full**: launch nothing
more on Hive this tick, put the issue back to be planned next tick (cloud routines may take it),
and do not count it as a worker failure, a retry or a strike against the issue. Hive also limits
launches to 20 a minute; launch Hive workers one at a time.

## Where the pool lives

On one host the pool is `~/.claude/orchestrate/hive-pool/` (`--pool DIR`, or
`ORCHESTRATE_HIVE_POOL`). Beats are written under a flock on `demand.lock`; reads need no lock,
because each write replaces the file whole. Cloud orchestrators in traveling mode do not see this
directory: until the travel state store carries a demand file per repository, they take part only
through the running counts that Hive reports.
