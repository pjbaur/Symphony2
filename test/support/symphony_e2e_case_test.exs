defmodule Symphony.E2ECaseTest do
  use ExUnit.Case, async: true

  import Symphony.E2ECase

  test "workspace_path/2 joins root + sanitized identifier" do
    assert workspace_path("/tmp/ws", "TEST-42") == "/tmp/ws/TEST-42"
    assert workspace_path("/tmp/ws", "ABC/Weird") == "/tmp/ws/ABC_Weird"
  end

  test "ready_marker_path/2 points at .symphony-ready" do
    assert ready_marker_path("/tmp/ws", "TEST-1") == "/tmp/ws/TEST-1/.symphony-ready"
  end
end
