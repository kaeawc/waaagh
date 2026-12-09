---
name: organize-hive-worker
description: "Keep many parallel Hive (hive.codes) workers findable: name workers by one convention, sort them into sidebar sections by milestone and state, pin, snooze or archive them, and run a bulk pass that proposes renames and moves for the user to approve. USE WHEN the user says rename, tidy, organize, sort, group, file or clean up Hive workers or sessions, asks to put workers into sections, hives or milestones, says the Hive sidebar or Workers page is a mess, or asks how a Hive worker should be named. Launching and following workers is the hive-cloud-agent and manage-hive-worker skills."
---

# Organize Hive workers

Launching is `hive-cloud-agent`; following, answering and stopping workers is
`manage-hive-worker`. This skill only covers names and placement. Checked against Hive API `v1` and
hive.codes/docs on 2026-12-03.

## What the API can and cannot do

| Operation | API (hive MCP) | UI only |
|---|---|---|
| Name a worker at launch | `hive_launch_session` `name` | |
| Read name and title | `hive_workers`, `hive_list_sessions` (`name`, `title`, `titleSource`) | |
| Rename a live worker | none (no PATCH; `titleSource: "manual"` marks a UI rename) | **…** menu → **Rename…**, or ⌘K → **Rename…** |
| Sidebar sections | none (no section field on a session) | Select rows → **Move to section…** |
| Pin / snooze / mark unread | none | **…** menu, `⌥⌘P`; **More → Snooze…** |
| Archive | `hive_cancel_session` ends it (user's go-ahead) | **…** → **Archive**, swipe, or auto-archive |
| Hives (separate projects) | none; a worker joins the hive open when it starts | Hive switcher → **New hive…** |
| Drive the open Hive tab | `hive_control_viewer` (`open-session`, `search`) needs scope `viewer:control`, which the default OAuth grant lacks (403) | |

`hive_list_workspaces` / `hive_get_workspace` return goal sessions as legacy "workspaces" (name,
repo, agents). They are not folders and cannot group anything. There are no "channels" in Hive;
the grouping levels are **hive → sidebar section → Pinned / Snoozed**.

Renaming changes the worker's `@title` address, which `hive_follow`, `hive_message_session` and
other sessions use. After a rename, address workers by `session-…` id, never by an old `@title`.

## Naming convention

`<role><repo> #<issue>[+#<issue>] <short topic>`, at most about 60 characters, where `<repo>` is
the repository's short name:

| Role | Prefix | Example |
|---|---|---|
| Implement (default) | none | `app #187 guest clock model` |
| Orchestrator / long-running lane | `orch: ` | `orch: app M7 serial lane` |
| Repair (CI, conflicts, review follow-ups) | `repair: ` | `repair: app #1692 checks` |
| Review | `review: ` | `review: app #1691` |
| Investigation / research | `research: ` | `research: app #1654 build cost` |

- Issue numbers first so Workers-page search (title, repository, branch) finds `#187`.
- Topic: lowercase, a few words, no milestone (the section holds that), no trailing period.
- Leave Hive's own automated workers (`Fix checks: owner/repo#1692`, `Fix conflicts: …`) as
  named unless the user asks; they already carry the PR number. File them as repairs.
- A user who prefers another convention keeps it in the campaign's `lane-rules.md`; it wins.
- New launches pass the name as `name` in `hive_launch_session`, so no rename is needed later.

## Sections and placement

Sections live in the sidebar and are shared by the Workers page. Use:

| Section | Holds |
|---|---|
| `<repo> M<n> active` | the current milestone's working and ready workers (one per milestone in flight) |
| `<repo> needs you` | workers with a question, a plan to approve or an unseen failure |
| `<repo> repairs` | CI-fix, conflict and review-follow-up workers |
| `<repo> lanes` | orchestrators and standing lanes (also pin these) |

Done work does not go in a section: a worker in a section (or pinned) is exempt from automatic
archive. Archive finished workers instead (merged PR, ended run), so the sidebar shrinks. Snooze a
worker that waits on something external rather than inventing a "waiting" section. Hive's own
**Needs you** filter chip and Inbox already surface questions; the `needs you` section is for
workers the user wants to keep in view after answering.

A separate hive per repository keeps conversations and Workers pages apart, but workers cannot be
moved between hives: create the hive and switch to it before launching.

## Bulk pass (propose, then apply)

1. List: `hive_workers` with `repository: "owner/repo"`, `limit: 50` (add `includeEnded: true`
   when tidying archives). For name fields use `hive_list_sessions` (`limit: 100`, follow
   `nextCursor`) and keep `id`, `title`, `titleSource`, `status`, `activity.state`,
   `activity.question`, `goalPreview`, `agent.branch`.
2. Derive per worker: issue numbers (from title, goal preview or branch `work/<issue>-…`), role
   (goal starts `Fix checks`/`Fix conflicts`/`review` → repair/review; lane or `orchestrat` →
   orch), milestone (title or goal `milestone <n>`; else `gh issue view <n> --repo owner/repo
   --json milestone`), and state (question → needs you; failed; working/ready → active; ended or
   PR merged → archive).
3. Propose a table: `session id | current title | proposed title | section | pin/archive`. Skip
   rows already correct and rows with `titleSource: "manual"` unless the user asks (they renamed
   it by hand). Mark guesses with `?`.
4. Wait for the user to approve, edit or drop rows. Never rename, move or archive without that,
   except archiving finished workers, which the owner allows standing (`manage-hive-worker`).
5. Apply. Everything except archive-by-cancel is UI-only, so give the user a checklist grouped by
   action, quickest first:
   - **Move:** Workers page → search the repository → `⌘`-click the rows for one section →
     **Move to section…** → pick or create the section. Repeat per section.
   - **Pin:** same selection → **Pin**.
   - **Archive:** select → **…** → **Archive** (or swipe on a phone). Only on explicit approval:
     `hive_cancel_session` per id ends a live run (it stays resumable).
   - **Rename:** open each session → ⌘K → **Rename…** → paste the proposed title.
6. Verify with `hive_list_sessions`: titles now match and show `titleSource: "manual"`. Sections
   and pins are not visible through the API; ask the user to confirm them in the sidebar.

## When the API cannot do it

- Say plainly that the step is UI-only and hand over the checklist above with exact titles to
  paste; do not drive a browser unless the user asks for it in this conversation (then use the
  browser tools, one action at a time, and confirm before Archive or Stop).
- Prefer prevention: name workers correctly at launch and create the hive first.
- If `hive_control_viewer` gets `viewer:control` later, it can open each session in the user's tab
  (`open-session`) to speed up manual renames; it still cannot rename or move by itself.
- Re-check `hive_api_info` and the OpenAPI spec (`https://hive.codes/api/v1/openapi.json`, look for
  a PATCH on `/sessions/{id}` with `title` or a section field) before saying again that it is UI-only.
