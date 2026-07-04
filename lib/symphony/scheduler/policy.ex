defmodule Symphony.Scheduler.Policy do
  @moduledoc """
  Pure scheduling helpers (SPEC §8). No process state — the orchestrator owns the
  mutable runtime state and calls into these functions for deterministic
  decisions: dispatch sorting, candidate eligibility, concurrency math, and retry
  backoff. Kept side-effect free so they are trivially unit-testable.
  """

  alias Symphony.{Config, Issue}

  @continuation_delay_ms 1_000
  @backoff_base_ms 10_000

  @doc """
  Sort issues for dispatch (§8.2): priority ascending (1..4 preferred, nil last),
  then oldest `created_at`, then identifier as a stable tie-breaker.
  """
  @spec sort_for_dispatch([Issue.t()]) :: [Issue.t()]
  def sort_for_dispatch(issues) do
    Enum.sort_by(issues, fn issue ->
      {priority_key(issue.priority), created_key(issue.created_at), issue.identifier || ""}
    end)
  end

  @doc """
  Per-issue dispatch eligibility independent of live concurrency/claim state
  (§8.2). Concurrency and `running`/`claimed` checks are applied by the
  orchestrator since they change as issues are dispatched within a tick.
  """
  @spec eligible?(Issue.t(), Config.t()) :: boolean()
  def eligible?(%Issue{} = issue, %Config{} = config) do
    present?(issue) and
      active_state?(issue, config) and
      not terminal_state?(issue, config) and
      Issue.has_required_labels?(issue, config.required_labels) and
      Issue.matches_assignee?(issue, config.tracker_assignee) and
      Issue.matches_team?(issue, config.tracker_team) and
      blocker_rule_ok?(issue, config)
  end

  @type completion_decision ::
          {:release, :handoff | :not_active | :max_continuation_reached} | :continue

  @doc """
  Completion predicate after a normal worker exit (§7.5). Evaluated in order
  against the most-recently-reconciled issue state and the run context. Handoff
  is checked before active so a handoff state also listed in `active_states`
  still releases the claim.
  """
  @spec completion_decision(Issue.t(), run_context(), Config.t()) :: completion_decision()
  def completion_decision(%Issue{} = issue, run_context, %Config{} = config) do
    cond do
      handoff_state?(issue, config) ->
        {:release, :handoff}

      not active_state?(issue, config) ->
        {:release, :not_active}

      run_context.continuation_count >= config.max_continuation_sessions ->
        {:release, :max_continuation_reached}

      true ->
        :continue
    end
  end

  @doc "Global slots available (§8.3)."
  @spec available_slots(map(), pos_integer()) :: non_neg_integer()
  def available_slots(running, max_concurrent) do
    max(max_concurrent - map_size(running), 0)
  end

  @doc """
  Whether a per-state slot is free for `issue`'s state (§8.3). Counts current
  `running` entries by their tracked state; falls back to the global limit.
  """
  @spec state_slot_available?(Issue.t(), map(), Config.t()) :: boolean()
  def state_slot_available?(%Issue{state: state}, running, %Config{} = config)
      when is_binary(state) do
    limit = Config.state_concurrency_limit(config, state)
    count_in_state(running, state) < limit
  end

  def state_slot_available?(_issue, _running, _config), do: false

  @doc "Next attempt counter: nil/absent → 1, n → n+1."
  @spec next_attempt(integer() | nil) :: pos_integer()
  def next_attempt(nil), do: 1
  def next_attempt(n) when is_integer(n) and n >= 1, do: n + 1

  # ── run context (§4.1, §8.4) ──────────────────────────────────────────────
  #
  # Structured replacement for the bare `attempt` integer. It distinguishes the
  # four ways a worker can be (re)dispatched so backoff and the dead-letter guard
  # can key off `reason` rather than a single conflated counter:
  #
  #   * `attempt_number`    — nil on the first run, else the "retry N" number.
  #                           Drives the prompt `attempt` var and backoff size.
  #   * `reason`            — :first | :continuation | :failure | :slot_requeue
  #   * `failure_count`     — genuine failures only; drives the dead-letter guard
  #   * `continuation_count`— clean back-to-back continuations
  #   * `last_error`        — last failure reason (nil after a clean continuation)

  @type run_context :: %{
          attempt_number: pos_integer() | nil,
          reason: :first | :continuation | :failure | :slot_requeue,
          failure_count: non_neg_integer(),
          continuation_count: non_neg_integer(),
          last_error: term() | nil
        }

  @doc "Run context for the first dispatch of an issue."
  @spec new_run_context() :: run_context()
  def new_run_context do
    %{
      attempt_number: nil,
      reason: :first,
      failure_count: 0,
      continuation_count: 0,
      last_error: nil
    }
  end

  @doc "Derive the context for a clean continuation retry (§7.1)."
  @spec continuation_context(run_context()) :: run_context()
  def continuation_context(ctx) do
    %{
      ctx
      | attempt_number: 1,
        reason: :continuation,
        continuation_count: ctx.continuation_count + 1,
        last_error: nil
    }
  end

  @doc "Derive the context for a failure-driven retry (§8.4)."
  @spec failure_context(run_context(), term()) :: run_context()
  def failure_context(ctx, error) do
    %{
      ctx
      | attempt_number: next_attempt(ctx.attempt_number),
        reason: :failure,
        failure_count: ctx.failure_count + 1,
        last_error: error
    }
  end

  @doc "Derive the context for a slot-contention requeue (no failure incurred)."
  @spec slot_requeue_context(run_context()) :: run_context()
  def slot_requeue_context(ctx) do
    %{ctx | reason: :slot_requeue}
  end

  @doc "Value of the backward-compatible prompt `attempt` variable (§5.4)."
  @spec prompt_attempt(run_context()) :: pos_integer() | nil
  def prompt_attempt(ctx), do: ctx.attempt_number

  @doc """
  Delay before the next dispatch for `ctx` (§8.4): clean continuations and
  slot-contention requeues use the short fixed delay; genuine failures use
  exponential backoff keyed off `failure_count`.
  """
  @spec retry_delay_ms(run_context(), pos_integer()) :: pos_integer()
  def retry_delay_ms(%{reason: :continuation}, _max_backoff_ms), do: continuation_delay_ms()
  def retry_delay_ms(%{reason: :slot_requeue}, _max_backoff_ms), do: continuation_delay_ms()

  def retry_delay_ms(%{reason: :failure, failure_count: failures}, max_backoff_ms),
    do: backoff_delay_ms(max(failures, 1), max_backoff_ms)

  @doc """
  Whether `ctx` has exhausted the configured failure-retry budget (§8.4, §14.4).
  A negative `max_failure_retries` means unlimited (never dead-letter).
  """
  @spec dead_letter?(run_context(), Config.t()) :: boolean()
  def dead_letter?(%{failure_count: failures}, %Config{max_failure_retries: max}),
    do: max >= 0 and failures > max

  @doc "Fixed short delay used for continuation retries after a clean exit (§8.4)."
  @spec continuation_delay_ms() :: pos_integer()
  def continuation_delay_ms, do: @continuation_delay_ms

  @doc """
  Exponential backoff for failure-driven retries (§8.4):
  `min(10000 * 2^(attempt - 1), max_retry_backoff_ms)`.
  """
  @spec backoff_delay_ms(pos_integer(), pos_integer()) :: pos_integer()
  def backoff_delay_ms(attempt, max_backoff_ms) when attempt >= 1 do
    min(@backoff_base_ms * Integer.pow(2, attempt - 1), max_backoff_ms)
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp present?(%Issue{id: id, identifier: ident, title: title, state: state}) do
    not is_nil(id) and not is_nil(ident) and not is_nil(title) and not is_nil(state)
  end

  defp active_state?(issue, config) do
    Issue.normalized_state(issue) in downcase(config.active_states)
  end

  defp handoff_state?(issue, config) do
    Issue.normalized_state(issue) in downcase(config.handoff_states)
  end

  defp terminal_state?(issue, config) do
    Issue.normalized_state(issue) in downcase(config.terminal_states)
  end

  # Todo blocker rule: a Todo issue with any non-terminal blocker is ineligible.
  defp blocker_rule_ok?(issue, config) do
    if Issue.normalized_state(issue) == "todo" do
      terminal = downcase(config.terminal_states)
      Enum.all?(issue.blocked_by, fn b -> blocker_terminal?(b, terminal) end)
    else
      true
    end
  end

  defp blocker_terminal?(%{state: nil}, _terminal), do: false
  defp blocker_terminal?(%{state: state}, terminal), do: String.downcase(state) in terminal

  defp count_in_state(running, state) do
    target = String.downcase(state)

    Enum.count(running, fn {_id, entry} ->
      case entry.issue.state do
        s when is_binary(s) -> String.downcase(s) == target
        _ -> false
      end
    end)
  end

  defp downcase(list), do: Enum.map(list, &String.downcase/1)

  defp priority_key(nil), do: {1, 0}
  defp priority_key(p) when is_integer(p), do: {0, p}

  defp created_key(nil), do: {1, 0}
  defp created_key(%DateTime{} = dt), do: {0, DateTime.to_unix(dt, :microsecond)}
end
