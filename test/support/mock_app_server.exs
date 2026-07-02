# Minimal Codex app-server stand-in for protocol tests.
#
# Speaks just enough of the v2 JSON-RPC stdio protocol for Symphony.Codex.Client:
# `initialize` → `thread/start` → `turn/start`, plus notifications and a few
# server→client request scenarios. Uses only the stdlib (no Jason) so it can run
# as a bare `elixir mock_app_server.exs <scenario>` from within `bash -lc`.
#
# Scenarios (argv[0]): "success" (default), "user_input", "tool_call",
# "capabilities_read_enabled", "capabilities_read_disabled", "linear_graphql",
# "linear_graphql_mutation", "turn_failed", "hang".

defmodule MockAppServer do
  def main(scenario) do
    loop(%{scenario: scenario, pending_capabilities?: false, initialize_id: nil})
  end

  defp loop(state) do
    case IO.read(:stdio, :line) do
      :eof ->
        :ok

      {:error, _} ->
        :ok

      line ->
        state = handle(String.trim(line), state)
        loop(state)
    end
  end

  defp handle("", state), do: state

  defp handle(line, %{pending_capabilities?: true} = state) do
    if response_id?(line, 8001) do
      if valid_capabilities_response?(line, state.scenario) do
        reply(~s({"jsonrpc":"2.0","id":#{state.initialize_id},"result":{"capabilities":{}}}))
      else
        reply(
          ~s({"jsonrpc":"2.0","id":#{state.initialize_id},"error":{"code":-32602,"message":"invalid capabilities response"}})
        )
      end

      %{state | pending_capabilities?: false, initialize_id: nil}
    else
      state
    end
  end

  defp handle(line, state) do
    id = extract_id(line)
    scenario = state.scenario

    cond do
      method?(line, "initialize") ->
        cond do
          String.contains?(line, ~s("tools")) ->
            reply(
              ~s({"jsonrpc":"2.0","id":#{id},"error":{"code":-32602,"message":"initialize params must not include tools"}})
            )

            state

          scenario in ["capabilities_read_enabled", "capabilities_read_disabled"] ->
            reply(
              ~s({"jsonrpc":"2.0","id":8001,"method":"modelProvider/capabilities/read","params":{}})
            )

            %{state | pending_capabilities?: true, initialize_id: id}

          true ->
            reply(~s({"jsonrpc":"2.0","id":#{id},"result":{"capabilities":{}}}))
            state
        end

      method?(line, "thread/start") ->
        reply(~s({"jsonrpc":"2.0","id":#{id},"result":{"thread":{"id":"thread-1"}}}))
        state

      method?(line, "turn/start") ->
        run_turn(id, scenario)
        state

      true ->
        # Response from the client (e.g. an approval/tool answer) — ignore.
        state
    end
  end

  defp run_turn(_id, "hang"), do: Process.sleep(60_000)

  defp run_turn(id, scenario) do
    reply(~s({"jsonrpc":"2.0","method":"turn/started","params":{"threadId":"thread-1"}}))
    reply(~s({"jsonrpc":"2.0","id":#{id},"result":{"turn":{"id":"turn-1"}}}))

    reply(
      ~s({"jsonrpc":"2.0","method":"thread/tokenUsage/updated","params":{"threadId":"thread-1","turnId":"turn-1","tokenUsage":{"total":{"inputTokens":100,"outputTokens":50,"totalTokens":150,"cachedInputTokens":0,"reasoningOutputTokens":0}}}})
    )

    scenario_body(scenario)
  end

  defp scenario_body("user_input") do
    # Server→client request; client should answer then abort the turn.
    reply(
      ~s({"jsonrpc":"2.0","id":9001,"method":"item/tool/requestUserInput","params":{"questions":[]}})
    )
  end

  defp scenario_body("tool_call") do
    reply(~s({"jsonrpc":"2.0","id":9002,"method":"item/tool/call","params":{"name":"mystery"}}))
    complete()
  end

  defp scenario_body("linear_graphql") do
    reply(
      ~s({"jsonrpc":"2.0","id":9003,"method":"item/tool/call","params":{"tool":"linear_graphql","arguments":{"query":"query Op { viewer { id } }"}}})
    )

    complete()
  end

  defp scenario_body("linear_graphql_mutation") do
    # ~s|...| (not ~s(...)) because the query body contains a `)`; the scope
    # check only keys on the `mutation` keyword, so the document body is
    # illustrative only.
    reply(
      ~s|{"jsonrpc":"2.0","id":9003,"method":"item/tool/call","params":{"tool":"linear_graphql","arguments":{"query":"mutation Update { issueUpdate { success } }"}}}|
    )

    complete()
  end

  defp scenario_body("turn_failed") do
    reply(
      ~s({"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"failed","items":[],"error":{"message":"boom"}}}})
    )
  end

  defp scenario_body(_success), do: complete()

  defp complete do
    reply(
      ~s({"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed","items":[]}}})
    )
  end

  defp method?(line, method), do: String.contains?(line, ~s("method":"#{method}"))

  defp response_id?(line, id), do: String.contains?(line, ~s("id":#{id}))

  defp valid_capabilities_response?(line, "capabilities_read_enabled") do
    String.contains?(line, ~s("namespaceTools":true)) and
      String.contains?(line, ~s("imageGeneration":false)) and
      String.contains?(line, ~s("webSearch":false))
  end

  defp valid_capabilities_response?(line, "capabilities_read_disabled") do
    String.contains?(line, ~s("namespaceTools":false)) and
      String.contains?(line, ~s("imageGeneration":false)) and
      String.contains?(line, ~s("webSearch":false))
  end

  defp extract_id(line) do
    case Regex.run(~r/"id":\s*(\d+)/, line) do
      [_, id] -> id
      _ -> "null"
    end
  end

  defp reply(json) do
    IO.puts(json)
  end
end

scenario = List.first(System.argv()) || "success"
MockAppServer.main(scenario)
