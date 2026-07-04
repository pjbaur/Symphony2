defmodule Symphony.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # Slice 1+ starts Symphony.Runtime here after config validation.
    children = []
    Supervisor.start_link(children, strategy: :one_for_one, name: Symphony.Supervisor)
  end
end
