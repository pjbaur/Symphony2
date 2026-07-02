defmodule Symphony.Slice1DispatchTest do
  @moduledoc """
  The spec-validating slice (retro #2), proven IN-PROCESS with Mox rather than the
  out-of-process escript harness. Drives one issue dispatch → agent turn → handoff
  and front-loads the retro's three late-discovered holes as assertions:

    1. the completion predicate terminates the loop (handoff releases the claim);
    2. a workspace is reused only when `.symphony-ready` is present;
    3. a failing turn dead-letters — no infinite retry by omission.
  """
  use ExUnit.Case, async: false

  import Mox

  alias Symphony.{Config, Issue, Scheduler, Workspace}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Application.put_env(:symphony2, :codex_impl, Symphony.CodexMock)
    Application.put_env(:symphony2, :tracker_impl, Symphony.TrackerMock)

    on_exit(fn ->
      Application.delete_env(:symphony2, :codex_impl)
      Application.delete_env(:symphony2, :tracker_impl)
    end)

    :ok
  end

  test "dispatches an issue, runs a turn, and releases it on handoff" do
    updated = issue(state: "Human Review")

    stub(Symphony.CodexMock, :start_session, fn _ -> {:ok, :session} end)
    stub(Symphony.CodexMock, :run_turn, fn _s, _prompt, _opts -> {:ok, %{}} end)
    stub(Symphony.CodexMock, :stop_session, fn _ -> :ok end)
    stub(Symphony.TrackerMock, :fetch_issue_states_by_ids, fn _c, _ids -> {:ok, [updated]} end)

    config = config()
    scheduler = start_runtime!(config)

    Scheduler.submit(scheduler, [issue()])

    assert eventually(fn -> "1" in Scheduler.snapshot(scheduler).released end)
    # The workspace was created and marked ready (issue was actually dispatched).
    assert File.regular?(Workspace.marker_path(config, issue()))
    # Loop terminated: nothing left running.
    assert Scheduler.snapshot(scheduler).running == []
  end

  test "a failing turn retries with bounded backoff, then dead-letters" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    stub(Symphony.CodexMock, :start_session, fn _ -> {:ok, :session} end)

    stub(Symphony.CodexMock, :run_turn, fn _s, _prompt, _opts ->
      Agent.update(counter, &(&1 + 1))
      {:error, :boom}
    end)

    stub(Symphony.CodexMock, :stop_session, fn _ -> :ok end)
    stub(Symphony.TrackerMock, :fetch_issue_states_by_ids, fn _c, _ids -> {:ok, [issue()]} end)

    # max_failure_retries: 1 → attempt fails, retries once, then dead-letters.
    scheduler = start_runtime!(config(max_failure_retries: 1, max_retry_backoff_ms: 50))

    Scheduler.submit(scheduler, [issue()])

    assert eventually(fn -> "1" in Scheduler.snapshot(scheduler).dead_letter end)
    assert Agent.get(counter, & &1) == 2, "expected exactly two turns before dead-letter"
  end

  describe "Workspace.prepare/2 (readiness marker)" do
    test "wipes and rebuilds a directory lacking the marker, then reuses it once marked" do
      config = config()
      dir = Workspace.path(config, issue())

      # Stale, unmarked directory with leftover content → must be rebuilt.
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "stale"), "x")

      assert {:ok, ^dir} = Workspace.prepare(config, issue())
      assert File.regular?(Path.join(dir, ".symphony-ready"))
      refute File.exists?(Path.join(dir, "stale"))

      # Now marked: a second prepare reuses it and preserves content.
      File.write!(Path.join(dir, "keep"), "y")
      assert {:ok, ^dir} = Workspace.prepare(config, issue())
      assert File.exists?(Path.join(dir, "keep"))
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────────

  defp start_runtime!(config) do
    start_supervised!({DynamicSupervisor, name: Symphony.RunnerSup, strategy: :one_for_one})
    start_supervised!({Scheduler, config: config, runner_sup: Symphony.RunnerSup})
  end

  defp config(over \\ []) do
    defaults = [
      workflow_path: "/tmp/WORKFLOW.md",
      workflow_dir: "/tmp",
      workspace_root: tmp_root(),
      tracker_kind: "linear",
      active_states: ["Todo"],
      handoff_states: ["Human Review"],
      terminal_states: ["Done"],
      prompt_template: "do the thing",
      max_concurrent_agents: 1,
      max_continuation_sessions: 2,
      max_failure_retries: 1,
      max_retry_backoff_ms: 50
    ]

    struct!(Config, Keyword.merge(defaults, over))
  end

  defp issue(over \\ []) do
    struct!(Issue, Keyword.merge([id: "1", identifier: "T-1", title: "t", state: "Todo"], over))
  end

  defp tmp_root do
    dir = Path.join(System.tmp_dir!(), "sym2-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp eventually(fun, timeout_ms \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(25)
        do_eventually(fun, deadline)
    end
  end
end
