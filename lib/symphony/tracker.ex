defmodule Symphony.Tracker do
  @moduledoc """
  Issue tracker adapter contract (SPEC §11.1) with a kind-driven module registry.

  Three required read operations; all writes are performed by the coding agent,
  not the orchestrator (§11.5). The concrete adapter is selected at runtime from
  `adapters/0` via `tracker.kind` (`impl/1`). Tests keep the `:tracker_impl` env
  override, which takes precedence over the registry so Mox doubles slot in
  without touching the kind lookup (SPEC §18.2 pluggable-tracker seam).

  The registry maps a kind string (the `tracker.kind` front-matter value) to the
  adapter module that implements the three callbacks below. To add a second
  tracker, implement this behaviour and register it in `@adapters` — no changes
  to the dispatch core. The `linear_graphql` Codex client-side tool is
  Linear-only and intentionally NOT part of this seam (§18.2).

  Adapter authors: implement the three callbacks, normalize remote payloads into
  `Symphony.Issue` structs, and return `{:ok, [_]} | {:error, {atom, binary}}`.
  See `Symphony.Tracker.Linear` for the Linear-specific normalization assumptions
  (string state names, cursor pagination, blocker relations, assignee/team alias
  sets) and `Symphony.Tracker.Null` for a minimal no-op scaffold.
  """

  alias Symphony.{Config, Issue}

  @type result :: {:ok, [Issue.t()]} | {:error, {atom(), String.t()}}

  @doc "Return issues in the configured active states for the configured project."
  @callback fetch_candidate_issues(Config.t()) :: result

  @doc "Return issues whose state name is in `states` (startup terminal cleanup)."
  @callback fetch_issues_by_states(Config.t(), [String.t()]) :: result

  @doc "Return minimal normalized issues for the given tracker IDs (reconciliation)."
  @callback fetch_issue_states_by_ids(Config.t(), [String.t()]) :: result

  # Module attribute: kind string => adapter module. Single source of truth.
  @adapters %{"linear" => Symphony.Tracker.Linear, "null" => Symphony.Tracker.Null}

  @doc "Registered tracker kinds => adapter modules."
  @spec adapters() :: %{String.t() => module()}
  def adapters, do: @adapters

  # The default kind is "linear" — keep this single indirection so the default
  # adapter only ever names a module once (here, via the registry key).
  @default_kind "linear"

  @doc "Default adapter module (Linear) used when kind is unknown."
  @spec default_adapter() :: module()
  def default_adapter, do: Map.fetch!(@adapters, @default_kind)

  @doc """
  Resolve the tracker implementation for a config (by `tracker_kind`) or a kind
  string. Precedence: `:tracker_impl` env override (tests/Mox) wins; otherwise
  the registry; otherwise the default adapter (Linear). NEVER raises — an
  unregistered kind falls back to the default adapter so a bad live reload cannot
  crash the orchestrator poll loop. `validate_dispatch/1` is the real gate
  before dispatch.
  """
  @spec impl(Config.t()) :: module()
  def impl(%Config{tracker_kind: kind}), do: impl(kind)

  @spec impl(String.t() | nil) :: module()
  def impl(kind) when is_binary(kind) do
    case Application.get_env(:symphony2, :tracker_impl) do
      nil -> Map.get(@adapters, kind, default_adapter())
      module -> module
    end
  end

  def impl(nil), do: impl("")

  # Convenience pass-throughs so callers don't repeat `impl/1`.
  def fetch_candidate_issues(config), do: impl(config).fetch_candidate_issues(config)

  def fetch_issues_by_states(config, states),
    do: impl(config).fetch_issues_by_states(config, states)

  def fetch_issue_states_by_ids(config, ids),
    do: impl(config).fetch_issue_states_by_ids(config, ids)
end
