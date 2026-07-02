defmodule Symphony.Codex do
  @moduledoc """
  Coding-agent app-server integration contract (SPEC §10).

  The behaviour is the seam the orchestrator/runner depend on; the concrete
  `Symphony.Codex.Client` speaks the Codex app-server v2 JSON-RPC protocol over
  stdio. Tests swap the implementation via `config :symphony, :codex_impl`
  (a Mox double for orchestrator tests; the real client driven by a mock
  app-server fixture for protocol tests).

  A `session` is an opaque term owned by the calling process (the worker Task).
  `run_turn/3` runs in that same process so it can receive the session's Port
  messages directly and invoke the `:on_event` callback synchronously.
  """

  alias Symphony.Config

  @type session :: term()
  @type event :: %{
          required(:event) => atom(),
          required(:timestamp) => DateTime.t(),
          optional(:pid) => String.t() | nil,
          optional(:usage) => map() | nil,
          optional(:rate_limits) => map() | nil,
          optional(:message) => String.t() | nil,
          optional(:thread_id) => String.t() | nil,
          optional(:turn_id) => String.t() | nil,
          optional(:session_id) => String.t() | nil
        }

  @typedoc """
  Options for `start_session/1`:

    * `:config`   — `%Symphony.Config{}` (policies + timeouts)
    * `:cwd`      — absolute workspace path (must equal the agent cwd, §9.5)
    * `:issue`    — the issue (for identifying metadata)
    * `:on_event` — `(event -> any)` callback for streamed runtime events
  """
  @type start_opts :: %{
          :config => Config.t(),
          :cwd => String.t(),
          optional(:issue) => Symphony.Issue.t(),
          optional(:on_event) => (event -> any())
        }

  @callback start_session(start_opts) :: {:ok, session} | {:error, term()}
  @callback run_turn(session, String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback stop_session(session) :: :ok

  @spec impl() :: module()
  def impl, do: Application.get_env(:symphony2, :codex_impl, Symphony.Codex.Client)
end
