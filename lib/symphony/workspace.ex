defmodule Symphony.Workspace do
  @moduledoc """
  Per-issue workspace lifecycle — **SLICE 1 SUBSET** (SPEC §9.2 readiness marker).

  Slice 4 adds the full safety invariants (cwd pinning, `workspace.root`
  containment, `after_create`/`before_run` hooks). What ships here is the retro's
  front-loaded acceptance criterion: a workspace is reused ONLY when the
  `.symphony-ready` marker is present; otherwise it is wiped and rebuilt, with the
  marker written LAST so a half-created directory can never be handed to an agent.

  Path sanitization matches `Symphony.E2ECase.workspace_path/2` exactly so the
  ported e2e harness observes the same directories this module creates.
  """

  alias Symphony.{Config, Issue}

  @marker ".symphony-ready"

  @doc "Absolute workspace path for `issue` under `workspace.root` (§9.1)."
  @spec path(Config.t(), Issue.t()) :: String.t()
  def path(%Config{workspace_root: root}, %Issue{identifier: identifier}) do
    Path.join(root, sanitize(identifier))
  end

  @doc "Path to the `.symphony-ready` marker for `issue`'s workspace."
  @spec marker_path(Config.t(), Issue.t()) :: String.t()
  def marker_path(%Config{} = config, %Issue{} = issue),
    do: Path.join(path(config, issue), @marker)

  @doc """
  Ensure a ready workspace exists for `issue`.

  Reuses an existing directory only when its `.symphony-ready` marker is present;
  otherwise wipes and rebuilds it, writing the marker last. Returns the absolute
  workspace path, which the agent's `cwd` MUST equal (§9.5, enforced in slice 4).
  """
  @spec prepare(Config.t(), Issue.t()) :: {:ok, String.t()} | {:error, term()}
  def prepare(%Config{} = config, %Issue{} = issue) do
    dir = path(config, issue)
    marker = Path.join(dir, @marker)

    if File.regular?(marker) do
      {:ok, dir}
    else
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      File.write!(marker, "")
      {:ok, dir}
    end
  rescue
    e -> {:error, e}
  end

  defp sanitize(identifier), do: String.replace(identifier, ~r/[^A-Za-z0-9._-]/, "_")
end
