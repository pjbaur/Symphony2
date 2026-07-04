# MySymphony — Critical Retrospective

Date: 2026-07-02
Scope: whole project — spec, implementation, process, git history, docs, deploy.
Question answered: **what should we have done differently?**

This is a critique, so it leads with the problems. A short "what went right"
section at the end keeps it honest: the project shipped, conformance is met,
and the test story is genuinely good. The findings below are about cost, risk,
and process — not about whether it works.

---

## 1. The initial implementation landed as one unreviewable big-bang commit

Commit `1e997be` (2026-06-12) added the entire service in one commit: **306
files, ~105,000 insertions** — spec, all of `lib/`, the full test suite, and
40+ vendored schema files, one week after the empty initial commit.

Consequences that actually materialized:

- No incremental history for the core. `git log` on any core module starts at
  the big bang; bisecting core behavior to a reasoned change is impossible.
- Review debt was paid later with interest: the phase code review
  (`docs/code-review-phases-4-5-6.md`) and the June review pass (WORK-REMAINING
  §6) found real defects (stale completion predicate, unvalidated persisted
  `run_context`, `persistence.path` escaping `workspace.root`) that a
  slice-by-slice review would likely have caught at write time.

The later work proves the team knew better: everything after mid-June arrived
as small, focused PRs (#1–#8) with conventional commits. **Do differently:**
build the core the same way — vertical slices (config → tracker read → one
dispatch → one agent turn), each reviewed and merged.

## 2. The spec was reviewed *after* it was implemented

Sequence per git history: write 2,499-line SPEC.md → implement everything →
run a spec review (`docs/SPEC-REVIEW.md`) → discover the spec had normative
holes → retrofit both spec and implementation on a long-lived
`spec/review-fixes` branch over ~two weeks.

The holes were not cosmetic. The review found, among others:

- **No completion predicate** — normal worker exit always queued a continuation
  retry, with no handoff/max-continuation semantics. This is the core loop.
- **No retry cap / dead-letter policy** — infinite retry by omission.
- **Workspace partial-create unsafe** — any existing directory was reusable, so
  a crash mid-`after_create` left a poisoned workspace. (This one was also
  found the hard way in the OPE-6 live run before the `.symphony-ready` marker
  existed.)
- **Dynamic reload underspecified** — no config-versioning rules for in-flight
  workers.

**Do differently:** review the spec (or, better, implement one end-to-end
vertical slice against it) *before* committing to a full implementation. A
single dispatch→handoff slice would have surfaced the completion-predicate gap
on day one, because the loop literally cannot terminate without it.

## 3. The orchestrator is a god-GenServer doing blocking I/O in its message loop

`lib/symphony/orchestrator.ex` is 1,137 lines — 24% of `lib/` — and owns
polling, eligibility, dispatch, reconciliation, retry/backoff, dead-lettering,
persistence (debounce timers, dirty flags, restore validation), Codex event
aggregation, token/rate-limit totals, and snapshot building.

The sharper structural problem: `run_tick` executes inside `handle_call` /
`handle_info` and performs **synchronous tracker HTTP calls inline**
(`Tracker.fetch_candidate_issues` and `fetch_issue_states_by_ids` at
`orchestrator.ex:138`, `:400`, `:919`). While Linear is slow or timing out:

- `snapshot/1` calls queue behind the tick, so the HTTP status surface — the
  thing you check when the service seems stuck — is itself stuck.
- Worker exit messages and Codex event messages queue behind network latency.
- `tick/1` needs a 30-second call timeout as a symptom of this design.

The single-authority-state rule (§7) is right, but single authority over
*state* does not require single-threaded *I/O*. **Do differently:** run the
fetch phase in a `Task` and apply results as a message; move persistence into
its own small process; consider per-issue lifecycle processes
(DynamicSupervisor + `gen_statem`) — the more idiomatic OTP shape for
"N independent issue lifecycles". Also split the module: reconciliation,
retry policy, and persistence are separable pure-ish modules today in all but
file location.

## 4. No CI, ever

There is no `.github/workflows/` (or any CI config). Every verification in the
project's history is a human running `mix test` locally and hand-transcribing
the counts into WORK-REMAINING.md ("269 passed, 5 skipped (2026-06-27)").

This is the cheapest possible fix with the highest payoff: the suite is fast,
fully offline by default (the credentialed tiers self-skip), and there's even
an offline e2e mode (`SYMPHONY_TEST_TRACKER_MODE=mock`) that was *built* but is
not *enforced* anywhere. A ~20-line workflow running `mix test`,
`mix format --check-formatted`, and `mix escript.build` would have:

- guarded all eight merged PRs (they were merged on trust),
- made the hand-recorded verification snapshots unnecessary,
- caught the formatting/build breakage classes that several `style:`/`fix:`
  commits repaired after the fact.

**Do differently:** add CI in week one. This remains the single most
valuable outstanding change.

## 5. Trust posture defaults are inverted

The starter `WORKFLOW.md` ships the maximally trusting configuration:
`approval_policy: never`, `workspace-write` sandbox **with network access**,
and an `after_create` that clones over SSH using the operator's ambient key.
README §Codex-sandbox says "tighten this if you are not in a fully trusted
environment" — i.e., the default is open and hardening is homework.

For a service whose whole job is running an autonomous agent unattended, the
default should be the safe posture with a documented loosening path, not the
reverse. The same instinct shows up correctly elsewhere — `linear_graphql` is
off by default, its project-scope mutation deny is on by default, persistence
is opt-in — so the starter workflow is the inconsistency, not the rule.
(The container deploy partially redeems this: HTTPS+token, non-root, no
published port.)

**Do differently:** ship the starter workflow with the restrictive sandbox and
a commented "high-trust" block, and use a deploy key / scoped token rather
than personal SSH in the example hook.

## 6. Work tracking never dogfooded the product

MySymphony is a Linear automation service, and its own work was tracked in a
308-line append-only `WORK-REMAINING.md`, hand-annotated across six dated
passes, plus a folded-in `NEXT-STEPS-*.md`. Roughly half the commit history is
docs-maintenance commits keeping this file, README, CLAUDE.md, and SPEC.md
mutually consistent.

Tracking the work as Linear issues in the already-configured project would
have (a) removed that synchronization tax, and (b) continuously exercised the
product against real usage — the live-smoke throwaway issues (OPE-6, OPE-9)
would have been real tickets for free.

Related hygiene: `docs/` contains session artifacts named after their
generation prompts — `create-a-detailed-thorough-polished-cray.md`,
`create-a-detailed-plan-velvet-token.md`,
`create-a-thorough-detailed-compiled-phoenix.md` (the latter is the actual
containerization plan and is cross-referenced under that name from
WORK-REMAINING). These names carry zero information. **Do differently:** name
plan docs for their content (`plan-containerization.md`) at creation time; the
`docs/plans/ext-*.md` files show the good pattern already in use.

## 7. Smaller items

- **CLAUDE.md points at the wrong spec path.** Its Key Files table lists
  `SPEC.md` at repo root; the file lives at `docs/SPEC.md`. CLAUDE.md is the
  agent-facing entry point, so this is the worst place for path drift.
- **Vendored Codex schemas are unpinned.** `schema/` holds 40+ generated files
  (v1 and v2 mixed at the top level) with no record of which `codex` binary
  version generated them, while `codex.command` runs whatever is on `PATH`.
  Schema/binary drift would be silent. Record the generator version in
  `schema/` and log (or assert) the app-server's reported version at session
  start.
- **The live smoke is a manual runbook.** Justified in part (§11.5: Symphony
  never writes the tracker, so an operator must stage the issue), but steps
  5–6 are human observation. A script that stages a throwaway issue via the
  Linear API, runs the escript, and asserts the post-conditions would cut the
  re-validation cost that WORK-REMAINING itself says must be paid "after any
  later scheduler/orchestrator change".
- **Spec weight vs. project size.** 2,499 spec lines for 4,710 lib lines, and
  a visible ongoing tax keeping four documents consistent. As a deliberate
  spec-first methodology experiment this is defensible — but the experiment's
  own result (finding #2) is that the spec's correctness came from
  implementation contact, not from specification effort. A leaner spec plus an
  earlier vertical slice would have bought the same conformance for less.

---

## What went right (kept short, but real)

- **The test architecture is the standout.** A mock Codex app-server, a mock
  Linear server, and a fully offline e2e mode that runs the *real escript*
  end-to-end with zero credentials — plus unit tests for the harness itself.
  Most projects of this size never get a credential-free e2e path.
- **Safety invariants were treated as invariants** — cwd pinning, workspace
  root containment, name sanitization, the `.symphony-ready` marker — and are
  enforced in code and covered by tests, not just documented.
- **Secrets handling is consistently careful**: chmod-600 env file, empty
  resolution treated as missing, redaction that is format-agnostic and never
  raises, no tokens in logs or audit entries.
- **Scope discipline at the end**: the WONTFIX/DEFER dispositions for
  orchestrator write-APIs and the SSH worker are correct calls with the
  reasoning written down — the write-API refusal in particular protects the
  project's best architectural decision ("Symphony reads; agent writes").
- **The post-big-bang process was healthy**: small PRs, conventional commits,
  review findings tracked to resolution with code locations and test refs.

## Priority of the "do differently" items if starting again

1. CI from week one (#4) — cheapest, highest payoff, still not done.
2. Vertical slice before full build; spec review before implementation (#2, #1).
3. Async I/O out of the orchestrator loop; split the module (#3).
4. Safe-by-default starter workflow (#5).
5. Dogfood Linear for work tracking; name docs for content (#6).
6. Pin/record Codex schema version; fix CLAUDE.md spec path (#7).
