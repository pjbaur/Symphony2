# Plan: Rebuild Symphony as `Symphony2` (retrospective-driven)

## Context

`MySymphony` (this repo, `/home/user/repo`) is a working Elixir/OTP service that
polls Linear, creates per-issue workspaces, and runs a Codex app-server coding
agent in each until the issue reaches a handoff state. It meets Core Conformance
and has a genuinely strong offline test story — but the 2026-07-02 retrospective
(`docs/RETROSPECTIVE-2026-07-02.md`) documents that it got there badly: a
105k-line big-bang commit, spec reviewed *after* implementation, a 1,137-line
god-GenServer doing blocking HTTP in its message loop, **no CI ever**, and
inverted (max-trust) starter defaults.

This project rebuilds the same service in a fresh repo,
`git@github.com:pjbaur/Symphony2.git` (already created; local clone with remote
set), incorporating every "do differently" item. The goal is not new features —
it is to reach the same conformance via the process and architecture the retro
says we should have used the first time. **MySymphony is not modified**; it is
the source to port hardened assets *out of*.

### Verified against the current MySymphony tree (all retro claims hold)

| Claim | Verified |
|-------|----------|
| No CI | No `.github/` directory exists. |
| God-GenServer + blocking I/O | `lib/symphony/orchestrator.ex` = **1,137 lines**; synchronous tracker fetches inside `handle_*` at `orchestrator.ex:138/400/919`. |
| Pure-ish decision core exists but co-located | `lib/symphony/scheduler.ex` = 240 lines. |
| Spec weight | `docs/SPEC.md` = **2,499 lines**. |
| Unpinned schemas | `schema/` holds 40+ generated JSON files, **no `schema/VERSION`**. |
| Harness is the standout asset | `test/support/symphony_e2e_case.ex` (486), `mock_linear_server.ex` (381), `mock_app_server.exs` (176) all present. |
| Credential-free e2e is real | `symphony_e2e_case.ex:45` short-circuits on `SYMPHONY_TEST_TRACKER_MODE=mock`. |
| Behaviour seams clean | `lib/symphony/tracker.ex` (behaviour + kind registry), `lib/symphony/codex.ex` (behaviour), `Tracker.Null` stub. |

### Execution model (important)

This remote session is bound to the MySymphony repo and cannot push to
Symphony2, so **its output is this plan**. You run the build in the Symphony2
clone, one PR per slice, copying the files named below out of a MySymphony
checkout. Confirmed decisions: **Elixir/OTP** (one-way door — kept: the retro's
fixes are OTP-shaped); **port the test harness verbatim, write all `lib/` fresh
as vertical slices**; **keep the `Symphony.*` module namespace** (only the OTP
app atom `:symphony2` and escript name `symphony2` change, so the ported Mox
mocks `Symphony.TrackerMock` / `Symphony.CodexMock` and `E2ECase` attach with
zero renames); bootstrap work via plan checklist + PRs, migrate to Linear once
the dispatch loop self-hosts.

## Retrospective items → how this plan addresses each

| # | Problem | Fix in this plan |
|---|---------|------------------|
| 1 | Big-bang unreviewable commit | Vertical slices, each its own reviewed PR (Build Order). Empty initial commit → CI scaffold → slice 1 … |
| 2 | Spec reviewed after implementation | Leaner spec written first; **one end-to-end slice validates it before the full build**. Completion predicate + retry cap + `.symphony-ready` marker are slice-1 acceptance criteria, not late discoveries. |
| 3 | God-GenServer + blocking I/O | New OTP shape: `DynamicSupervisor` + per-issue `gen_statem`; `Scheduler` owns *decisions*, delegates *I/O* to `Task`s; `Tracker.Poller` + `Persistence` are separate processes. No blocking `Req` in a `handle_*`. |
| 4 | No CI, ever | GitHub Actions in the **first** PR; every slice PR gated. |
| 5 | Inverted trust defaults | Starter `WORKFLOW.md` ships restrictive (conservative approval, no-network sandbox, deploy-key/scoped-token clone) with a commented high-trust block. |
| 6 | No dogfooding; prompt-named docs | Migrate tracking to Linear once self-hosting; name plan docs for content (`plan-*.md`). |
| 7 | Unpinned schemas; CLAUDE.md path drift; manual smoke | `schema/VERSION` pins the generator; assert app-server reported version at session start; correct CLAUDE.md paths day one; scripted smoke. |

## Target architecture (the retro #3 rewrite)

Single **authority over state**, not single-threaded **I/O**.

```
Symphony.Application
└── Symphony.Runtime (supervisor, started by Boot after config validation)
    ├── Config.Store            # last-known-good config; hot-reload target
    ├── Workflow.Watcher        # file_system watch on WORKFLOW.md
    ├── Persistence             # own process; debounced snapshot writes (opt-in)
    ├── Tracker.Poller          # owns poll timer; runs fetch in a Task,
    │                           #   delivers {:candidates, result} to Scheduler
    ├── Scheduler (GenServer)   # SINGLE AUTHORITY over runtime state:
    │                           #   eligibility, concurrency slots, retry/backoff,
    │                           #   dead-letter, snapshot. No blocking I/O.
    ├── IssueRunnerSup          # DynamicSupervisor
    │   └── IssueRunner (gen_statem) × N   # one per in-flight issue lifecycle:
    │                           #   workspace → agent session → turn loop → exit
    └── HTTP (Bandit, loopback) # only when a port is configured
```

