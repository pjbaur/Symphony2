defmodule Symphony.E2ECase do
  @moduledoc """
  ExUnit template for out-of-process e2e tests against a real Linear test team.

  `setup_all`: builds a `LinearFixtures` session (resolving workflow states),
  sweeps leftover test issues, and guards that `./symphony` is built.

  `setup`: writes a temp `WORKFLOW.md`, spawns `./symphony2 --port N`, waits for
  `GET /api/v1/state` to return 200, and registers an `on_exit` teardown.

  Skip gate mirrors `linear_live_test.exs`: when the required env is absent the
  whole module is tagged `:skip`, so `mix test` skips it by default and it only
  runs when the operator sources the test env + passes `--include integration`.
  """

  use ExUnit.CaseTemplate
  import ExUnit.Assertions

  alias Symphony.Test.{LinearFixtures, MockLinearServer, WorkflowGenerator}

  using do
    quote do
      use ExUnit.Case, async: false
      import Symphony.E2ECase
      alias Symphony.Test.LinearFixtures

      # All e2e tests share these tags and the compile-time skip gate, mirroring
      # linear_live_test.exs. The gate checks EVERY required env var (not just
      # the key): if any is unset, the module is tagged :skip naming the missing
      # vars, so setup_all (which does System.fetch_env! on all of them) never
      # runs and `mix test` skips cleanly instead of crashing on setup_all.
      @moduletag :integration
      @moduletag :e2e

      @e2e_required_env ~w(LINEAR_API_KEY SYMPHONY_TEST_TEAM_ID
                           SYMPHONY_TEST_PROJECT_SLUG SYMPHONY_TEST_ACTIVE_STATES
                           SYMPHONY_TEST_HANDOFF_STATES SYMPHONY_TEST_TERMINAL_STATES)

      # SYMPHONY_TEST_TRACKER_MODE=mock runs offline against MockLinearServer and
      # needs none of these vars — the predicate short-circuits to require
      # nothing. Default "live" requires all six. (Structurally identical to the
      # original single Enum.filter; a module attribute can't appear inside an
      # if/case condition assigned to another attribute.)
      @e2e_missing_env Enum.filter(@e2e_required_env, fn v ->
                         System.get_env("SYMPHONY_TEST_TRACKER_MODE", "live") != "mock" and
                           System.get_env(v) in ["", nil]
                       end)

      if @e2e_missing_env != [] do
        @moduletag skip: "e2e env unset: #{Enum.join(@e2e_missing_env, ", ")}"
      end
    end
  end

  # Runs only when the compile-time skip gate above did NOT skip the module, so
  # all required env is guaranteed present here.
  setup_all do
    # Mock mode: start an in-process fake Linear HTTP server BEFORE building the
    # session, so resolve_team_key / fetch_workflow_states / sweep all hit it.
    # Live mode: mock_server is nil and the session targets real Linear.
    mock_server = if mock_mode?(), do: MockLinearServer.start([]), else: nil

    on_exit(fn ->
      if mock_server, do: MockLinearServer.stop(mock_server)
    end)

    session = build_session!(mock_server)
    {:ok, _count} = LinearFixtures.sweep(session, LinearFixtures.marker())
    ensure_escript_built!()
    {:ok, %{session: session, mock_server: mock_server}}
  end

  # Per-test: temp WORKFLOW.md → spawn escript on a free port → wait for
  # readiness. A registry Agent holds created issue ids for on_exit teardown.
  setup %{session: session, mock_server: mock_server} do
    workspace_root =
      Path.join(System.tmp_dir!(), "symphony-e2e-#{:erlang.unique_integer([:positive])}")

    File.mkdir_p!(workspace_root)
    workflow_path = Path.join(workspace_root, "WORKFLOW.md")
    log_path = Path.join(workspace_root, "symphony.log")

    workflow =
      %{
        project_slug: project_slug(),
        active_states: active_states(),
        terminal_states: terminal_states(),
        handoff_states: handoff_states(),
        workspace_root: workspace_root,
        # "hang" keeps the mock Codex turn in flight so the worker stays running
        # until a state transition reconciles it — lets the handoff/terminal/
        # reconcile scenarios observe the live worker being acted on.
        codex_command: mock_codex_command("hang"),
        # Mock mode polls fast (no quota to burn); live mode throttles to spare Linear.
        poll_interval_ms: if(mock_mode?(), do: 200, else: 5000),
        max_concurrent_agents: 1
      }
      |> then(fn opts ->
        if mock_server do
          Map.merge(opts, %{
            tracker_endpoint: MockLinearServer.base_url(mock_server),
            tracker_api_key: "mock-key"
          })
        else
          opts
        end
      end)
      |> WorkflowGenerator.render()

    File.write!(workflow_path, workflow)
    {:ok, config} = Symphony.Config.load(workflow_path)
    {:ok, port, port_num, os_pid} = start_escript(workflow_path, log_path)
    base_url = wait_ready!(port_num, log_path)

    # Mutable store of created issue ids; on_exit drains it for teardown.
    # Unlinked on purpose: setup runs in the test process, but on_exit runs in a
    # separate ExUnit process AFTER this one has exited — a linked Agent would
    # be dead by then.
    {:ok, registry} = Agent.start(fn -> [] end)

    ExUnit.Callbacks.on_exit(fn ->
      stop_escript(port, os_pid)

      # Kill the mock Codex grandchild Symphony spawned (bash -lc "elixir
      # mock_app_server.exs …"). SIGKILL of the escript above leaves it orphaned;
      # it would otherwise self-exit only after its 60s "hang" turn. Scoped by the
      # mock script path so it never matches anything else. Safe because e2e is
      # async:false — exactly one scenario's mock is alive at teardown time.
      # Ignored exit code: pkill returns non-zero if nothing matched (a clean
      # teardown where the mock already exited).
      _ = System.cmd("pkill", ["-KILL", "-f", "mock_app_server.exs"], stderr_to_stdout: true)

      ids = Agent.get(registry, & &1)
      Enum.each(ids, &LinearFixtures.delete_issue(session, &1))
      Agent.stop(registry)

      File.rm_rf(workspace_root)
    end)

    {:ok,
     %{
       session: session,
       config: config,
       workspace_root: workspace_root,
       base_url: base_url,
       log_path: log_path,
       registry: registry
     }}
  end

  # ── helpers used by setup_all ─────────────────────────────────────────────

  defp build_session!(mock_server) do
    {endpoint, api_key, team_id} =
      if mock_server do
        {MockLinearServer.base_url(mock_server), "mock-key", "mock-team"}
      else
        {"https://api.linear.app/graphql", System.fetch_env!("LINEAR_API_KEY"),
         System.fetch_env!("SYMPHONY_TEST_TEAM_ID")}
      end

    session = LinearFixtures.new(endpoint: endpoint, api_key: api_key, team_id: team_id)

    # team(id:) lookup wants the team KEY; issueCreate wants the UUID. Resolve
    # the key once from the UUID so both code paths work. (The mock returns key
    # "MOC" unconditionally, so this is a no-op in mock mode.)
    {:ok, team_key} = LinearFixtures.resolve_team_key(session)
    session = %{session | team_key: team_key}

    {:ok, all} = LinearFixtures.fetch_workflow_states(session)

    states =
      LinearFixtures.resolve_states(
        all,
        [active_states(), handoff_states(), terminal_states()] |> Enum.concat()
      )

    %{session | states: states}
  end

  def active_states, do: state_list("SYMPHONY_TEST_ACTIVE_STATES", ["Todo"])
  def handoff_states, do: state_list("SYMPHONY_TEST_HANDOFF_STATES", ["Human Review"])
  def terminal_states, do: state_list("SYMPHONY_TEST_TERMINAL_STATES", ["Done"])
  def project_slug, do: System.get_env("SYMPHONY_TEST_PROJECT_SLUG", "mock-proj")

  # Live mode always has these set (the skip gate guarantees it), so the defaults
  # only ever apply in mock mode — where they must match the MockLinearServer's
  # seeded states/slug (Todo / Human Review / Done / mock-proj).
  defp state_list(var, default) do
    case System.get_env(var) do
      s when is_binary(s) and s != "" ->
        s |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

      _ ->
        default
    end
  end

  defp mock_mode?, do: System.get_env("SYMPHONY_TEST_TRACKER_MODE", "live") == "mock"

  defp ensure_escript_built! do
    unless File.exists?("symphony2") do
      {_output, 0} = System.cmd("mix", ["escript.build"], stderr_to_stdout: true)
    end

    unless File.exists?("symphony2") do
      raise "escript build failed: ./symphony2 not found after mix escript.build"
    end

    :ok
  end

  # ── escript spawn / readiness / stop ──────────────────────────────────────

  defp mock_codex_command(scenario) do
    server = Path.expand("test/support/mock_app_server.exs")
    "elixir #{server} #{scenario}"
  end

  defp start_escript(workflow_path, log_path) do
    log = File.open!(log_path, [:write, :utf8])
    port_num = free_port()

    port =
      Port.open(
        {:spawn, "./symphony2 #{workflow_path} --port #{port_num}"},
        [
          :stream,
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          {:line, 4096}
        ]
      )

    os_pid = resolve_os_pid(port)
    _ = spawn_link(fn -> relay_logs(port, log) end)
    {:ok, port, port_num, os_pid}
  end

  # The escript is a separate -noshell BEAM that ignores its controlling port
  # closing — Port.close alone leaks it, and orphaned pollers burn Linear's rate
  # budget indefinitely (the original cause of the quota exhaustion). Capture the
  # OS pid now so teardown can SIGKILL it directly, even after the owning test
  # process has exited (on_exit runs in a separate process, late).
  defp resolve_os_pid(port) do
    Enum.reduce_while(1..50, nil, fn _i, _acc ->
      case Port.info(port, :os_pid) do
        {:os_pid, pid} when is_integer(pid) ->
          {:halt, pid}

        _ ->
          Process.sleep(20)
          {:cont, nil}
      end
    end)
  end

  defp relay_logs(port, log) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        IO.write(log, line <> "\n")
        relay_logs(port, log)

      {^port, {:data, data}} when is_binary(data) ->
        IO.write(log, data)
        relay_logs(port, log)

      {^port, {:exit_status, _status}} ->
        :ok
    end
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [{:active, false}, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp wait_ready!(port_num, log_path) do
    base_url = "http://127.0.0.1:#{port_num}"
    deadline = System.monotonic_time(:millisecond) + 20_000

    case wait_ready_loop(base_url, "/api/v1/state", deadline) do
      :ok ->
        base_url

      :timeout ->
        raise "symphony escript did not become ready at #{base_url}/api/v1/state within 20s" <>
                read_log_tail(log_path)
    end
  end

  defp wait_ready_loop(base_url, path, deadline) do
    cond do
      System.monotonic_time(:millisecond) > deadline ->
        :timeout

      http_status(base_url, path) =~ ~r/^2\d\d$/ ->
        :ok

      true ->
        Process.sleep(200)
        wait_ready_loop(base_url, path, deadline)
    end
  end

  defp http_status(base_url, path) do
    # Req (already a dep) instead of :httpc — sidesteps an inets build here
    # whose :http_util module is unavailable. Any error counts as "not ready".
    case Req.get(url: base_url <> path, receive_timeout: 1_000) do
      {:ok, %Req.Response{status: status}} -> to_string(status)
      {:error, _} -> "0"
    end
  end

  defp read_log_tail(log_path) do
    case File.read(log_path) do
      {:ok, data} ->
        "\n--- symphony.log tail ---\n" <>
          (data |> String.split("\n") |> Enum.take(-30) |> Enum.join("\n"))

      _ ->
        ""
    end
  end

  defp stop_escript(port, os_pid) do
    # SIGKILL the OS process directly — Port.close does not terminate the
    # escript (see resolve_os_pid/1). Kills the whole BEAM (poller + HTTP server
    # + any in-flight mock Codex turn) deterministically; on_exit rm_rf's the fs.
    if os_pid do
      _ = System.cmd("kill", ["-KILL", to_string(os_pid)], stderr_to_stdout: true)
    end

    Port.close(port)
  catch
    :error, :badarg -> :ok
  end

  # ── path helpers (pure) ───────────────────────────────────────────────────

  @doc "Workspace dir path for an identifier, mirroring Symphony.Workspace."
  def workspace_path(workspace_root, identifier) do
    key = String.replace(identifier, ~r/[^A-Za-z0-9._-]/, "_")
    Path.join(workspace_root, key)
  end

  @doc "Path to the readiness marker for an identifier's workspace."
  def ready_marker_path(workspace_root, identifier) do
    Path.join(workspace_path(workspace_root, identifier), ".symphony-ready")
  end

  # ── wait/assert helpers (used by scenarios) ───────────────────────────────

  @default_timeout 30_000

  @doc "Append an issue id to the test's mutable registry; on_exit drains it."
  def register_issue(context, issue_id) do
    Agent.update(context.registry, fn ids -> Enum.uniq([issue_id | ids]) end)
    issue_id
  end

  @doc "Create an issue, register it for teardown, return its descriptor."
  def create_issue(context, opts) do
    {:ok, issue} = Symphony.Test.LinearFixtures.create_issue(context.session, opts)
    register_issue(context, issue.id)
    issue
  end

  @doc "Force an immediate poll/reconcile tick, then return :ok."
  def refresh(context) do
    _ = http_get(context, "/api/v1/refresh", method: :post)
    :ok
  end

  @doc "Poll until the workspace readiness marker exists (issue dispatched)."
  def wait_for_pickup(context, identifier, timeout_ms \\ @default_timeout) do
    path = ready_marker_path(context.workspace_root, identifier)

    wait_until(timeout_ms, fn -> File.exists?(path) end) ||
      raise_timeout(context, "not picked up: #{identifier}")

    :ok
  end

  @doc "Poll until the issue is neither running nor retrying (claim released)."
  def wait_for_settled(context, identifier, timeout_ms \\ @default_timeout) do
    wait_until(timeout_ms, fn ->
      case issue_status(context, identifier) do
        :not_found -> true
        _ -> false
      end
    end) || raise_timeout(context, "did not settle: #{identifier}")

    :ok
  end

  @doc "Poll until the workspace dir is gone."
  def wait_for_workspace_cleaned(context, identifier, timeout_ms \\ @default_timeout) do
    path = ready_marker_path(context.workspace_root, identifier)

    wait_until(timeout_ms, fn -> not File.exists?(path) end) ||
      raise_timeout(context, "workspace not cleaned: #{identifier}")

    :ok
  end

  @doc "Assert the workspace dir is present (e.g. after a handoff)."
  def assert_workspace_present(context, identifier) do
    path = ready_marker_path(context.workspace_root, identifier)
    assert File.exists?(path), "expected workspace marker at #{path}"
  end

  @doc "Assert the workspace was never created (issue not dispatched) within `timeout_ms`."
  def assert_not_picked_up(context, identifier, timeout_ms \\ 6_000) do
    path = ready_marker_path(context.workspace_root, identifier)

    refute wait_until(timeout_ms, fn -> File.exists?(path) end),
           "issue unexpectedly picked up (workspace created): #{identifier}"
  end

  # ── internals ─────────────────────────────────────────────────────────────

  defp wait_until(timeout_ms, predicate) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(predicate, deadline)
  end

  defp do_wait_until(predicate, deadline) do
    cond do
      predicate.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(250)
        do_wait_until(predicate, deadline)
    end
  end

  defp issue_status(context, identifier) do
    case http_get(context, "/api/v1/#{identifier}") do
      {:ok, 404, _} -> :not_found
      {:ok, 200, body} -> {:ok, body}
      _ -> :not_found
    end
  end

  defp http_get(context, path, opts \\ []) do
    method = Keyword.get(opts, :method, :get)

    case Req.request(method: method, url: context.base_url <> path, receive_timeout: 2_000) do
      {:ok, %Req.Response{status: status, body: body}} ->
        decoded =
          case body do
            "" -> nil
            b when is_binary(b) -> Jason.decode!(b)
            other -> other
          end

        {:ok, status, decoded}

      {:error, _} = err ->
        err
    end
  end

  defp raise_timeout(context, message) do
    log_tail =
      case File.read(context.log_path) do
        {:ok, data} ->
          "\n--- symphony.log tail ---\n" <>
            (data |> String.split("\n") |> Enum.take(-30) |> Enum.join("\n"))

        _ ->
          ""
      end

    raise "e2e timeout: #{message}#{log_tail}"
  end
end
