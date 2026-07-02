defmodule Symphony.Test.LinearFixtures do
  @moduledoc """
  Test-only Linear mutation client: create issues, set state, delete, sweep.

  Mirrors `Symphony.Tracker.Linear`'s transport + auth-header shape and reuses
  the same injectable transport (`config :symphony, :linear_transport`). Compiled
  only under :test. Never pointed at the production project — use a dedicated
  test team (see `Symphony.E2ECase`). §11.5 ("Symphony reads") is preserved:
  this module ships no production code.
  """

  @default_endpoint "https://api.linear.app/graphql"
  @network_timeout_ms 30_000

  @marker "[symphony-test-"

  @type t :: %__MODULE__{
          endpoint: String.t(),
          api_key: String.t(),
          team_id: String.t(),
          team_key: String.t() | nil,
          states: %{String.t() => String.t()}
        }

  defstruct endpoint: @default_endpoint, api_key: nil, team_id: nil, team_key: nil, states: %{}

  @doc "Marker prefix stamped into every created issue title (for sweep)."
  def marker, do: @marker

  @doc "Build a session. `:states` is a name=>stateId map (see fetch_workflow_states/1)."
  @spec new(keyword()) :: t()
  def new(opts) do
    %__MODULE__{
      endpoint: Keyword.get(opts, :endpoint, @default_endpoint),
      api_key: Keyword.fetch!(opts, :api_key),
      team_id: Keyword.fetch!(opts, :team_id),
      states: Keyword.get(opts, :states, %{})
    }
  end

  @doc "Fetch the test team's workflow states as a name=>id map."
  @spec fetch_workflow_states(t()) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def fetch_workflow_states(session) do
    query = """
    query States($teamId: String!) {
      team(id: $teamId) { states { nodes { id name } } }
    }
    """

    case request(session, query, %{"teamId" => team_lookup(session)}) do
      {:ok, %{"team" => %{"states" => %{"nodes" => nodes}}}} ->
        {:ok, Map.new(nodes, fn %{"id" => id, "name" => name} -> {name, id} end)}

      other ->
        {:error, {:states_fetch_failed, other}}
    end
  end

  @doc """
  Resolve the team's short KEY from its UUID.

  Linear's `team(id:)` lookup accepts the team key (e.g. "TES") while
  `issueCreate.teamId` requires the UUID — they are not interchangeable. The
  session stores the UUID as `team_id` (for mutations); this resolves the key
  once at suite start so `team()` lookups use it. Returns `{:ok, key}`.
  """
  @spec resolve_team_key(t()) :: {:ok, String.t()} | {:error, term()}
  def resolve_team_key(session) do
    query = """
    query Teams { teams { nodes { id key } } }
    """

    case request(session, query, %{}) do
      {:ok, %{"teams" => %{"nodes" => nodes}}} ->
        case Enum.find(nodes, fn n -> n["id"] == session.team_id end) do
          %{"key" => key} -> {:ok, key}
          nil -> {:error, {:team_not_found, session.team_id}}
        end

      other ->
        {:error, {:teams_fetch_failed, other}}
    end
  end

  defp team_lookup(session), do: session.team_key || session.team_id

  @doc "Reduce a full name=>id map to just the requested names (errors on unknown)."
  @spec resolve_states(%{String.t() => String.t()}, [String.t()]) :: %{String.t() => String.t()}
  def resolve_states(all, names) do
    Enum.reduce(names, %{}, fn name, acc ->
      case Map.fetch(all, name) do
        {:ok, id} ->
          Map.put(acc, name, id)

        :error ->
          available = all |> Map.keys() |> Enum.sort() |> Enum.join(", ")

          raise """
          unknown workflow state for test team: #{inspect(name)}

          States on this team: #{available}

          Fix the SYMPHONY_TEST_*_STATES env vars to use names from the list
          above (exact match — case and spacing, e.g. Linear spells it
          "Canceled" with one l).
          """
      end
    end)
  end

  @doc "Create an issue. Returns `{:ok, %{id, identifier, title}}`."
  @spec create_issue(t(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_issue(session, opts) do
    title = Keyword.get(opts, :title, default_title())
    description = Keyword.get(opts, :description, "symphony e2e fixture")
    state_id = state_id(session, Keyword.get(opts, :state))

    mutation = """
    mutation Create($teamId: String!, $title: String!, $description: String!, $stateId: String) {
      issueCreate(input: {teamId: $teamId, title: $title, description: $description, stateId: $stateId}) {
        issue { id identifier }
      }
    }
    """

    variables = %{
      "teamId" => session.team_id,
      "title" => title,
      "description" => description,
      "stateId" => state_id
    }

    case request(session, mutation, variables) do
      {:ok, %{"issueCreate" => %{"issue" => %{"id" => id, "identifier" => identifier}}}} ->
        {:ok, %{id: id, identifier: identifier, title: title}}

      other ->
        {:error, {:create_failed, other}}
    end
  end

  @doc "Transition an issue to a named workflow state. Returns `:ok`."
  @spec set_state(t(), String.t(), String.t()) :: :ok | {:error, term()}
  def set_state(session, issue_id, state_name) do
    state_id = state_id(session, state_name)

    mutation = """
    mutation Update($id: String!, $stateId: String!) {
      issueUpdate(id: $id, input: { stateId: $stateId }) { success }
    }
    """

    case request(session, mutation, %{"id" => issue_id, "stateId" => state_id}) do
      {:ok, %{"issueUpdate" => _}} -> :ok
      other -> {:error, {:set_state_failed, other}}
    end
  end

  @doc "Hard-delete an issue (test-team cleanup). Returns `:ok`."
  @spec delete_issue(t(), String.t()) :: :ok | {:error, term()}
  def delete_issue(session, issue_id) do
    mutation = """
    mutation Del($id: String!) { issueDelete(id: $id) { lastSyncedAt } }
    """

    case request(session, mutation, %{"id" => issue_id}) do
      {:ok, _} -> :ok
      other -> {:error, {:delete_failed, other}}
    end
  end

  @doc "Read an issue's current state name."
  @spec fetch_issue(t(), String.t()) :: {:ok, map()} | {:error, term()}
  def fetch_issue(session, issue_id) do
    query = """
    query Fetch($id: String!) {
      issue(id: $id) { id state { name } }
    }
    """

    case request(session, query, %{"id" => issue_id}) do
      {:ok, %{"issue" => %{"id" => id, "state" => %{"name" => state}}}} ->
        {:ok, %{id: id, state: state}}

      other ->
        {:error, {:fetch_failed, other}}
    end
  end

  @doc """
  Delete every test-team issue whose title contains `marker`. Returns
  `{:ok, count}`. Used at suite start to reclaim crashed-run leftovers.
  """
  @spec sweep(t(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sweep(session, marker) do
    query = """
    query Sweep($teamId: String!, $marker: String!, $after: String) {
      team(id: $teamId) {
        issues(first: 50, after: $after,
               filter: { title: { contains: $marker } }) {
          pageInfo { hasNextPage endCursor }
          nodes { id }
        }
      }
    }
    """

    with {:ok, ids} <- collect_sweep(session, query, marker, nil, []),
         :ok <- delete_each(session, ids) do
      {:ok, length(ids)}
    end
  end

  defp collect_sweep(session, query, marker, cursor, acc) do
    variables = %{"teamId" => team_lookup(session), "marker" => marker, "after" => cursor}

    case request(session, query, variables) do
      {:ok, %{"team" => %{"issues" => %{"nodes" => nodes, "pageInfo" => page_info}}}} ->
        ids = acc ++ Enum.map(nodes, & &1["id"])

        case page_info do
          %{"hasNextPage" => true, "endCursor" => next} ->
            collect_sweep(session, query, marker, next, ids)

          _ ->
            {:ok, ids}
        end

      other ->
        {:error, {:sweep_query_failed, other}}
    end
  end

  defp delete_each(_session, []), do: :ok

  defp delete_each(session, [id | rest]) do
    case delete_issue(session, id) do
      :ok -> delete_each(session, rest)
      err -> err
    end
  end

  defp default_title do
    "#{@marker}#{:erlang.unique_integer([:positive])}] e2e fixture"
  end

  defp state_id(_session, nil), do: nil

  defp state_id(session, name) do
    case Map.fetch(session.states, name) do
      {:ok, id} -> id
      :error -> raise "unknown workflow state for test team: #{inspect(name)}"
    end
  end

  # ── transport (mirrors Symphony.Tracker.Linear) ───────────────────────────

  defp request(session, query, variables) do
    headers = [
      {"authorization", session.api_key},
      {"content-type", "application/json"}
    ]

    body = %{"query" => query, "variables" => variables}

    case transport().(session.endpoint, body, headers) do
      {:ok, 200, %{"errors" => errors}} when errors not in [nil, []] ->
        {:error, {:linear_graphql_errors, summarize(errors)}}

      {:ok, 200, %{"data" => data}} when is_map(data) ->
        {:ok, data}

      {:ok, 200, _} ->
        {:error, {:linear_unknown_payload, "200 without data/errors"}}

      {:ok, status, body} ->
        # Linear returns rate-limit (and some validation) errors with a non-200
        # HTTP status; surface the GraphQL message so it doesn't read as an
        # opaque status code. Linear error bodies carry no secrets.
        {:error, {:linear_api_status, status, summarize_body(body)}}

      {:error, reason} ->
        {:error, {:linear_api_request, inspect(reason)}}
    end
  end

  defp transport do
    Application.get_env(:symphony, :linear_transport, &default_transport/3)
  end

  defp default_transport(url, body, headers) do
    case Req.post(url, headers: headers, json: body, receive_timeout: @network_timeout_ms) do
      {:ok, %Req.Response{status: status, body: resp}} -> {:ok, status, resp}
      {:error, reason} -> {:error, reason}
    end
  end

  defp summarize(errors) do
    Enum.map_join(errors, "; ", fn
      # Prefer Linear's human message (e.g. "teamId must be a UUID.") over the
      # generic top-level "Argument Validation Error".
      %{"extensions" => %{"userPresentableMessage" => msg}} -> msg
      %{"message" => m} -> m
      other -> inspect(other)
    end)
  end

  defp summarize_body(%{"errors" => errors}) when is_list(errors), do: summarize(errors)

  defp summarize_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> summarize_body(decoded)
      _ -> body
    end
  end

  defp summarize_body(other), do: inspect(other)
end
