# External agent lanes — hosted coding agents steered through chat

A team may also have a hosted coding agent that is started and steered through a chat
conversation: one conversation per task, a sandbox the agent owns, PRs under the owner's login.
Overflow work can go there, but the agent is not a lane waaagh launches, and the first day of using
one showed gaps: duplicate sessions, dropped dispatches, lost lane names, frozen hand-offs, heads
no one reviewed, and artifacts the agent cannot see. This page is the lane kind for it. There is no
engine integration: the orchestrator talks to the agent in chat, and `external-lane.sh` keeps the
lane in `lanes.tsv` like any other lane (#433).

## The lane: session ID plus branch, never by title

An external lane is a `lanes.tsv` row keyed `ext:<session ID>`, with branch `work/<N>-<slug>` and
agent `external:<name>`. It is keyed by the conversation/session ID and the branch, never by title:
requested titles survived a single request but not a batch, and lanes keyed by name were lost.

1. **Reserve before you ask.** `"$SCRIPTS/external-lane.sh" reserve --issues N --branch work/N-<slug> --agent <name>`
   refuses (exit 3) an issue an active lane of any engine, an open PR, or an external session that
   is still working with no PR yet already has. A "stop if an open PR references #N" rule alone
   missed such a session, and the agent started a second session for the same issue. The
   reservation claims the issue as `ext:pending-<N>` before the request goes out.
2. **Bind when the session exists.** `external-lane.sh bind --issues N --session <ID>` rekeys the
   reservation to `ext:<ID>` in one write (`lane-claim.sh rekey`); the issue is never unclaimed in
   between. One task per conversation: a session that already holds an active lane is refused.
3. **Release a dropped request.** No session came back: `external-lane.sh release --issues N` ends
   the reservation. End a finished lane as any other: `lane-claim.sh set --worktree ext:<ID> --status merged|closed|abandoned`.
   `set` changes only the active row with that key: an earlier, ended row for the same key (a
   session bound again, an issue reserved again) keeps its status, and with no active row it
   answers `no active lane` (exit 3).
4. **Reservations expire.** A reservation never bound or released (a dispatch dropped and then
   forgotten) would hold its issue for every engine. One older than the pending TTL, 2 hours by
   default (`--ttl SECONDS` or `ORCHESTRATE_EXTERNAL_PENDING_TTL`), counts from its logged dispatch
   and is treated as abandoned: `reserve` on its issue ends it first and claims the issue again,
   and `reconcile` reports it `expired:` (`--apply` ends it). Bind a session within the TTL.
   `reserve` logs the dispatch before it claims the issue (and takes the line back if the claim is
   refused), so a reserve killed mid-claim still counts against the cap and still expires. A
   reservation with no logged dispatch, left by an older copy that logged after claiming, has no
   time to count from and reads `expired: ... reserved -` at once.

`external-lane.sh list` shows the active external lanes and the reservations not yet bound.

## Dispatch: one queue, a per-hour cap, one hub conversation

The agent creates at most a set number of conversations per rolling hour, and a request over that
is silently dropped. Set the cap (`--cap K` or `ORCHESTRATE_EXTERNAL_HOURLY_CAP`): `reserve` then
answers `wait: ... not before <ISO>` (exit 5) while the agent's dispatches in the last hour reach
it; keep the issue queued and dispatch it after that time. A released (dropped) dispatch still
counts. The cap check, the claim and the log line run under one lock, so parallel reserves (two
orchestrator sessions, a backgrounded loop) never pass the cap together. Send every dispatch from one hub conversation the agent already belongs to; asking it in a
conversation it had not joined sat for about 50 minutes and then started a duplicate session.

## The session prompt

Every session starts from this template (fill N, the branch and the issue link):

> Implement #N on branch `work/N-<slug>`.
> - First, stop with no changes if an open PR or another session already works on #N.
> - Write tests that fail without the fix and pass with it.
> - CI is the gate, not your sandbox: your sandbox cannot run the git hooks or view rendered
>   screenshots and goldens, so do not claim either was checked.
> - Open the PR with `Closes #N`. Never merge, never force-push.
> - If a comment on the PR starts `REPAIR-START`, stop pushing: someone else owns the branch.
> - When blocked, comment once on the issue saying what blocks you, and stop.
> - Post your evidence (test output, CI links) on the PR.

## Review relays

Relay a review as the verdict plus `file:line` findings, each with its evidence, and end it with
"push a fix pass and post the new head SHA". Record the verdict with `review-ledger.sh` as for any
PR, against the head SHA the agent posts.

## Hand-offs: say what stays allowed

After "ship verdict, don't push again" the agent refused to resolve a later conflict with main, and
the PR sat unmergeable. A ship hand-off states what stays allowed, for example: "Shipped at <SHA>.
Do not push again, except: only merge main in on conflict, then post the new head SHA."

## Agent-made heads

The agent merges main into its branch on its own when the PR conflicts. Every head the agent made
after the reviewed one gets a Delta review (the change since the reviewed head, plus the merge's
conflict resolutions) before the merge guard: a ship covers only the exact head it reviewed
(`review-quota.md`), and an agent-made merge commit is no exception.

## The orchestrator checks what the agent cannot

The agent cannot view the screenshots or goldens it renders, and its sandbox pushes with
`--no-verify`. The orchestrator opens rendered artifacts itself before a ship verdict, and treats
CI, never the sandbox, as the gate.

## Routing

Route only `cloud-ready` issues to an external lane (`routing.md`). An issue that depends on an
unlanded upstream change stays local or is held until the upstream change merges: the agent stops
cleanly, but strands the half-fix in its sandbox where no one else can pick it up.

## Registry drift and the free-issue pool

With many conversations live, the registry drifts: one campaign's list held 11 entries while 23
were live, so idle ones never got work. Each triage pass (`roles/triage-tick.md`) lists the live
sessions from the chat system (membership plus the naming convention) into a file, one ID per line,
and runs `"$SCRIPTS/external-lane.sh" reconcile --live FILE`: `unknown:` is a live session with no
lane (give it work through reserve + bind, or retire it), `dead:` a lane whose session is gone
(`--apply` ends it), `pending:` a reservation never bound (bind or release it), `expired:` one past
the pending TTL (`--apply` ends it).

`--apply` trusts the file to hold every live session: a missed one reads as `dead:`, and ending it
frees its issue for a duplicate dispatch while its session still works. So `--apply` needs a complete
membership read. It is refused (exit 3, nothing ended) when the file lists no session while bound
lanes exist, and when it would end more than half of the bound lanes; after checking the list, `--force`
allows the second. `--apply` reads and ends under the dispatch lock `reserve` holds, so it never
ends the fresh reservation of a `reserve` that is replacing an expired one (exit 4 while the lock
stays busy). A lane that ended between its read and its end (released or bound meanwhile) prints
`no active lane ... (ended since reconcile read it; skipped)` and is not an error.

With that many lanes the unowned issues run out. Before filling, run
`"$SCRIPTS/external-lane.sh" pool --free K --live FILE`, K being the count of
`"$SCRIPTS/issues-ranked.sh" --route cloud-ready --skip-in-pr --drop-blocked`. `low:` (exit 3) means
fewer free candidates than idle lanes: split large issues into slices (sub-issues) rather than file
new feature work to keep lanes busy.
