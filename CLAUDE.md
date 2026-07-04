# Symphony2 — agent guide

Retrospective-driven rebuild of the Symphony service. Read the plan before
touching code: **`docs/plans/plan-rebuild.md`**. The critique that motivates
every decision is **`docs/RETROSPECTIVE-2026-07-02.md`**.

## Key files

| Path | Purpose |
|------|---------|
| `docs/SPEC.md` | Specification. Source of truth for behavior. (Leaner rewrite; slice 1 validates it before the full build.) |
| `docs/plans/plan-rebuild.md` | The build plan: architecture + vertical slices. |
| `WORKFLOW.md` | Runtime config (YAML front matter) + prompt template (Liquid). Ships **safe-by-default** (retro #5). |
| `lib/` | Implementation, built slice by slice. Namespace `Symphony.*` (app atom `:symphony2`). |
| `test/support/` | Ported harness: mock Codex app-server, mock Linear server, `E2ECase`. The standout asset — preserved verbatim. |
| `schema/VERSION` | Pinned `codex --version` that generated `schema/v2/` (retro #7). |
| `mix.exs` | Builds the `symphony2` escript (`main_module: Symphony.CLI`). |

Note the spec lives at **`docs/SPEC.md`**, not repo root — MySymphony's CLAUDE.md
got this wrong; do not repeat it.

## Ground rules (from the retro)

- **Every change is a reviewed PR with green CI.** No big-bang commits.
- **No blocking I/O in a GenServer `handle_*`.** Tracker fetch runs in a `Task`;
  the Scheduler owns state, not sockets.
- **Symphony reads; the agent writes.** No orchestrator write-APIs to the tracker.
- **Safety invariants are invariants:** cwd == workspace path, containment under
  `workspace.root`, name sanitization `[A-Za-z0-9._-]`, `.symphony-ready` marker.
- **Secrets:** never log tokens; empty `$VAR` resolution is treated as missing.

## Build, test, run

```sh
mix deps.get
mix test                         # always offline; credentialed tiers self-skip
mix format --check-formatted
mix escript.build                # produces ./symphony2
./run.sh [path/to/WORKFLOW.md] [--port N]
```
