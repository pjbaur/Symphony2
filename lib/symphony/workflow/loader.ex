defmodule Symphony.Workflow.Loader do
  @moduledoc """
  Reads `WORKFLOW.md` and splits it into YAML front matter (`config`) and the
  trimmed Markdown prompt body (`prompt_template`).

  SPEC §5.1–5.2, §5.5. Returns typed error tuples whose first element is the
  error class so callers can branch without string matching:

    * `:missing_workflow_file`        — file could not be read
    * `:workflow_parse_error`         — front matter is not valid YAML
    * `:workflow_front_matter_not_a_map` — front matter decoded to a non-map
  """

  @type workflow :: %{config: map(), prompt_template: String.t()}
  @type error_class ::
          :missing_workflow_file
          | :workflow_parse_error
          | :workflow_front_matter_not_a_map
  @type result :: {:ok, workflow} | {:error, {error_class, String.t()}}

  @doc """
  Load and parse the workflow file at `path`.
  """
  @spec load(Path.t()) :: result
  def load(path) do
    case File.read(path) do
      {:ok, contents} ->
        parse(contents)

      {:error, reason} ->
        {:error, {:missing_workflow_file, "#{path}: #{:file.format_error(reason)}"}}
    end
  end

  @doc """
  Parse raw `WORKFLOW.md` contents already read into memory.
  """
  @spec parse(String.t()) :: result
  def parse(contents) do
    {front_matter, body} = split(contents)

    case decode_front_matter(front_matter) do
      {:ok, config} -> {:ok, %{config: config, prompt_template: String.trim(body)}}
      {:error, _} = err -> err
    end
  end

  # If the file starts with `---`, take lines up to the next `---` line as front
  # matter and the remainder as the body. Otherwise the whole file is the body.
  defp split(contents) do
    normalized = String.replace_prefix(contents, "﻿", "")

    case normalized do
      "---\n" <> rest -> split_front_matter(rest)
      "---\r\n" <> rest -> split_front_matter(rest)
      "---" -> {nil, ""}
      _ -> {nil, normalized}
    end
  end

  defp split_front_matter(rest) do
    case Regex.split(~r/\r?\n---[ \t]*(?:\r?\n|$)/, rest, parts: 2) do
      [front, body] -> {front, body}
      # No closing fence: treat the whole remainder as front matter, empty body.
      [front] -> {front, ""}
    end
  end

  defp decode_front_matter(nil), do: {:ok, %{}}

  defp decode_front_matter(front) do
    case YamlElixir.read_from_string(front) do
      {:ok, nil} ->
        {:ok, %{}}

      {:ok, map} when is_map(map) ->
        {:ok, map}

      {:ok, _other} ->
        {:error, {:workflow_front_matter_not_a_map, "front matter must decode to a map"}}

      {:error, %{message: msg}} ->
        {:error, {:workflow_parse_error, msg}}

      {:error, reason} ->
        {:error, {:workflow_parse_error, inspect(reason)}}
    end
  end
end
