defmodule Symphony.Test.LinearFixturesTest do
  use ExUnit.Case, async: true

  alias Symphony.Test.LinearFixtures, as: LF

  # The injected transport runs inside the calling process. To assert what was
  # sent AND reply with a canned response without deadlocking, run the client
  # call in a Task and have the transport send/receive to the test process.
  defp with_transport(session_data \\ %{}) do
    test = self()

    transport = fn url, body, headers ->
      send(test, {:request, url, body, headers})

      receive do
        {:response, resp} -> resp
      after
        1000 -> {:error, :no_test_response}
      end
    end

    Application.put_env(:symphony, :linear_transport, transport)

    on_exit(fn ->
      Application.delete_env(:symphony, :linear_transport)
    end)

    session =
      LF.new(
        api_key: "lin_api_test",
        team_id: "team-1",
        states: Map.merge(%{"Todo" => "st-todo", "Human Review" => "st-hr"}, session_data)
      )

    {:ok, session: session}
  end

  test "new/1 builds a session with endpoint + credentials" do
    session = LF.new(api_key: "k", team_id: "t", states: %{"Todo" => "s"})
    assert session.api_key == "k"
    assert session.team_id == "t"
    assert session.endpoint == "https://api.linear.app/graphql"
    assert session.states == %{"Todo" => "s"}
  end

  test "transport request sends auth header + json body" do
    # Drive a raw request through a public op (create_issue) to observe transport.
    {:ok, session: session} = with_transport()

    task =
      Task.async(fn ->
        LF.create_issue(session, state: "Todo", title: "T1", description: "D1")
      end)

    assert_receive {:request, "https://api.linear.app/graphql", body, headers}

    assert headers == [
             {"authorization", "lin_api_test"},
             {"content-type", "application/json"}
           ]

    assert body["query"] =~ "issueCreate"
    assert body["variables"]["teamId"] == "team-1"
    assert body["variables"]["stateId"] == "st-todo"

    send(
      task.pid,
      {:response,
       {:ok, 200,
        %{"data" => %{"issueCreate" => %{"issue" => %{"id" => "i1", "identifier" => "TEST-1"}}}}}}
    )

    assert {:ok, %{id: "i1", identifier: "TEST-1"}} = Task.await(task)
  end

  test "fetch_workflow_states returns a name=>id map" do
    {:ok, session: session} = with_transport()

    task = Task.async(fn -> LF.fetch_workflow_states(session) end)

    assert_receive {:request, _, body, _}
    assert body["query"] =~ "states"
    assert body["variables"] == %{"teamId" => "team-1"}

    send(
      task.pid,
      {:response,
       {:ok, 200,
        %{
          "data" => %{
            "team" => %{
              "states" => %{
                "nodes" => [
                  %{"id" => "st-todo", "name" => "Todo"},
                  %{"id" => "st-hr", "name" => "Human Review"}
                ]
              }
            }
          }
        }}}
    )

    assert {:ok, %{"Todo" => "st-todo", "Human Review" => "st-hr"}} = Task.await(task)
  end

  test "resolve_states/2 keeps only the requested names and errors on unknown" do
    all = %{"Todo" => "a", "In Progress" => "b", "Human Review" => "c", "Done" => "d"}
    assert LF.resolve_states(all, ["Todo", "Done"]) == %{"Todo" => "a", "Done" => "d"}

    assert_raise RuntimeError, ~r/unknown workflow state/, fn ->
      LF.resolve_states(all, ["Nope"])
    end
  end

  test "set_state emits issueUpdate with resolved stateId" do
    {:ok, session: session} = with_transport()
    task = Task.async(fn -> LF.set_state(session, "i1", "Human Review") end)

    assert_receive {:request, _, body, _}
    assert body["query"] =~ "issueUpdate"
    assert body["variables"] == %{"id" => "i1", "stateId" => "st-hr"}

    send(task.pid, {:response, {:ok, 200, %{"data" => %{"issueUpdate" => %{"success" => true}}}}})
    assert :ok = Task.await(task)
  end

  test "delete_issue emits issueDelete" do
    {:ok, session: session} = with_transport()
    task = Task.async(fn -> LF.delete_issue(session, "i1") end)

    assert_receive {:request, _, body, _}
    assert body["query"] =~ "issueDelete"
    assert body["variables"] == %{"id" => "i1"}

    send(task.pid, {:response, {:ok, 200, %{"data" => %{"issueDelete" => %{}}}}})
    assert :ok = Task.await(task)
  end

  test "fetch_issue returns the current state name" do
    {:ok, session: session} = with_transport()
    task = Task.async(fn -> LF.fetch_issue(session, "i1") end)

    assert_receive {:request, _, body, _}
    assert body["query"] =~ "issue"

    send(
      task.pid,
      {:response,
       {:ok, 200, %{"data" => %{"issue" => %{"id" => "i1", "state" => %{"name" => "Done"}}}}}}
    )

    assert {:ok, %{id: "i1", state: "Done"}} = Task.await(task)
  end

  test "sweep/2 queries issues by marker and deletes each" do
    {:ok, session: session} = with_transport()
    task = Task.async(fn -> LF.sweep(session, LF.marker()) end)

    # First: the title-contains query.
    assert_receive {:request, _, body, _}
    assert body["query"] =~ "team(id:"
    assert body["variables"]["marker"] == LF.marker()

    send(
      task.pid,
      {:response,
       {:ok, 200,
        %{
          "data" => %{
            "team" => %{
              "issues" => %{
                "pageInfo" => %{"hasNextPage" => false},
                "nodes" => [%{"id" => "old1"}]
              }
            }
          }
        }}}
    )

    # Then: one issueDelete per node.
    assert_receive {:request, _, body2, _}
    assert body2["query"] =~ "issueDelete"
    assert body2["variables"] == %{"id" => "old1"}

    send(task.pid, {:response, {:ok, 200, %{"data" => %{"issueDelete" => %{}}}}})

    assert {:ok, 1} = Task.await(task)
  end
end
