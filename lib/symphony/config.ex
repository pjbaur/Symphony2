defmodule Symphony.Config do
  @moduledoc """
  Typed, fully-resolved view of a parsed `WORKFLOW.md` (SPEC §5.3, §6).

  `build/2` turns the loader output into an effective `%Symphony.Config{}` with
  all defaults applied, `$VAR` indirection resolved, and paths normalized to
  absolute. The struct is the single value passed around the runtime; live
  reload simply swaps one struct for another (see `Symphony.Config.Store`).

  Resolution rules honored here:

    * Environment variables are NOT global overrides — they apply only where a
      value literally contains `$VAR_NAME` (§6.1).
    * `$VAR` resolving to empty string is treated as missing (§5.3.1).
    * Relative `workspace.root` resolves against the directory of `WORKFLOW.md`
      and is normalized to an absolute path (§5.3.3, §6.1).
  """

  alias Symphony.Workflow.Loader

  @enforce_keys [:workflow_path, :workflow_dir]
  defstruct [
    :workflow_path,
    :workflow_dir,
    :prompt_template,
    # tracker
    tracker_kind: nil,
    tracker_endpoint: nil,
    tracker_api_key: nil,
    tracker_project_slug: nil,
    required_labels: [],
    active_states: ["Todo", "In Progress"],
    terminal_states: ["Closed", "Cancelled", "Canceled", "Duplicate", "Done"],
    tracker_assignee: nil,
    tracker_team: nil,
    handoff_states: [],
    # polling
    poll_interval_ms: 30_000,
    # workspace
    workspace_root: nil,
    cleanup_terminal: true,
    cleanup_grace_period_ms: 0,
    # hooks
    hook_after_create: nil,
    hook_before_run: nil,
    hook_after_run: nil,
    hook_before_remove: nil,
    hook_timeout_ms: 60_000,
    # agent
    max_concurrent_agents: 10,
    max_turns: 20,
    max_retry_backoff_ms: 300_000,
    max_continuation_sessions: 10,
    max_failure_retries: -1,
    max_concurrent_agents_by_state: %{},
    # codex
    codex_command: "codex app-server",
    codex_approval_policy: nil,
    codex_thread_sandbox: nil,
    codex_turn_sandbox_policy: nil,
    codex_turn_timeout_ms: 3_600_000,
    codex_read_timeout_ms: 5_000,
    codex_stall_timeout_ms: 300_000,
    # linear_graphql client-side tool extension (§10.5 / §15.6)
    codex_linear_graphql_enabled: false,
    codex_linear_graphql_scope_project: true,
    # opt-in scheduler-state persistence extension
    persistence_enabled: false,
    persistence_path: nil,
    # observability (§13): min emitted log level + output format
    observability_log_level: :info,
    observability_format: :logfmt,
    # http server extension (§13.7)
    server_port: nil,
    # stamped by Config.Store on load/reload; 0 means unstamped (§6.2)
    config_version: 0,
    # raw front matter retained for forward-compat / extensions
    raw: %{}
  ]

  @type t :: %__MODULE__{}

  @doc """
  Build an effective config from loader output and the originating workflow path.

  Validation errors (invalid `hooks.timeout_ms`, `agent.max_turns`, …) are
  returned as `{:error, {class, message}}`; dispatch-preflight checks live in
  `validate_dispatch/1` instead so reconciliation can keep running even when a
  workflow is temporarily un-dispatchable.
  """
  @spec build(Loader.workflow(), Path.t()) :: {:ok, t} | {:error, {atom(), String.t()}}
  def build(%{config: cfg, prompt_template: tmpl}, workflow_path) do
    dir = workflow_path |> Path.expand() |> Path.dirname()

    with {:ok, timeout_ms} <- pos_int(cfg, ~w(hooks timeout_ms), 60_000, :invalid_hook_timeout),
         {:ok, max_turns} <- pos_int(cfg, ~w(agent max_turns), 20, :invalid_max_turns),
         {:ok, backoff} <-
           pos_int(cfg, ~w(agent max_retry_backoff_ms), 300_000, :invalid_max_retry_backoff),
         {:ok, max_cont} <-
           pos_int(
             cfg,
             ~w(agent max_continuation_sessions),
             10,
             :invalid_max_continuation_sessions
           ),
         {:ok, max_fail} <-
           int_at_least(
             cfg,
             ~w(agent max_failure_retries),
             -1,
             -1,
             :invalid_max_failure_retries
           ),
         {:ok, assignee} <-
           optional_string(cfg, ~w(tracker assignee), :invalid_tracker_assignee),
         {:ok, team} <-
           optional_string(cfg, ~w(tracker team), :invalid_tracker_team),
         {:ok, handoff_states} <-
           string_list(cfg, ~w(tracker handoff_states), [], :invalid_handoff_states),
         {:ok, cleanup_terminal} <-
           boolean(cfg, ~w(workspace cleanup_terminal), true, :invalid_cleanup_terminal),
         {:ok, graphql_enabled} <-
           boolean(cfg, ~w(codex linear_graphql enabled), false, :invalid_linear_graphql_enabled),
         {:ok, graphql_scope_project} <-
           boolean(
             cfg,
             ~w(codex linear_graphql scope_project),
             true,
             :invalid_linear_graphql_scope_project
           ),
         {:ok, persistence_enabled} <-
           boolean(cfg, ~w(persistence enabled), false, :invalid_persistence_enabled),
         {:ok, persistence_path_raw} <-
           optional_string(cfg, ~w(persistence path), :invalid_persistence_path),
         {:ok, obs_log_level} <-
           atom_option(
             cfg,
             ~w(observability log_level),
             :info,
             log_levels(),
             :invalid_observability_log_level
           ),
         {:ok, obs_format} <-
           atom_option(
             cfg,
             ~w(observability format),
             :logfmt,
             %{"logfmt" => :logfmt, "json" => :json},
             :invalid_observability_format
           ),
         {:ok, grace} <-
           int_at_least(
             cfg,
             ~w(workspace cleanup_grace_period_ms),
             0,
             0,
             :invalid_cleanup_grace_period
           ) do
      workspace_root = resolve_workspace_root(get(cfg, ~w(workspace root)), dir)

      with {:ok, persistence_path} <-
             resolve_persistence_path(persistence_path_raw, workspace_root) do
        config = %__MODULE__{
          workflow_path: Path.expand(workflow_path),
          workflow_dir: dir,
          prompt_template: tmpl,
          tracker_kind: get(cfg, ~w(tracker kind)) |> normalize_string(),
          tracker_endpoint: get(cfg, ~w(tracker endpoint), default_endpoint(cfg)),
          tracker_api_key: get(cfg, ~w(tracker api_key)) |> resolve_secret(),
          tracker_project_slug: get(cfg, ~w(tracker project_slug)) |> normalize_string(),
          required_labels: string_list(get(cfg, ~w(tracker required_labels), [])),
          active_states:
            string_list(get(cfg, ~w(tracker active_states), ["Todo", "In Progress"])),
          terminal_states:
            string_list(
              get(cfg, ~w(tracker terminal_states), [
                "Closed",
                "Cancelled",
                "Canceled",
                "Duplicate",
                "Done"
              ])
            ),
          tracker_assignee: assignee,
          tracker_team: team,
          handoff_states: handoff_states,
          poll_interval_ms: int(get(cfg, ~w(polling interval_ms)), 30_000),
          workspace_root: workspace_root,
          cleanup_terminal: cleanup_terminal,
          cleanup_grace_period_ms: grace,
          hook_after_create: get(cfg, ~w(hooks after_create)),
          hook_before_run: get(cfg, ~w(hooks before_run)),
          hook_after_run: get(cfg, ~w(hooks after_run)),
          hook_before_remove: get(cfg, ~w(hooks before_remove)),
          hook_timeout_ms: timeout_ms,
          max_concurrent_agents: int(get(cfg, ~w(agent max_concurrent_agents)), 10),
          max_turns: max_turns,
          max_retry_backoff_ms: backoff,
          max_continuation_sessions: max_cont,
          max_failure_retries: max_fail,
          max_concurrent_agents_by_state:
            normalize_state_map(get(cfg, ~w(agent max_concurrent_agents_by_state), %{})),
          codex_command: get(cfg, ~w(codex command), "codex app-server"),
          codex_approval_policy: get(cfg, ~w(codex approval_policy)),
          codex_thread_sandbox: get(cfg, ~w(codex thread_sandbox)),
          codex_turn_sandbox_policy: get(cfg, ~w(codex turn_sandbox_policy)),
          codex_turn_timeout_ms: int(get(cfg, ~w(codex turn_timeout_ms)), 3_600_000),
          codex_read_timeout_ms: int(get(cfg, ~w(codex read_timeout_ms)), 5_000),
          codex_stall_timeout_ms: int(get(cfg, ~w(codex stall_timeout_ms)), 300_000),
          codex_linear_graphql_enabled: graphql_enabled,
          codex_linear_graphql_scope_project: graphql_scope_project,
          persistence_enabled: persistence_enabled,
          persistence_path: persistence_path,
          observability_log_level: obs_log_level,
          observability_format: obs_format,
          server_port: server_port(get(cfg, ~w(server port))),
          raw: cfg
        }

        {:ok, config}
      end
    end
  end

  @doc """
  Load + build directly from a workflow file path.
  """
  @spec load(Path.t()) :: {:ok, t} | {:error, {atom(), String.t()}}
  def load(path) do
    with {:ok, workflow} <- Loader.load(path), do: build(workflow, path)
  end

  @doc """
  Dispatch preflight validation (SPEC §6.3). Run before each dispatch cycle.

  Reconciliation should keep running even when this fails, so it is kept
  separate from structural validation in `build/2`.
  """
  @spec validate_dispatch(t) :: :ok | {:error, {atom(), String.t()}}
  def validate_dispatch(%__MODULE__{} = c) do
    cond do
      c.tracker_kind in [nil, ""] ->
        {:error, {:unsupported_tracker_kind, "tracker.kind is required"}}

      c.tracker_kind not in Map.keys(Symphony.Tracker.adapters()) ->
        {:error, {:unsupported_tracker_kind, "unsupported tracker.kind: #{c.tracker_kind}"}}

      # Credentials are required for every registered kind, including the no-op
      # `null` stub. Keeping one uniform gate avoids per-adapter credential rules
      # (a real tracker always needs them; the stub just ignores what it's given).
      blank?(c.tracker_api_key) ->
        {:error, {:missing_tracker_api_key, "tracker.api_key is missing or empty"}}

      blank?(c.tracker_project_slug) ->
        {:error, {:missing_tracker_project_slug, "tracker.project_slug is required"}}

      blank?(c.codex_command) ->
        {:error, {:missing_codex_command, "codex.command is required"}}

      true ->
        :ok
    end
  end

  @doc "Effective per-state concurrency cap, falling back to the global limit."
  @spec state_concurrency_limit(t, String.t()) :: pos_integer()
  def state_concurrency_limit(%__MODULE__{} = c, state) do
    Map.get(c.max_concurrent_agents_by_state, String.downcase(state), c.max_concurrent_agents)
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp default_endpoint(cfg) do
    case get(cfg, ~w(tracker kind)) |> normalize_string() do
      "linear" -> "https://api.linear.app/graphql"
      _ -> nil
    end
  end

  # Fetch a nested value from a string-keyed map; nil when absent.
  defp get(map, keys, default \\ nil) do
    case do_get(map, keys) do
      nil -> default
      value -> value
    end
  end

  defp do_get(map, []) when is_map(map), do: map
  defp do_get(map, [k | rest]) when is_map(map), do: do_get(Map.get(map, k), rest)
  defp do_get(value, []), do: value
  defp do_get(_value, _keys), do: nil

  defp normalize_string(nil), do: nil
  defp normalize_string(v) when is_binary(v), do: String.trim(v)
  defp normalize_string(v), do: to_string(v)

  defp string_list(list) when is_list(list), do: Enum.map(list, &to_string/1)
  defp string_list(_), do: []

  defp optional_string(cfg, keys, error_class) do
    case get(cfg, keys) do
      nil ->
        {:ok, nil}

      v when is_binary(v) ->
        {:ok, v |> normalize_string() |> blank_to_nil()}

      v ->
        {:error, {error_class, "#{Enum.join(keys, ".")} must be a string, got: #{inspect(v)}"}}
    end
  end

  defp string_list(cfg, keys, default, error_class) do
    case get(cfg, keys) do
      nil ->
        {:ok, default}

      list when is_list(list) ->
        if Enum.all?(list, &is_binary/1) do
          {:ok, list}
        else
          {:error,
           {error_class,
            "#{Enum.join(keys, ".")} must be a list of strings, got: #{inspect(list)}"}}
        end

      v ->
        {:error,
         {error_class, "#{Enum.join(keys, ".")} must be a list of strings, got: #{inspect(v)}"}}
    end
  end

  defp int(v, _default) when is_integer(v), do: v
  defp int(v, default) when is_binary(v), do: parse_int(v, default)
  defp int(_v, default), do: default

  defp parse_int(v, default) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> default
    end
  end

  # Validates a positive-integer config value, defaulting when absent (§5.3.4/5.3.5).
  defp pos_int(cfg, keys, default, error_class) do
    case get(cfg, keys) do
      nil ->
        {:ok, default}

      v when is_integer(v) and v > 0 ->
        {:ok, v}

      v ->
        {:error,
         {error_class, "#{Enum.join(keys, ".")} must be a positive integer, got: #{inspect(v)}"}}
    end
  end

  # Validates an integer >= min, defaulting when absent.
  defp int_at_least(cfg, keys, min, default, error_class) do
    case get(cfg, keys) do
      nil ->
        {:ok, default}

      v when is_integer(v) and v >= min ->
        {:ok, v}

      v ->
        {:error,
         {error_class, "#{Enum.join(keys, ".")} must be an integer >= #{min}, got: #{inspect(v)}"}}
    end
  end

  # Boolean config value; absent defaults, wrong types fail structural validation.
  defp boolean(cfg, keys, default, error_class) do
    case get(cfg, keys) do
      nil ->
        {:ok, default}

      v when is_boolean(v) ->
        {:ok, v}

      v ->
        {:error, {error_class, "#{Enum.join(keys, ".")} must be a boolean, got: #{inspect(v)}"}}
    end
  end

  # Allowed log levels (front-matter string => Logger level atom).
  defp log_levels do
    %{
      "debug" => :debug,
      "info" => :info,
      "notice" => :notice,
      "warning" => :warning,
      "error" => :error,
      "critical" => :critical,
      "alert" => :alert,
      "emergency" => :emergency
    }
  end

  # Atom-valued config option chosen from an allowed `%{"string" => atom}` map.
  # Absent => default; the incoming string is trimmed + downcased before lookup;
  # anything not in the map (or non-string) fails structural validation.
  defp atom_option(cfg, keys, default, allowed, error_class) do
    case get(cfg, keys) do
      nil ->
        {:ok, default}

      v when is_binary(v) ->
        case Map.get(allowed, String.downcase(String.trim(v))) do
          nil ->
            {:error,
             {error_class,
              "#{Enum.join(keys, ".")} must be one of #{inspect(Map.keys(allowed))}, got: #{inspect(v)}"}}

          atom ->
            {:ok, atom}
        end

      v ->
        {:error, {error_class, "#{Enum.join(keys, ".")} must be a string, got: #{inspect(v)}"}}
    end
  end

  # Per-state concurrency map (§5.3.5): normalize keys to lowercase, keep only
  # positive-integer values, drop everything invalid.
  defp normalize_state_map(map) when is_map(map) do
    for {k, v} <- map, is_integer(v), v > 0, into: %{} do
      {String.downcase(to_string(k)), v}
    end
  end

  defp normalize_state_map(_), do: %{}

  # api_key: literal token or `$VAR`; empty env resolution => missing (nil).
  defp resolve_secret(nil), do: nil

  defp resolve_secret(value) when is_binary(value) do
    case Regex.run(~r/^\$([A-Za-z_][A-Za-z0-9_]*)$/, String.trim(value)) do
      [_, name] -> blank_to_nil(System.get_env(name))
      _ -> blank_to_nil(value)
    end
  end

  defp resolve_secret(value), do: to_string(value)

  defp resolve_workspace_root(nil, _dir),
    do: Path.join(System.tmp_dir!(), "symphony_workspaces")

  defp resolve_workspace_root(value, dir) when is_binary(value) do
    value
    |> expand_env()
    |> expand_home()
    |> absolutize(dir)
  end

  # Persistent scheduler state is scoped to workspace.root. Relative explicit
  # paths resolve under the root; absolute/home/env-expanded paths must still stay
  # under it.
  defp resolve_persistence_path(nil, workspace_root),
    do: {:ok, Path.join(workspace_root, ".symphony-state.json")}

  defp resolve_persistence_path(value, workspace_root) when is_binary(value) do
    path =
      value
      |> expand_env()
      |> expand_home()
      |> absolutize(workspace_root)

    if path_inside?(path, workspace_root) do
      {:ok, path}
    else
      {:error, {:invalid_persistence_path, "persistence.path must stay under workspace.root"}}
    end
  end

  # Expand `$VAR` / `${VAR}` occurrences inside a path string.
  defp expand_env(path) do
    Regex.replace(~r/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?/, path, fn _, name ->
      System.get_env(name) || ""
    end)
  end

  defp expand_home("~" <> rest), do: Path.join(System.user_home!(), trim_leading_sep(rest))
  defp expand_home(path), do: path

  defp trim_leading_sep("/" <> rest), do: rest
  defp trim_leading_sep(rest), do: rest

  defp absolutize(path, dir) do
    if Path.type(path) == :absolute, do: Path.expand(path), else: Path.expand(path, dir)
  end

  defp path_inside?(path, root) do
    root_parts = root |> Path.expand() |> Path.split()
    path_parts = path |> Path.expand() |> Path.split()

    Enum.take(path_parts, length(root_parts)) == root_parts
  end

  defp server_port(nil), do: nil
  defp server_port(v) when is_integer(v), do: v
  defp server_port(v) when is_binary(v), do: parse_int(v, nil)
  defp server_port(_), do: nil

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)

  defp blank?(nil), do: true
  defp blank?(v) when is_binary(v), do: String.trim(v) == ""
  defp blank?(_), do: false
end
