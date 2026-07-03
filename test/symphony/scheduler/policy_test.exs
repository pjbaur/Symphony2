defmodule Symphony.Scheduler.PolicyTest do
  use ExUnit.Case, async: true

  alias Symphony.{Config, Issue}
  alias Symphony.Scheduler.Policy

  defp config(over \\ []) do
    defaults = [
      workflow_path: "/tmp/WORKFLOW.md",
      workflow_dir: "/tmp",
      active_states: ["Todo"],
      handoff_states: ["Human Review"],
      terminal_states: ["Done"],
      max_concurrent_agents: 2,
      max_continuation_sessions: 2,
      max_failure_retries: 1,
      max_retry_backoff_ms: 1000
    ]

    struct!(Config, Keyword.merge(defaults, over))
  end

  defp issue(over \\ []) do
    defaults = [id: "1", identifier: "T-1", title: "t", state: "Todo"]
    struct!(Issue, Keyword.merge(defaults, over))
  end

  describe "eligible?/2" do
    test "an active, fully-populated issue is eligible" do
      assert Policy.eligible?(issue(), config())
    end

    test "a terminal issue is not eligible" do
      refute Policy.eligible?(issue(state: "Done"), config())
    end

    test "an issue missing a required field is not eligible" do
      refute Policy.eligible?(issue(title: nil), config())
    end
  end

  describe "completion_decision/3 (the predicate that terminates the loop)" do
    test "handoff state releases the claim" do
      ctx = Policy.new_run_context()

      assert {:release, :handoff} =
               Policy.completion_decision(issue(state: "Human Review"), ctx, config())
    end

    test "a no-longer-active state releases the claim" do
      ctx = Policy.new_run_context()

      assert {:release, :not_active} =
               Policy.completion_decision(issue(state: "Backlog"), ctx, config())
    end

    test "reaching max continuations releases the claim" do
      ctx = %{Policy.new_run_context() | continuation_count: 2}

      assert {:release, :max_continuation_reached} =
               Policy.completion_decision(issue(), ctx, config())
    end

    test "an active issue under the cap continues" do
      ctx = Policy.new_run_context()
      assert :continue = Policy.completion_decision(issue(), ctx, config())
    end
  end

  describe "dead_letter?/2 (no infinite retry by omission)" do
    test "dead-letters once failures exceed the cap" do
      refute Policy.dead_letter?(
               %{Policy.new_run_context() | failure_count: 1},
               config(max_failure_retries: 1)
             )

      assert Policy.dead_letter?(
               %{Policy.new_run_context() | failure_count: 2},
               config(max_failure_retries: 1)
             )
    end

    test "a negative cap means unlimited (never dead-letters)" do
      refute Policy.dead_letter?(
               %{Policy.new_run_context() | failure_count: 99},
               config(max_failure_retries: -1)
             )
    end
  end
end
