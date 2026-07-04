defmodule Symphony.CLI do
  @moduledoc """
  escript entry point. Slice 0 only proves the binary builds and runs; the
  supervision tree (Symphony.Boot / Symphony.Runtime) is assembled in slice 1.
  """

  @spec main([String.t()]) :: :ok
  def main(_argv) do
    IO.puts("symphony2 scaffold — no runtime yet (slice 0). See docs/plans/plan-rebuild.md")
    :ok
  end
end
