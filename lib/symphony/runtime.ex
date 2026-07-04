defmodule Symphony.Runtime do
  @moduledoc """
  Slice-1 runtime supervision subtree: a `DynamicSupervisor` for per-issue
  `Symphony.IssueRunner`s and the single-authority `Symphony.Scheduler`.

  Started with a fully-built `%Symphony.Config{}`. Later slices add `Config.Store`
  + `Workflow.Watcher` (dynamic reload, slice 8), `Tracker.Poller` (slice 2),
  `Persistence` (slice 6), and the HTTP status surface (slice 7) as siblings here.
  See `docs/plans/plan-rebuild.md`.
  """
  use Supervisor

  alias Symphony.Config

  @spec start_link(Config.t()) :: Supervisor.on_start()
  def start_link(%Config{} = config),
    do: Supervisor.start_link(__MODULE__, config, name: __MODULE__)

  @impl true
  def init(%Config{} = config) do
    children = [
      {DynamicSupervisor, name: Symphony.RunnerSup, strategy: :one_for_one},
      {Symphony.Scheduler, config: config, runner_sup: Symphony.RunnerSup}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
