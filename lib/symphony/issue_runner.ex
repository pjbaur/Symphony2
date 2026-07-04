defmodule Symphony.IssueRunner do
  @moduledoc """
  Per-issue lifecycle process (SPEC §7) as a `:gen_statem` — **SLICE 1 SKELETON**.

  One issue → one agent turn → report. States:

    * `:preparing` — build/validate the workspace (`Symphony.Workspace.prepare/2`)
    * `:running`   — start a Codex session, run one turn, then fetch the
      post-turn issue state so the Scheduler can decide completion purely.

  All tracker/codex I/O happens HERE, in the per-issue process, never in the
  Scheduler's message loop (retro #3). The Scheduler receives exactly one
  `{:runner_done, issue_id, result}` message. Slice 5 grows `:running` into the
  streaming turn loop; slice 4 hardens the workspace step and its invariants.
  """
  @behaviour :gen_statem

  alias Symphony.{Codex, Config, Issue, Tracker, Workspace}

  @type args :: %{scheduler: pid(), issue: Issue.t(), config: Config.t()}

  @spec child_spec(args) :: Supervisor.child_spec()
  def child_spec(%{issue: %Issue{id: id}} = args) do
    %{
      id: {__MODULE__, id},
      start: {__MODULE__, :start_link, [args]},
      restart: :temporary,
      type: :worker
    }
  end

  @spec start_link(args) :: {:ok, pid()} | :ignore | {:error, term()}
  def start_link(args), do: :gen_statem.start_link(__MODULE__, args, [])

  @impl :gen_statem
  def callback_mode, do: :handle_event_function

  @impl :gen_statem
  def init(%{scheduler: scheduler, issue: %Issue{} = issue, config: %Config{} = config}) do
    data = %{scheduler: scheduler, issue: issue, config: config, cwd: nil}
    {:ok, :preparing, data, [{:next_event, :internal, :prepare}]}
  end

  @impl :gen_statem
  def handle_event(:internal, :prepare, :preparing, data) do
    case Workspace.prepare(data.config, data.issue) do
      {:ok, cwd} ->
        {:next_state, :running, %{data | cwd: cwd}, [{:next_event, :internal, :run_turn}]}

      {:error, reason} ->
        report(data, {:error, {:workspace, reason}})
        {:stop, :normal, data}
    end
  end

  def handle_event(:internal, :run_turn, :running, data) do
    report(data, run_turn(data))
    {:stop, :normal, data}
  end

  # ── worker body (runs in this process, off the Scheduler loop) ──────────────

  defp run_turn(data) do
    codex = Codex.impl()

    with {:ok, session} <-
           codex.start_session(%{config: data.config, cwd: data.cwd, issue: data.issue}),
         {:ok, turn} <- codex.run_turn(session, data.config.prompt_template, []) do
      _ = codex.stop_session(session)
      {:ok, %{issue: reconcile(data), turn: turn}}
    end
  end

  # Fetch the issue's current tracker state after the turn, so the Scheduler can
  # apply the completion predicate without doing any I/O itself.
  defp reconcile(data) do
    case Tracker.fetch_issue_states_by_ids(data.config, [data.issue.id]) do
      {:ok, [updated | _]} -> updated
      _ -> data.issue
    end
  end

  defp report(data, result),
    do: send(data.scheduler, {:runner_done, data.issue.id, result})
end