Key inversions vs. the original:
- **Poller runs the HTTP fetch in a `Task`** and messages the Scheduler. The
  Scheduler never calls `Req` from a `handle_*`, so `/api/v1/state` and
  `/refresh` stay responsive while Linear is slow.
- **Per-issue `gen_statem`** replaces the `running`/`claimed`/`task_refs` maps in
  `orchestrator.ex`; each lifecycle supervises itself and a crash isolates to one
  issue.
- **Persistence is its own process** — debounce timers/dirty flags leave the
  Scheduler.
- Pure decision modules stay pure and unit-tested in isolation: `Scheduler.Policy`
  (eligibility/sort/retry/dead-letter math — extracted from today's `scheduler.ex`),
  `Codex.Events`, `HTTP.Serializer`, `Issue`.

Recreate the behaviour seams with identical contracts so the ported harness
mocks attach unchanged: `Symphony.Tracker` (behaviour + kind registry),
`Symphony.Codex` (behaviour).

## Repo layout (Symphony2)

```
mix.exs                     # app: :symphony2, elixir ~> 1.20, escript name "symphony2", main Symphony.CLI
.github/workflows/ci.yml    # SLICE 0 — mix test + format + escript.build + mock e2e
.formatter.exs              # port
CLAUDE.md                   # correct paths day one (SPEC at docs/SPEC.md)
README.md                   # module map, testing tiers, conformance status
run.sh                      # port; exec ./symphony2 (chmod-600 env loader kept)
docs/
  SPEC.md                   # leaner rewrite (~1,200–1,500 lines)
  RETROSPECTIVE-2026-07-02.md  # copied in as reference
  e2e-testing.md            # port
  plans/plan-*.md           # content-named (this plan → plan-rebuild.md)
schema/
  VERSION                   # NEW: pinned `codex --version` that generated these
  v2/…                      # regenerated with that pinned version
WORKFLOW.md                 # SAFE-by-default starter (retro #5)
WORKFLOW.container.md
deploy/docker/…             # port the hardened container target
lib/symphony/…              # rebuilt fresh, slice by slice (namespace Symphony.*)
test/support/…              # PORTED VERBATIM (the standout asset)
test/{symphony,e2e}/…       # rebuilt alongside each slice
```

## Build order — vertical slices, each a reviewed PR

Dependency shape (each box is one PR; CI green + review gates every merge):

```mermaid
graph TD
    S0[Slice 0: Scaffold + CI] --> S1[Slice 1: Config load + one dispatch→handoff e2e]
    S1 --> S2[Slice 2: Polling + eligibility + concurrency]
    S2 --> S3[Slice 3: Retry / backoff / dead-letter + reconciliation]
    S1 --> S4[Slice 4: Workspace lifecycle + safety invariants]
    S4 --> S5[Slice 5: Codex app-server integration]
    S3 --> S6[Slice 6: Persistence process + startup restore]
    S2 --> S7[Slice 7: Observability + HTTP status surface]
    S1 --> S8[Slice 8: Dynamic reload]
    S5 --> S9[Slice 9: Safe-by-default workflow + deploy + scripted smoke]
    S2 --> S10[Slice 10: Migrate work tracking to Linear]
```

- **Slice 0 — Scaffold + CI (retro #4, #7).** `mix new` escript project;
  `.github/workflows/ci.yml` running `mix test`, `mix format --check-formatted`,
  `mix escript.build`, and the mock e2e; CLAUDE.md correct paths; `schema/VERSION`.
  First real commit after the empty one. *Accept:* CI green on an
  empty-but-compiling project.

- **Slice 1 — Config load + one end-to-end dispatch→handoff (retro #2, the
  spec-validating slice).** `Workflow.Loader` + `Config` + `Config.Store`;
  `Tracker` behaviour + `Tracker.Null`/mock; `Codex` behaviour + mock; a minimal
  `Scheduler` that dispatches **one** issue to **one** `IssueRunner` that runs
  **one** agent turn and reaches a **handoff** state. Port the mock Codex + mock
  Linear + `E2ECase` harness now; stand up the offline mock e2e. *Accept (the
  retro's late-discovered holes, front-loaded):* completion predicate terminates
  the loop; a workspace is reused only when `.symphony-ready` is present; no
  infinite retry by omission.

- **Slice 2 — Polling + eligibility + concurrency.** `Tracker.Poller`
  (Task-based fetch), `Scheduler.Policy` eligibility/sort/slot math,
  `DynamicSupervisor` for N runners. Real `Tracker.Linear` adapter — blocking
  `Req` lives **only inside the Poller's Task**.

- **Slice 3 — Retry / backoff / dead-letter + reconciliation (§8).** Retry
  timers, backoff cap, dead-letter, active-run reconciliation, stall-timeout
  kill, startup terminal cleanup.

- **Slice 4 — Workspace lifecycle + safety invariants (§9, §15.2).** Create/
  reuse/populate, hooks, and the mandatory invariants (cwd == workspace path,
  containment under `workspace.root`, name sanitization `[A-Za-z0-9._-]`,
  `.symphony-ready` marker). Safety tests non-negotiable.

- **Slice 5 — Codex app-server integration (§10).** `Codex.Client` over stdio
  Port; session startup **asserts the app-server's reported protocol version
  against `schema/VERSION`** (retro #7); streaming turn processing;
  `Codex.Events` token/rate-limit extraction.

- **Slice 6 — Persistence process (opt-in) + startup restore (§7.4, §14).**
  `Persistence` as its own process; restore + first-reconcile re-validation.

- **Slice 7 — Observability + HTTP status surface (§13).** `Log` structured
  JSON-lines; `HTTP.Router`/`Serializer`/`HTTP` on loopback, enabled only with a
  port. Snapshot stays responsive under slow Linear (the retro #3 acceptance
  test).

- **Slice 8 — Dynamic reload (§6.2).** `Workflow.Watcher` hot-reload; invalid
  reload keeps last-known-good and never crashes; config-versioning for in-flight
  runners (a retro #2 hole — specify it normatively).

- **Slice 9 — Safe-by-default starter workflow + deploy (retro #5, #7).**
  Restrictive `WORKFLOW.md` (no-network sandbox, conservative approval, deploy
  key/scoped token) with commented high-trust block; port hardened
  `deploy/docker/`; scripted live-smoke replacing the manual runbook.

- **Slice 10 — Migrate work tracking to Linear (retro #6).** Once slices 1–2
  self-host, stand up remaining slices as Linear issues in the configured
  project; the product drives its own backlog.

Deferred (correct WONTFIX/DEFER): orchestrator write-APIs (violates "Symphony
reads; agent writes"), SSH worker (Appendix A). `linear_graphql` stays opt-in,
off by default, project-scope mutation denied by default.

## Leaner spec (retro #2, #7)

Rewrite `docs/SPEC.md` to ~1,200–1,500 lines (from 2,499). Keep normative: §4
domain, §5–6 config contract, §7 state machine **with completion predicate and
retry cap normative from the start**, §8 scheduling, §9 workspace safety, §10
Codex protocol (deferring schema shapes to `schema/` per §5.3.6), §11 tracker
contract, §15 security. Compress §16 reference pseudocode; trim padded prose. The
spec is written first, but **slice 1 validates it before the full build commits** —
that is the methodology fix.

## Files to port from MySymphony (copy + adapt, do not re-derive)

Verified present in this checkout:
- `test/support/mock_app_server.exs` (176 lines) — stdlib-only v2 JSON-RPC
- `test/support/mock_linear_server.ex` (381 lines) — `:gen_tcp` HTTP + ETS
- `test/support/symphony_e2e_case.ex` (486 lines) — **preserve exactly** the
  `SYMPHONY_TEST_TRACKER_MODE=mock` short-circuit (`symphony_e2e_case.ex:45`)
- `test/support/linear_fixtures.ex`, `workflow_generator.ex`, `mocks.ex`
  (+ their `*_test.exs`)
- `run.sh` (chmod-600 env loader; retarget to `./symphony2`)
- `deploy/docker/*`, plus `deploy/` systemd/launchd templates
- `.formatter.exs`, `mix.lock` (as a dependency-version reference)

Leave behind (retro cruft): committed escript binary, `erl_crash.dump`, empty
`.gastown-ignore`, prompt-named `docs/create-a-*.md`.

## Verification

- **CI (every PR):** `mix test`, `mix format --check-formatted`,
  `mix escript.build` green — the guarantee the original never had.
- **Offline e2e (no credentials):**
  `SYMPHONY_TEST_TRACKER_MODE=mock mix test test/e2e/ --include integration` runs
  the real `symphony2` escript against mock Codex + mock Linear over real sockets.
- **Retro #3 regression test:** with Linear stalled, assert `GET /api/v1/state`
  still responds (< 1s) — proves I/O is off the Scheduler's message loop.
- **Slice-1 gate:** the dispatch→handoff e2e must terminate (completion predicate
  works) and refuse to reuse a workspace lacking `.symphony-ready`.
- **Credentialed tiers self-skip** on a clean `mix test` (no `LINEAR_API_KEY`).
- **Scripted smoke (slice 9):** stages a throwaway Linear issue via API, runs the
  escript, asserts post-conditions — replaces the manual runbook.

## First execution steps (in the Symphony2 clone)

1. Empty initial commit on `main`.
2. Copy this plan → `docs/plans/plan-rebuild.md`; copy
   `RETROSPECTIVE-2026-07-02.md` in as reference.
3. Slice 0 (scaffold + CI) as the first PR, then slices in dependency order —
   one PR each, CI green + review before merge.
