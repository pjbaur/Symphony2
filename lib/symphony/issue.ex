defmodule Symphony.Issue do
  @moduledoc """
  Normalized issue record (SPEC §4.1.1) used by orchestration, prompt rendering,
  and observability. Tracker adapters are responsible for producing this shape;
  see `Symphony.Issue.normalize_*` helpers used by `Symphony.Tracker.Linear`.
  """

  @type blocker :: %{id: String.t() | nil, identifier: String.t() | nil, state: String.t() | nil}

  @type t :: %__MODULE__{
          id: String.t(),
          identifier: String.t(),
          title: String.t() | nil,
          description: String.t() | nil,
          priority: integer() | nil,
          state: String.t() | nil,
          branch_name: String.t() | nil,
          url: String.t() | nil,
          assignee: String.t() | nil,
          assignee_aliases: [String.t()],
          team: String.t() | nil,
          team_aliases: [String.t()],
          labels: [String.t()],
          blocked_by: [blocker()],
          created_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @enforce_keys [:id, :identifier]
  defstruct [
    :id,
    :identifier,
    :title,
    :description,
    :priority,
    :state,
    :branch_name,
    :url,
    :assignee,
    :team,
    :created_at,
    :updated_at,
    assignee_aliases: [],
    team_aliases: [],
    labels: [],
    blocked_by: []
  ]

  @doc "Lower-cased state name for case-insensitive comparison (§4.2)."
  @spec normalized_state(t) :: String.t() | nil
  def normalized_state(%__MODULE__{state: nil}), do: nil
  def normalized_state(%__MODULE__{state: state}), do: String.downcase(state)

  @doc "Does the issue carry every required label (case/space-insensitive, §5.3.1)?"
  @spec has_required_labels?(t, [String.t()]) :: boolean()
  def has_required_labels?(%__MODULE__{labels: labels}, required) do
    have = MapSet.new(labels, &normalize_label/1)

    Enum.all?(required, fn req ->
      norm = normalize_label(req)
      # A blank configured label matches no issue.
      norm != "" and MapSet.member?(have, norm)
    end)
  end

  @doc "Routing match for `tracker.assignee` (§8.2). Unset config matches any issue."
  @spec matches_assignee?(t, String.t() | nil) :: boolean()
  def matches_assignee?(%__MODULE__{} = issue, configured),
    do: routing_match?([issue.assignee | List.wrap(issue.assignee_aliases)], configured)

  @doc "Routing match for `tracker.team` (§8.2). Unset config matches any issue."
  @spec matches_team?(t, String.t() | nil) :: boolean()
  def matches_team?(%__MODULE__{} = issue, configured),
    do: routing_match?([issue.team | List.wrap(issue.team_aliases)], configured)

  # Unset/blank config => no filter (true). Set config with a null issue value => false.
  defp routing_match?(_value, nil), do: true

  defp routing_match?(values, configured) do
    case String.trim(to_string(configured)) do
      "" -> true
      want -> Enum.any?(values, &same_route?(&1, want))
    end
  end

  defp same_route?(nil, _want), do: false

  defp same_route?(value, want),
    do: String.downcase(String.trim(to_string(value))) == String.downcase(want)

  @doc "Render-friendly map with string keys for the strict template engine (§12.2)."
  @spec to_template_map(t) :: map()
  def to_template_map(%__MODULE__{} = issue) do
    %{
      "id" => issue.id,
      "identifier" => issue.identifier,
      "title" => issue.title,
      "description" => issue.description,
      "priority" => issue.priority,
      "state" => issue.state,
      "branch_name" => issue.branch_name,
      "url" => issue.url,
      "assignee" => issue.assignee,
      "team" => issue.team,
      "labels" => issue.labels,
      "blocked_by" =>
        Enum.map(issue.blocked_by, fn b ->
          %{"id" => b.id, "identifier" => b.identifier, "state" => b.state}
        end),
      "created_at" => format_ts(issue.created_at),
      "updated_at" => format_ts(issue.updated_at)
    }
  end

  defp normalize_label(label), do: label |> to_string() |> String.trim() |> String.downcase()

  defp format_ts(nil), do: nil
  defp format_ts(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
