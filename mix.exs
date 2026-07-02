defmodule Symphony.MixProject do
  use Mix.Project

  def project do
    [
      app: :symphony2,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      escript: escript(),
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Symphony.Application, []}
    ]
  end

  # Namespace stays Symphony.* (see docs/plans/plan-rebuild.md) so the ported
  # Mox mocks and E2ECase attach unchanged; only the app atom and escript name
  # differ from the original.
  defp escript, do: [main_module: Symphony.CLI, name: "symphony2"]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Deps mirror MySymphony; harness and slice code land as slices 1+ arrive.
  defp deps do
    [
      {:yaml_elixir, "~> 2.11"},
      {:solid, "~> 1.0"},
      {:req, "~> 0.5"},
      {:jason, "~> 1.4"},
      {:file_system, "~> 1.0"},
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:mox, "~> 1.2", only: :test}
    ]
  end
end
