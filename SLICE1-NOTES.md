# Slice 1 — notes for the reviewer / implementer

**Shape (decided):** an **in-process** dispatch→handoff walking skeleton, not the
out-of-process escript e2e. The ported `test/support/` harness drives the *real*
`./symphony2` binary through its HTTP surface + filesystem, so the offline mock
e2e can only go green once the escript boots a full runtime (poller, Tracker.Linear,
Workspace, Codex.Client, HTTP — slices 2/4/5/7). Slice 1 instead proves the core
loop with Mox in-process, and the harness is ported now but **not yet wired**.

## What's in this bundle

**Faithful ports from MySymphony (trust these — copied, low risk):**
- `lib/symphony/{config,issue}.ex`, `lib/symphony/workflow/loader.ex`
- `lib/symphony/{tracker,codex}.ex` — behaviours; the only change is the app-env
  key `:symphony` → `:symphony2` in their `impl` functions.
- `lib/symphony/scheduler/policy.ex` — was `Symphony.Scheduler` (the pure core the
  retro praised), renamed; logic untouched.
- `test/support/*` — the whole harness, verbatim, except `symphony_e2e_case.ex`
  where `./symphony` → `./symphony2` (escript name).

**New for slice 1 (drafted here; verify with `mix test` locally):**
- `lib/symphony/scheduler.ex` — single-authority GenServer. No tracker/codex I/O
  in any `handle_*`; runners do the I/O and report one message back (retro #3).
- `lib/symphony/issue_runner.ex` — per-issue `:gen_statem` (`:preparing` →
  `:running` → stop).
- `lib/symphony/workspace.ex` — `.symphony-ready` marker create/reuse only.
- `lib/symphony/runtime.ex` — supervises `RunnerSup` + `Scheduler`.
- `test/symphony/scheduler/policy_test.exs`, `test/symphony/slice1_dispatch_test.exs`.

## The three retro holes, front-loaded as assertions

1. **Completion predicate terminates the loop** — `slice1_dispatch_test.exs`
   "releases it on handoff"; unit-covered in `policy_test.exs`.
2. **Workspace reuse requires `.symphony-ready`** — `Workspace.prepare/2` test:
   an unmarked dir is wiped+rebuilt; a marked dir is reused.
3. **No infinite retry by omission** — "retries with bounded backoff, then
   dead-letters": asserts exactly two turns before dead-letter with
   `max_failure_retries: 1`.

## I could not compile here (no Elixir toolchain in the planning container)

Run locally: `mix deps.get && mix format --check-formatted && mix compile
--warnings-as-errors && mix test`. If anything is red, the likely spots are:

- **Cross-process Mox** — the test uses `setup :set_mox_global` (requires
  `async: false`, which it sets) so the runner processes can call the mocks. If a
  stub isn't seen, that's the knob.
- **`:gen_statem` callbacks** — `callback_mode/0` returns `:handle_event_function`;
  `init/1` returns `{:ok, :preparing, data, [{:next_event, :internal, :prepare}]}`.
- **`--warnings-as-errors`** — I kept it on. The ported files are warning-clean in
  MySymphony; if a *new* module warns (unused var/alias), it's a one-line fix.

## Not in slice 1 (later, per the plan)

Tracker.Poller (2) · retry/reconciliation from live poll (3) · full workspace
safety + hooks (4) · Codex.Client stdio + schema-version assert (5) · Persistence
(6) · HTTP surface + wiring the ported offline e2e (7) · dynamic reload (8).
