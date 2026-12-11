---
name: hive-learnings
description: "Push waaagh's operational learnings and the owner's way of operating into their Hive (hive.codes) account, and keep them current: the \"waaagh operations\" Brain (every campaign's learnings, rendered by hive-brain.sh), an optional operating-model Brain, the Workers standing instructions, and the spectra MCP server Hive runs in its VMs for load awareness. Updates Hive through the browser (Hive has no API for these), verifies, and records the sync. USE WHEN the user wants to sync, push, upload or refresh waaagh learnings or their operating rules in Hive, change Hive's standing worker instructions, update the spectra server in Hive, when hive-brain.sh status says stale, or after a learnings consolidation pass."
---

# Push waaagh learnings and operating style into Hive

Everything this skill pushes has a source file on the host, and Hive is only ever a copy of that
source. `SCRIPTS` below is `../orchestrate/scripts`, relative to this skill's base directory;
`HIVE` is `~/.claude/orchestrate/hive/` (under `ORCHESTRATE_STATE_DIR` when set), the owner's own
files, which the plugin never ships.

| In Hive | Where | Source here |
|---|---|---|
| **waaagh operations** Brain | Settings → Memory & Brains | `"$SCRIPTS/hive-brain.sh" render` (every repository's learnings under `~/.claude/orchestrate/*/learnings/`); its id is in `hive-brain.sh status` |
| Operating-model Brain (optional: the owner's standing rules for agents) | Settings → Memory & Brains | `$HIVE/operating-model.md`; its name and id are a row of `$HIVE/brains.tsv` (`name<TAB>id`) |
| Workers standing instructions (every new worker's prompt, 4000-character limit) | Settings → Workers → Custom instructions → Workers | `$HIVE/worker-instructions.txt` |
| **spectra** MCP server (a command Hive runs in each VM) | Settings → Skills & MCP | `spectra/hive-mcp-arg.txt` here (the `sh -c` argument) |

`hive-brain.sh`'s self-test is `bats "$SCRIPTS/hive-brain.bats"`. The `hive-cloud-agent` skill
passes the waaagh operations Brain plus every id in `brains.tsv` as `brainIds` on launch.

## Why a browser

Hive has no API for any of these: neither the hive MCP server nor the public REST API
(`https://hive.codes/api/v1/openapi.json`) can read or write Brains, worker instructions or MCP
servers. The settings pages on hive.codes are the only writer, so pushes run in the user's
browser, where they are signed in to Hive (Claude in Chrome: load its skill first; work in a new
tab and close it at the end). Do not write through Hive's internal `/api/...` endpoints; reading
one to verify is fine.

## Rules

- **The source is here, never in Hive.** Do not edit these in Hive by hand: the next push replaces
  them. Change a learning with `learning.sh` (`supersede`, `retire`) on the host; change the
  operating model or worker instructions by editing the file in `$HIVE`, after the user agrees to
  the change.
- **Nothing secret leaves the host.** `hive-brain.sh render` refuses (exit 3) when a line looks
  like a token or key; fix that learning, do not filter the output by hand. Check the other files
  the same way before a push: no tokens, emails or home-directory paths.
- **Worker instructions stay under 4000 characters** (Hive's counter shows `N / 4000`) and apply
  to every worker started after the save, scheduled runs included. Running workers keep the old
  ones. Put the rules every brief would otherwise repeat here (one issue per worker, low-disk
  builds, check spectra's `load` before heavy builds, file issues on GitHub), so briefs stay
  short.

## Sync the waaagh operations Brain

1. **Is it needed?** `"$SCRIPTS/hive-brain.sh" status`. `stale=no`: say so and stop. `never` or
   `yes`: go on. Note `brain_id` and `current_sha`.
2. **Render** into the scratchpad (exit 3: name the learning to fix and stop):
   `"$SCRIPTS/hive-brain.sh" render --out "<scratchpad>/waaagh-brain.md"`. Read the file: it is
   the exact text to put in the Brain.
3. **Open the Brain** at `https://hive.codes/settings/memory` and click its entry in the Brain
   library. With no ledger entry and no Brain of that name: **Create Brain**, set **Brain name**
   and the description ("Operational learnings from waaagh campaigns: lane safety, devices, CI and
   per-repository hazards. Suggest for any worker doing parallel-lane delivery work."), then
   **Save details**.
4. **Replace the document.** Click **Markdown** (Editor mode), then set the **Brain Markdown
   source** textarea to the file's full text with `form_input`. The editor saves on its own: the
   status beside the name moves to `saved · v<N+1>`.
5. **Verify** (below), after a reload so the saved version is what you compare.
6. **Find the Brain id** when the ledger has none: `read_network_requests` with pattern
   `/api/brains/brain-` after selecting the Brain; the id is the last path segment.
7. **Record**: `"$SCRIPTS/hive-brain.sh" record --sha <current_sha> --brain "waaagh operations"
   --brain-id <id>`. `status` then says `stale=no`.

## Push the operating-model Brain

Only when `$HIVE/operating-model.md` exists. Same steps 3 to 6 with that file as the text and the
Brain named as its `brains.tsv` row says (description: "The owner's standing rules for agent work:
autonomy and decisions, priorities, lanes, git, PRs and evidence, tests, review, CI and merging,
issues. Suggest for every worker."). Add or update its `brains.tsv` row with the id. There is no
ledger for it: compare the file with the Brain (Verify) to know whether a push is needed.

## Push the worker instructions

Open `https://hive.codes/settings/workers`. Leave **Applies to** on *Every hive*. Set the
**Workers** textarea (placeholder "e.g. Run the focused tests before the full suite…") to
`$HIVE/worker-instructions.txt` with `form_input`, check the counter is under 4000, click **Save
instructions**, reload and read the value back. Leave the **Your hive** box and the worker
defaults (delivery, branch names, extra steps) as they are unless the user asks: the defaults are
"Merge when checks pass" (`merge-when-green`, seen 2026-11-28) and `goal-<id>` branches, so a
launch that must not merge passes `workerOptions.delivery: "pull-request"` itself.

## The spectra MCP server

Hive runs it in each session VM as `sh -c '<spectra/hive-mcp-arg.txt>'`, with a 60 s startup
timeout. The script installs spectra's pinned Linux release (checksum-verified against the
release's `checksums.txt`) into `$HOME/.local/share/spectra-<version>` on first use, then execs
`spectra-mcp` on stdio. Hive starts the command **with `HOME` unset**, so the script resolves a
home itself (`getent passwd`, else `$TMPDIR`); a plain `$HOME` fails with "HOME: parameter not
set".

- **Cost:** it adds about 7.5k tokens of tool schemas to every turn of every worker (the full
  toolset; spectra-mcp has no tool filter yet). Turn it on as a session default only on the
  user's request; Hive says new turns pick up the change.
- **Use in a VM:** `load` gives the admit/hold/backoff verdict. It is cgroup-aware
  (`effective_cpus`), but its limit still scales with the host's CPU count, and its default
  8 GiB free-memory floor holds a small VM: pass `min_free_gb` / `max_load_per_cpu` sized to the
  VM. `memory`, `system`, `process`, `orphans`, `lineage`, `owner` also work on Linux; the macOS-only
  tools (`inspect_app`, `logs`, `services`, `timemachine`, `updates`) do not.
- **Upgrade:** change `v=v0.3.2` in `spectra/hive-mcp-arg.txt` by PR, test it in a Linux container
  with `env -i` (no HOME) on amd64 and arm64, then paste it as argument 2 under **Edit spectra**,
  save, and click **Test**.

## Verify

Check in the page with `javascript_tool`, returning only true/false or numbers (hashes or text
returned out of the page may be blocked). Hive normalizes the Markdown it saves: it drops trailing
newlines and inserts a blank line after headings. So compare the non-blank lines: in the page, join
the textarea value's non-blank lines with `\n`, add a final `\n`, hash it with
`crypto.subtle.digest("SHA-256", …)`, and compare it with the same hash of the source file
(`python3 -c` locally). A mismatch: set the text again once; still wrong, stop and report.

## When to sync

- After `learning.sh consolidate --done`, and whenever `learning.sh add` wrote a `global` learning.
- Before launching Hive workers (the `hive-cloud-agent` skill checks `hive-brain.sh status`).
- When the operating model or worker instructions change, and when the user asks.

## Default Brain

Hive marks an account's first Brain as its default (`isDefault`). Change which Brain is the default
only when the user asks; `hive-cloud-agent` passes every Brain id in `brainIds`, so a worker it
launches gets them whichever is the default.
