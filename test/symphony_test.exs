defmodule SymphonyTest do
  use ExUnit.Case, async: true

  test "scaffold compiles and the escript entry point runs" do
    assert Symphony.CLI.main([]) == :ok
  end
end
