defmodule Symphony.Test.WorkflowGeneratorTest do
  use ExUnit.Case, async: true

  alias Symphony.Test.WorkflowGenerator, as: Gen

  test "renders front matter pointing at the test team with fast polling" do
    yaml =
      Gen.render(%{
        project_slug: "test-proj-1",
        active_states: ["Todo", "In Progress"],
        terminal_states: ["Done", "Cancelled"],
        handoff_states: ["Human Review"],
        workspace_root: "/tmp/ws",
        codex_command: "elixir mock_app_server.exs success",
        poll_interval_ms: 1000,
        max_concurrent_agents: 1
      })

    assert yaml =~ "project_slug: \"test-proj-1\""
    assert yaml =~ "api_key: $LINEAR_API_KEY"
    assert yaml =~ "interval_ms: 1000"
    assert yaml =~ "root: /tmp/ws"
    assert yaml =~ "command: elixir mock_app_server.exs success"
    assert yaml =~ "max_concurrent_agents: 1"
    assert yaml =~ "- Todo"
    assert yaml =~ "- Human Review"

    # The generated doc must round-trip through Config.load (structurally valid).
    path =
      Path.join(System.tmp_dir!(), "symphony-gen-test-#{:erlang.unique_integer([:positive])}.md")

    File.write!(path, yaml)

    try do
      assert {:ok, %Symphony.Config{} = cfg} = Symphony.Config.load(path)
      assert cfg.tracker_project_slug == "test-proj-1"
      assert cfg.poll_interval_ms == 1000
      assert cfg.max_concurrent_agents == 1
    after
      File.rm(path)
    end
  end
end
