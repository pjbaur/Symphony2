defmodule Symphony.Scheduler do
  @moduledoc """
  Single authority over runtime scheduling state (SPEC §7–8) — **SLICE 1 SKELETON**.

  Owns eligibility, concurrency slots, and retry/backoff/dead-letter DECISIONS,
  and delegates ALL I/O to per-issue `Symphony.IssueRunner` processes (retro #3):
  nothing here calls the tracker or Codex. Candidates arrive via `submit/2`
  (slice 2 wires the `Tracker.Poller` in front of this); each dispatched issue
  runs in a child of `runner_sup`; completion is the pure
  `Symphony.Scheduler.Policy.completion_decision/3` applied to the post-turn issue
  the runner reports back.

  Retro-driven acceptance criteria enforced here:

    * the completion predicate terminates the loop (handoff / not-active /
      max-continuation all `:release` the claim);
    * a failed turn retries with bounded backoff and then **dead-letters** — no
      infinite retry by omission.

  Not yet here (later slices): poll-driven reconciliation that can re-admit a
  released issue whose state changed (slice 3); persistence (slice 6).
  """
  use GenServer

  require Logger

  alias Symphony.{Config, Issue}
  alias Symphony.Scheduler.Policy

  @type entry :: %{issue: Issue.t(), ctx: Policy.run_context(), pid: pid()}
  @type state :: %{
          config: Config.t(),
          runner_sup: atom() | pid(),
          running: %{optional(String.t()) => entry()},
          dead_letter: MapSet.t(),
          released: MapSet.t()
        }

  # ── API ─────────────────────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Submit tracker candidates for dispatch (slice 2 replaces this with the Poller)."
  def submit(server \\ __MODULE__, issues), do: GenServer.cast(server, {:submit, issues})

  @doc "Snapshot of scheduling state (test + observability seam)."
  def snapshot(server \\ __MODULE__), do: GenServer.call(server, :snapshot)

  # ── callbacks ────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    {:ok,
     %{
       config: Keyword.fetch!(opts, :config),
       runner_sup: Keyword.fetch!(opts, :runner_sup),
       running: %{},
       dead_letter: MapSet.new(),
       released: MapSet.new()
     }}
  end

  @impl true
  def handle_cast({:submit, issues}, state), do: {:noreply, dispatch(issues, state)}

  @impl true
  def handle_call(:snapshot, _from, state) do
    {:reply,
     %{
       running: Map.keys(state.running),
       dead_letter: MapSet.to_list(state.dead_letter),
       released: MapSet.to_list(state.released)
     }, state}
  end

  @impl true
  def handle_info({:runner_done, id, result}, state), do: {:noreply, complete(id, result, state)}

  # Continuation / failure re-dispatch fires here as a delayed message.
  def handle_info({:redispatch, _id, %Issue{} = issue, ctx}, state),
    do: {:noreply, start_runner(issue, ctx, state)}

  # A clean runner exit is always preceded by an explicit `{:runner_done, …}`,
  # which already removed the entry — ignore its DOWN.
  def handle_info({:DOWN, _ref, :process, _pid, reason}, state)
      when reason in [:normal, :shutdown],
      do: {:noreply, state}

  # A runner crashed before reporting: reclaim the slot as a failure so it can
  # retry/dead-letter instead of leaking the slot forever.
  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    case Enum.find(state.running, fn {_id, e} -> e.pid == pid end) do
      nil ->
        {:noreply, state}

      {id, entry} ->
        state = %{state | running: Map.delete(state.running, id)}
        {:noreply, apply_result(entry, {:error, {:runner_down, reason}}, state)}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── dispatch (single authority over slots + claims) ──────────────────────────

  defp dispatch(issues, state) do
    config = state.config

    issues
    |> Enum.filter(&Policy.eligible?(&1, config))
    |> Policy.sort_for_dispatch()
    |> Enum.reject(&claimed?(&1, state))
    |> Enum.reduce(state, fn issue, acc ->
      if Policy.available_slots(acc.running, config.max_concurrent_agents) > 0 do
        start_runner(issue, Policy.new_run_context(), acc)
      else
        acc
      end
    end)
  end

  defp claimed?(%Issue{id: id}, state) do
    Map.has_key?(state.running, id) or
      MapSet.member?(state.dead_letter, id) or
      MapSet.member?(state.released, id)
  end

  defp start_runner(%Issue{} = issue, ctx, state) do
    args = %{scheduler: self(), issue: issue, config: state.config}

    case DynamicSupervisor.start_child(state.runner_sup, {Symphony.IssueRunner, args}) do
      {:ok, pid} ->
        Process.monitor(pid)
        put_in(state.running[issue.id], %{issue: issue, ctx: ctx, pid: pid})

      {:error, reason} ->
        Logger.error("issue_runner start failed for #{issue.identifier}: #{inspect(reason)}")
        state
    end
  end

  # ── completion (pure decision; no I/O) ───────────────────────────────────────

  defp complete(id, result, state) do
    case Map.fetch(state.running, id) do
      :error ->
        state

      {:ok, entry} ->
        apply_result(entry, result, %{state | running: Map.delete(state.running, id)})
    end
  end

  # Clean turn: evaluate the completion predicate against the reconciled issue,
  # keyed off the run context this runner carried (so continuation_count and the
  # max-continuation release stay accurate — a stale/zeroed context would loop).
  defp apply_result(entry, {:ok, %{issue: issue}}, state) do
    case Policy.completion_decision(issue, entry.ctx, state.config) do
      {:release, reason} ->
        Logger.info("released #{issue.identifier}: #{reason}")
        %{state | released: MapSet.put(state.released, issue.id)}

      :continue ->
        schedule_redispatch(issue, Policy.continuation_context(entry.ctx), state)
    end
  end

  # Failed turn: bounded retry, else dead-letter (no infinite retry by omission).
  defp apply_result(entry, {:error, reason}, state) do
    ctx = Policy.failure_context(entry.ctx, reason)

    if Policy.dead_letter?(ctx, state.config) do
      Logger.warning("dead-lettered #{entry.issue.identifier}: #{inspect(reason)}")
      %{state | dead_letter: MapSet.put(state.dead_letter, entry.issue.id)}
    else
      schedule_redispatch(entry.issue, ctx, state)
    end
  end

  defp schedule_redispatch(%Issue{} = issue, ctx, state) do
    delay = Policy.retry_delay_ms(ctx, state.config.max_retry_backoff_ms)
    Process.send_after(self(), {:redispatch, issue.id, issue, ctx}, delay)
    state
  end
end
