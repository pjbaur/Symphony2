# Symphony2

A retrospective-driven rebuild of the Symphony service (Elixir/OTP). Symphony is
a long-running automation service that continuously reads work from an issue
tracker (Linear), creates an isolated workspace per issue, and runs a coding
agent (Codex app-server) inside it to drive the issue toward a handoff state.

This rebuild reaches the same conformance as MySymphony via the process and
architecture its 2026-07-02 retrospective prescribed: CI from the first PR,
vertical reviewed slices, async I/O off the scheduler loop, and safe-by-default
trust posture. See **`docs/plans/plan-rebuild.md`** and
**`docs/RETROSPECTIVE-2026-07-02.md`**.

## Status

Built slice by slice. Current: **Slice 1 — in-process dispatch→handoff skeleton**
(`Scheduler` + `IssueRunner` + behaviours + `Config`, proven by an in-process Mox
test). The out-of-process offline e2e (the ported `test/support/` harness) lights
up in a later slice once the escript boots a full runtime. Remaining slices are in
`docs/plans/plan-rebuild.md`; see also `SLICE1-NOTES.md`.

## Build, test, run

```sh
mix deps.get
mix test
mix escript.build        # produces ./symphony2
./run.sh [path/to/WORKFLOW.md] [--port N]
```

## Testing tiers

| Tier | Requires | What it exercises |
|------|----------|-------------------|
| Default | nothing (offline) | Unit + harness self-tests. Always safe. |
| Full e2e (mock) | `SYMPHONY_TEST_TRACKER_MODE=mock` — **no creds** | Real `./symphony2` escript vs in-process fake Linear + mock Codex. |
| Read-only live | `LINEAR_API_KEY` (read) | Linear tracker read trio. |
| Full e2e live | `LINEAR_API_KEY` (write) + test-team vars | Real escript vs a dedicated Linear team. |

Live tiers self-skip on a clean `mix test`. Detail lands in `docs/e2e-testing.md`
(ported in slice 1).

## Module map

Namespace `Symphony.*`; OTP app atom `:symphony2`. Grows as slices land.

| Module | Role (spec §) | Origin |
|--------|---------------|--------|
| `Symphony.Config` / `Workflow.Loader` | parse `WORKFLOW.md` → typed config (§5–6) | ported from MySymphony |
| `Symphony.Issue` | normalized issue record (§4) | ported |
| `Symphony.Tracker` / `Symphony.Codex` | adapter behaviours + impl registry (§10–11) | ported |
| `Symphony.Scheduler.Policy` | pure eligibility / sort / retry / completion / dead-letter math (§8) | ported (was `Scheduler`) |
| `Symphony.Scheduler` | **single-authority GenServer**: slots, retry, dead-letter; no I/O (§7–8) | new (slice 1) |
| `Symphony.IssueRunner` | per-issue `gen_statem`: workspace → turn → report (§7) | new (slice 1) |
| `Symphony.Workspace` | readiness-marker create/reuse (§9.2 subset) | new (slice 1) |
| `Symphony.Runtime` | supervises `RunnerSup` + `Scheduler` | new (slice 1) |

See the target architecture (poller, persistence, HTTP surface) in
`docs/plans/plan-rebuild.md`.
