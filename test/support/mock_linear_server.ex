defmodule Symphony.Test.MockLinearServer do
  @moduledoc """
  In-process mock of the Linear GraphQL API for offline e2e runs.

  A bare `:gen_tcp` HTTP server (loopback) backed by an ETS issue store, so the
  real `./symphony` escript (a separate BEAM) and the test fixtures can both
  reach it over HTTP exactly as they would `api.linear.app`. Symphony reads
  (SPEC §11.5); this mock also implements the small write/admin surface the
  fixtures use (`LinearFixtures`).

  Started in mock mode by `Symphony.E2ECase.setup_all`; the live path (default)
  never touches it. Not a general Linear emulator — only the GraphQL subset the
  suite exercises, dispatched by operation-name token in the query string.
  """

  @team_id "mock-team"
  @team_key "MOC"

  # Seeded workflow states (name => id). The harness defaults reference a subset
  # (active=Todo, handoff=Human Review, terminal=Done); In Progress/Canceled are
  # available but unused by the default scenarios.
  @states [
    {"Todo", "st-todo"},
    {"In Progress", "st-in-progress"},
    {"Human Review", "st-human-review"},
    {"Done", "st-done"},
    {"Canceled", "st-canceled"}
  ]

  defstruct [:port, :socket, :table, :pid]

  @type t :: %__MODULE__{
          port: :inet.port_number(),
          socket: :gen_tcp.socket(),
          table: :ets.tid(),
          pid: pid()
        }

  @doc """
  Start listening on `port` (0 = ephemeral). Seeds the store and spawns an
  acceptor linked to the caller. Returns a ref holding the port/socket/table.

  The store is a per-instance anonymous ETS table (no global name), so several
  servers can coexist within one VM without colliding.
  """
  @spec start(keyword()) :: t()
  def start(opts \\ []) do
    port = Keyword.get(opts, :port, 0)

    table =
      :ets.new(:mock_linear_issues, [
        :set,
        :public,
        read_concurrency: true
      ])

    seed(table)

    {:ok, socket} =
      :gen_tcp.listen(port, [
        :binary,
        {:active, false},
        {:packet, :raw},
        {:reuseaddr, true},
        {:backlog, 32},
        {:nodelay, true}
      ])

    {:ok, actual_port} = :inet.port(socket)
    pid = spawn_link(fn -> accept_loop(socket, table) end)

    %__MODULE__{port: actual_port, socket: socket, table: table, pid: pid}
  end

  @doc "Stop the listener, unlink the acceptor, and drop the ETS store."
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{socket: socket, table: table, pid: pid}) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    :gen_tcp.close(socket)
    :ets.delete(table)
  catch
    :error, :badarg -> :ok
  end

  @doc "Base URL for pointing a tracker/fixture endpoint at the mock."
  @spec base_url(t()) :: String.t()
  def base_url(%__MODULE__{port: port}), do: "http://127.0.0.1:#{port}/graphql"

  # ── seeding ───────────────────────────────────────────────────────────────

  defp seed(table) do
    :ets.insert(table, {:seq, 0})

    :ets.insert(table, {
      :states,
      Enum.map(@states, fn {name, id} -> %{"id" => id, "name" => name} end)
    })
  end

  # ── accept / handle ───────────────────────────────────────────────────────

  defp accept_loop(socket, table) do
    case :gen_tcp.accept(socket) do
      {:ok, conn} ->
        spawn(fn -> handle(conn, table) end)
        accept_loop(socket, table)

      {:error, :closed} ->
        :ok

      {:error, _} ->
        accept_loop(socket, table)
    end
  end

  defp handle(conn, table) do
    try do
      {:ok, body} = read_request(conn)
      {status, payload} = dispatch_body(body, table)
      :ok = :gen_tcp.send(conn, http_response(status, payload))
    rescue
      # Never let a single bad request crash the listener-owning tree.
      _ -> :ok
    after
      :gen_tcp.close(conn)
    end
  end

  defp read_request(conn) do
    {:ok, chunk} = :gen_tcp.recv(conn, 0, 5_000)
    parse_request(conn, chunk)
  end

  # Split headers/body at the blank line, then read the remainder per
  # Content-Length. Bodies are small (single GraphQL doc); one recv usually
  # suffices, but loop defensively.
  defp parse_request(conn, chunk) do
    case :binary.split(chunk, "\r\n\r\n") do
      [headers, body] ->
        need = content_length(headers, body)
        body = read_body(conn, body, need)
        {:ok, body}

      [_] ->
        # Blank line not yet received; pull more and retry.
        case :gen_tcp.recv(conn, 0, 5_000) do
          {:ok, more} -> parse_request(conn, chunk <> more)
          {:error, _} -> {:ok, chunk}
        end
    end
  end

  defp read_body(_conn, body, need) when byte_size(body) >= need do
    binary_part(body, 0, need)
  end

  defp read_body(conn, body, need) do
    case :gen_tcp.recv(conn, need - byte_size(body), 5_000) do
      {:ok, more} -> body <> more
      {:error, _} -> body
    end
  end

  defp content_length(headers, body) do
    case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, headers) do
      [_, n] -> String.to_integer(n)
      _ -> byte_size(body)
    end
  end

  defp dispatch_body(raw_body, table) do
    case Jason.decode(raw_body) do
      {:ok, %{"query" => query, "variables" => vars}} ->
        {200, %{"data" => dispatch(query, vars || %{}, table)}}

      _ ->
        {200, %{"errors" => [%{"message" => "mock_linear: unparseable request"}]}}
    end
  end

  # ── GraphQL dispatch (operation-name tokens) ──────────────────────────────
  #
  # Order matters: more-specific names before substrings they contain (e.g.
  # "ByStates" before "States"; "ByIds"/"Candidates" are unambiguous).

  defp dispatch(query, vars, table) do
    cond do
      String.contains?(query, "issueCreate") -> create(vars, table)
      String.contains?(query, "issueUpdate") -> update(vars, table)
      String.contains?(query, "issueDelete") -> del(vars, table)
      String.contains?(query, "Candidates") -> candidates(vars, table)
      String.contains?(query, "ByStates") -> by_states(vars, table)
      String.contains?(query, "ByIds") -> by_ids(vars, table)
      String.contains?(query, "Sweep") -> sweep(vars, table)
      String.contains?(query, "Fetch") -> fetch(vars, table)
      String.contains?(query, "Teams") -> teams()
      String.contains?(query, "States") -> states(table)
      String.contains?(query, "viewer") -> %{"viewer" => %{"id" => "mock-viewer"}}
      true -> %{}
    end
  end

  # ── writes (fixtures) ─────────────────────────────────────────────────────

  defp create(vars, table) do
    n = :ets.update_counter(table, :seq, 1)
    id = "mock-issue-#{n}"
    identifier = "#{@team_key}-#{n}"
    title = vars["title"] || "untitled"

    state =
      case state_name_from_id(vars["stateId"]) do
        nil -> "Todo"
        name -> name
      end

    issue = issue_record(id, identifier, title, vars["description"], state)
    :ets.insert(table, {{:issue, id}, issue})
    %{"issueCreate" => %{"issue" => %{"id" => id, "identifier" => identifier}}}
  end

  defp update(vars, table) do
    id = vars["id"]

    case :ets.lookup(table, {:issue, id}) do
      [{_, issue}] ->
        name = state_name_from_id(vars["stateId"]) || issue["state"]
        :ets.insert(table, {{:issue, id}, %{issue | "state" => name}})
        %{"issueUpdate" => %{"success" => true}}

      [] ->
        %{"issueUpdate" => %{"success" => false}}
    end
  end

  defp del(vars, table) do
    :ets.delete(table, {:issue, vars["id"]})
    %{"issueDelete" => %{"lastSyncedAt" => "2026-01-01T00:00:00Z"}}
  end

  # ── reads (orchestrator) ──────────────────────────────────────────────────

  # Candidates uses the full field set Symphony.Tracker.Linear.normalize/1 reads.
  defp candidates(vars, table) do
    nodes =
      table
      |> all_issues()
      |> Enum.filter(fn i -> i["state"] in (vars["states"] || []) end)
      |> Enum.map(&candidate_node/1)

    issues_connection(nodes)
  end

  defp by_states(vars, table) do
    nodes =
      table
      |> all_issues()
      |> Enum.filter(fn i -> i["state"] in (vars["states"] || []) end)
      |> Enum.map(&minimal_node/1)

    issues_connection(nodes)
  end

  defp by_ids(vars, table) do
    ids = vars["ids"] || []

    nodes =
      table
      |> all_issues()
      |> Enum.filter(fn i -> i["id"] in ids end)
      |> Enum.map(&minimal_node/1)

    issues_connection(nodes)
  end

  # ── admin (fixtures) ──────────────────────────────────────────────────────

  defp teams do
    %{"teams" => %{"nodes" => [%{"id" => @team_id, "key" => @team_key}]}}
  end

  defp states(table) do
    %{"team" => %{"states" => %{"nodes" => :ets.lookup_element(table, :states, 2)}}}
  end

  defp sweep(vars, table) do
    marker = vars["marker"] || ""

    nodes =
      table
      |> all_issues()
      |> Enum.filter(fn i -> String.contains?(i["title"] || "", marker) end)
      |> Enum.map(fn i -> %{"id" => i["id"]} end)

    %{"team" => %{"issues" => %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}}}}
  end

  defp fetch(vars, table) do
    case :ets.lookup(table, {:issue, vars["id"]}) do
      [{_, issue}] ->
        %{"issue" => %{"id" => issue["id"], "state" => %{"name" => issue["state"]}}}

      [] ->
        %{"issue" => nil}
    end
  end

  # ── node shaping ──────────────────────────────────────────────────────────

  defp issue_record(id, identifier, title, description, state) do
    %{
      "id" => id,
      "identifier" => identifier,
      "title" => title,
      "description" => description,
      "state" => state
    }
  end

  # Full Linear node shape — every field TrackerLinear.normalize/1 reads. The
  # static stubs (assignee/team/labels/relations) are intentionally empty since
  # no e2e scenario exercises routing/blocking; only state + identity matter.
  defp candidate_node(issue) do
    %{
      "id" => issue["id"],
      "identifier" => issue["identifier"],
      "title" => issue["title"],
      "description" => issue["description"],
      "priority" => 0,
      "url" => "https://mock.linear.app/issue/#{issue["identifier"]}",
      "branchName" => nil,
      "createdAt" => "2026-01-01T00:00:00Z",
      "updatedAt" => "2026-01-01T00:00:00Z",
      "state" => %{"name" => issue["state"]},
      "assignee" => nil,
      "team" => %{"key" => @team_key, "name" => "Mock Team"},
      "labels" => %{"nodes" => []},
      "inverseRelations" => %{"nodes" => []}
    }
  end

  defp minimal_node(issue) do
    %{
      "id" => issue["id"],
      "identifier" => issue["identifier"],
      "title" => issue["title"],
      "state" => %{"name" => issue["state"]}
    }
  end

  defp issues_connection(nodes) do
    %{"issues" => %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}}}
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp all_issues(table) do
    :ets.select(table, [{{{:issue, :_}, :"$1"}, [], [:"$1"]}])
  end

  defp state_name_from_id(nil), do: nil

  defp state_name_from_id(id) do
    Enum.find_value(@states, fn {name, sid} -> if sid == id, do: name end)
  end

  defp http_response(status, payload) do
    body = Jason.encode!(payload)

    [
      "HTTP/1.1 #{status} OK",
      "content-type: application/json",
      "content-length: #{byte_size(body)}",
      "connection: close",
      "",
      body
    ]
    |> Enum.join("\r\n")
  end
end
