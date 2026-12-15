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

## Launching: take a token, release it, back off on "full"

Every Hive launch goes through the pool, one at a time:

1. `hive-pool.sh take --repo O/R --workers FILE` before the launch. It takes the pool lock
   (`_slots.sh`'s `slot_lock` on the pool directory) and prints a token path, or refuses:
   - **exit 4**: no free slot. A `full` backoff is on, or free is 0. Launches of the last 60 s and
     tokens held longer count as running for their repository, so two orchestrators on this host
     never both launch into the last slot, and one orchestrator launching several workers against
     the same saved `hive_workers` answer stops at its share. A launch or token dated after now (a
     clock stepped back) counts too and is kept. One dated more than 300 s after now is clamped: stamped now, so it expires from now, and a `full` end more than an hour ahead is read as an hour ahead. A `hive_workers` answer saved after a launch can
     already show that worker, so it counts twice for 60 s (300 s while its token is held): the pool
     only under-launches for that while, so release promptly and re-read `hive_workers` once a tick.
   - **exit 5**: the pacer. Hive allows 20 launches a minute on the account, and 20 takes were
     recorded on this host in the last 60 s. The message says when the next one is allowed.
2. Launch with `hive_launch_session`.
3. `hive-pool.sh release --token PATH` when the launch returns, whatever its answer. A token not
   released expires 300 s after its take.
4. If Hive answered "Session limit reached", run `hive-pool.sh full` (default 600 s, about one
   tick; `--for SECONDS`, 1 to 3600). The account is **full**: every orchestrator on this host then
   gets free 0 and `take` exit 4 until it ends. Launch nothing more on Hive this tick, put the
   issue back to be planned next tick (cloud routines may take it), and do not count it as a
   worker failure, a retry or a strike against the issue.

Two orchestrators on different hosts can still both see a free slot in the same minute; Hive's own
limit settles that race, and the `full` backoff then holds this host back.

## Where the pool lives

On one host the pool is `~/.claude/orchestrate/hive-pool/` (`--pool DIR`, or
`ORCHESTRATE_HIVE_POOL`). Beats are written under a flock on `demand.lock`; `full`, `launches` and
the tokens in `launch/` under the pool lock. Reads need no lock, because each write replaces the
file whole (a temp file and `mv`). Cloud orchestrators in traveling mode do not see this
directory: until the travel state store carries a demand file per repository, they take part only
through the running counts that Hive reports.
