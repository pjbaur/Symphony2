defmodule Symphony.Test.MockLinearServerTest do
  use ExUnit.Case, async: true

  alias Symphony.Test.MockLinearServer

  # The query strings below are copied verbatim from the real emitters
  # (Symphony.Tracker.Linear + Symphony.Test.LinearFixtures) so the mock's
  # token-based dispatch is exercised against realistic input, not a hand-rolled
  # approximation.

  @create """
  mutation Create($teamId: String!, $title: String!, $description: String!, $stateId: String) {
    issueCreate(input: {teamId: $teamId, title: $title, description: $description, stateId: $stateId}) {
      issue { id identifier }
    }
  }
  """

  @candidates """
  query Candidates($slug: String!, $states: [String!], $after: String) {
    issues(first: 50, after: $after,
           filter: { project: { slugId: { eq: $slug } }, state: { name: { in: $states } } }) {
      pageInfo { hasNextPage endCursor }
      nodes { id identifier title state { name } team { key name } }
    }
  }
  """

  setup do
    server = MockLinearServer.start([])
    on_exit(fn -> MockLinearServer.stop(server) end)
    {:ok, server: server}
  end

  defp gql(server, query, variables \\ %{}) do
    {:ok, %Req.Response{status: 200, body: body}} =
      Req.post(
        url: MockLinearServer.base_url(server),
        json: %{"query" => query, "variables" => variables},
        receive_timeout: 2_000
      )

    body
  end

  defp create_issue(server, title, state_id) do
    gql(server, @create, %{
      "teamId" => "mock-team",
      "title" => title,
      "description" => "d",
      "stateId" => state_id
    })
    |> get_in(["data", "issueCreate", "issue"])
  end

  test "teams + states return the seeded team and workflow states", %{server: server} do
    teams =
      gql(server, "query Teams { teams { nodes { id key } } }")
      |> get_in(["data", "teams", "nodes"])

    assert [%{"id" => "mock-team", "key" => "MOC"}] = teams

    states =
      gql(
        server,
        "query States($teamId: String!) { team(id: $teamId) { states { nodes { id name } } } }",
        %{"teamId" => "mock-team"}
      )
      |> get_in(["data", "team", "states", "nodes"])

    names = Enum.map(states, & &1["name"])
    assert "Todo" in names and "Human Review" in names and "Done" in names
  end

  test "create → candidates (state filter) → by_ids → update → fetch → sweep → del round-trip",
       %{server: server} do
    # Both titles carry the real sweep marker "[symphony-test-".
    %{"id" => todo_id} = create_issue(server, "[symphony-test-1] pickup", "st-todo")
    %{"id" => terminal_id} = create_issue(server, "[symphony-test-2] terminal", "st-done")

    # Candidates filtered to active=[Todo] returns only the Todo issue.
    candidates =
      gql(server, @candidates, %{"slug" => "mock-proj", "states" => ["Todo"]})
      |> get_in(["data", "issues"])

    [node] = candidates["nodes"]
    assert node["id"] == todo_id
    assert node["state"]["name"] == "Todo"
    assert node["team"]["key"] == "MOC"
    refute candidates["pageInfo"]["hasNextPage"]

    # by_ids returns the issue with its current state.
    [by_id] =
      gql(
        server,
        """
        query ByIds($ids: [ID!], $after: String) {
          issues(first: 50, after: $after, filter: { id: { in: $ids } }) {
            nodes { id identifier state { name } }
          }
        }
        """,
        %{"ids" => [todo_id]}
      )
      |> get_in(["data", "issues", "nodes"])

    assert by_id["state"]["name"] == "Todo"

    # Transition to handoff; subsequent reads must reflect it.
    gql(
      server,
      """
      mutation Update($id: String!, $stateId: String!) {
        issueUpdate(id: $id, input: { stateId: $stateId }) { success }
      }
      """,
      %{"id" => todo_id, "stateId" => "st-human-review"}
    )

    assert get_in(
             gql(
               server,
               "query Fetch($id: String!) { issue(id: $id) { id state { name } } }",
               %{"id" => todo_id}
             ),
             ["data", "issue", "state", "name"]
           ) == "Human Review"

    [by_state] =
      gql(
        server,
        """
        query ByStates($slug: String!, $states: [String!], $after: String) {
          issues(first: 50, after: $after,
                 filter: { project: { slugId: { eq: $slug } }, state: { name: { in: $states } } }) {
            nodes { id state { name } }
          }
        }
        """,
        %{"slug" => "mock-proj", "states" => ["Human Review"]}
      )
      |> get_in(["data", "issues", "nodes"])

    assert by_state["id"] == todo_id

    # Sweep matches every issue whose title carries the marker.
    swept_ids =
      gql(
        server,
        """
        query Sweep($teamId: String!, $marker: String!, $after: String) {
          team(id: $teamId) {
            issues(first: 50, after: $after, filter: { title: { contains: $marker } }) {
              nodes { id }
            }
          }
        }
        """,
        %{"teamId" => "mock-team", "marker" => "[symphony-test-"}
      )
      |> get_in(["data", "team", "issues", "nodes"])
      |> Enum.map(& &1["id"])
      |> Enum.sort()

    assert swept_ids == Enum.sort([todo_id, terminal_id])

    # Delete removes it from subsequent reads.
    gql(
      server,
      "mutation Del($id: String!) { issueDelete(id: $id) { lastSyncedAt } }",
      %{"id" => todo_id}
    )

    assert get_in(
             gql(
               server,
               "query Fetch($id: String!) { issue(id: $id) { id state { name } } }",
               %{"id" => todo_id}
             ),
             ["data", "issue"]
           ) == nil
  end

  test "viewer query is served (used as the readiness probe)", %{server: server} do
    assert get_in(gql(server, "{viewer{id}}"), ["data", "viewer", "id"]) == "mock-viewer"
  end
end
