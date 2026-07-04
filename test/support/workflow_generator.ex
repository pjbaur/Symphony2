defmodule Symphony.Test.WorkflowGenerator do
  @moduledoc """
  Renders a structurally-valid temp `WORKFLOW.md` for e2e runs: test-team
  project, deterministic mock Codex, fast polling, a no-op after_create hook
  (no network clone). Output round-trips through `Symphony.Config.load/1`.
  """

  @type opts :: %{
          required(:project_slug) => String.t(),
          required(:active_states) => [String.t()],
          required(:terminal_states) => [String.t()],
          required(:handoff_states) => [String.t()],
          required(:workspace_root) => String.t(),
          required(:codex_command) => String.t(),
          optional(:poll_interval_ms) => pos_integer(),
          optional(:max_concurrent_agents) => pos_integer(),
          optional(:tracker_endpoint) => String.t(),
          optional(:tracker_api_key) => String.t()
        }

  @spec render(opts()) :: String.t()
  def render(opts) do
    poll = Map.get(opts, :poll_interval_ms, 1000)
    concurrency = Map.get(opts, :max_concurrent_agents, 1)
    endpoint = Map.get(opts, :tracker_endpoint, "https://api.linear.app/graphql")
    api_key = Map.get(opts, :tracker_api_key, "$LINEAR_API_KEY")

    """
    ---
    tracker:
      kind: linear
      endpoint: #{endpoint}
      api_key: #{api_key}
      project_slug: "#{Map.fetch!(opts, :project_slug)}"
      active_states:
    #{indent_list(Map.fetch!(opts, :active_states))}
      terminal_states:
    #{indent_list(Map.fetch!(opts, :terminal_states))}
      handoff_states:
    #{indent_list(Map.fetch!(opts, :handoff_states))}

    polling:
      interval_ms: #{poll}

    workspace:
      root: #{Map.fetch!(opts, :workspace_root)}

    hooks:
      after_create: "echo symphony-test-workspace-ready"
      timeout_ms: 60000

    agent:
      max_concurrent_agents: #{concurrency}
      max_turns: 5
      max_retry_backoff_ms: 1000

    codex:
      command: #{Map.fetch!(opts, :codex_command)}
      approval_policy: never
      turn_timeout_ms: 60000
      stall_timeout_ms: 60000
    ---

    Drive issue `{{ issue.identifier }}` to handoff. Test prompt body.
    """
  end

  defp indent_list(items) do
    Enum.map_join(items, "\n", fn item -> "      - #{item}" end)
  end
end
