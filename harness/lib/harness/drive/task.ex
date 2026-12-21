defmodule Harness.Drive.Task do
  @moduledoc """
  A task a person or an orchestrating agent hands the harness: a front matter, then the goal in
  prose.

      ---
      title: Count a note's replies
      test: mix test test/notes
      scope:
        - lib/**
        - test/**
      model: qwen38-27b
      ---
      Add a `reply_count` calculation to `Note` ...

  Keys:

    * `test`: the command that must exit 0 on the result (run outside the agent's tools).
    * `scope`: path globs the run may change; a change outside them fails the footprint criterion.
    * `read_only`: `true` for a question; no file may change, and `test`/`scope` are not needed.
    * `model`: optional. The runtime runs one model (`HARNESS_MODEL_KEY`, chosen when it boots, a
      cloud model only with its approval variable). A task that names another is refused.
    * `title`: optional, shown in listings.

  A task that is not read-only and has no `test` or no `scope` is refused: "done" would then be the
  agent's own word. `to_item/1` turns a task into the mission item the done-condition judges:
  an `AC-check` criterion over the test command (a probe on the check `task-test`, whose command
  is part of the criterion and so of the approved lock) and an `AC-scope` footprint, or, for a
  question, `AC-read-only`.
  """

  alias Harness.Mission.Catalogue

  @type t :: %{
          title: String.t() | nil,
          goal: String.t(),
          test: String.t() | nil,
          scope: [String.t()],
          read_only: boolean(),
          model: String.t() | nil
        }

  @keys ~w(title test scope read_only model)
  @envelope [max_prompt_tokens: 3_000_000, max_tool_calls: 120, deadline: 2_700]

  @doc "The envelope an ad-hoc task runs under unless `submit/2` overrides it."
  @spec envelope() :: keyword()
  def envelope, do: @envelope

  @doc """
  Parse a task file. `{:error, reasons}` lists every problem, so a submitter fixes them in one pass.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, [String.t()]}
  def parse(content) when is_binary(content) do
    with {:ok, front, body} <- split(content),
         {:ok, fields} <- fields(front) do
      task = %{
        title: fields["title"],
        goal: String.trim(body),
        test: fields["test"],
        scope: List.wrap(fields["scope"]),
        read_only: fields["read_only"] in ["true", true],
        model: fields["model"]
      }

      case problems(task, fields) do
        [] -> {:ok, task}
        problems -> {:error, problems}
      end
    end
  end

  defp problems(task, fields) do
    unknown = for k <- Map.keys(fields), k not in @keys, do: "unknown key #{inspect(k)}"

    base =
      [
        task.goal == "" && "the goal (the text after the front matter) is empty",
        fields["read_only"] not in [nil, "true", "false"] && "read_only must be true or false"
      ]

    needs =
      if task.read_only do
        [
          task.test && "a read-only task has no test command",
          task.scope != [] && "a read-only task has no scope"
        ]
      else
        [
          blank?(task.test) &&
            "a task that changes files needs a test command (or read_only: true)",
          task.scope == [] && "a task that changes files needs a scope: the paths it may change",
          Enum.any?(task.scope, &unsafe_path?/1) &&
            "a scope path must be relative and stay inside the repository"
        ]
      end

    unknown ++ Enum.filter(base ++ needs, &is_binary/1)
  end

  defp blank?(value), do: value in [nil, ""]

  defp unsafe_path?(path),
    do: String.starts_with?(path, "/") or ".." in Path.split(path) or path == ""

  defp split(content) do
    case String.split(content, ~r/^---\s*$/m, parts: 3) do
      ["", front, body] -> {:ok, front, body}
      _ -> {:error, ["a task starts with a front matter between two `---` lines, then the goal"]}
    end
  end

  # `key: value` lines, and `key:` followed by `- item` lines for a list.
  defp fields(front) do
    {fields, _last} =
      front
      |> String.split("\n")
      |> Enum.reject(&(String.trim(&1) == "" or String.starts_with?(String.trim(&1), "#")))
      |> Enum.reduce({%{}, nil}, fn line, {acc, last} ->
        trimmed = String.trim(line)

        cond do
          String.starts_with?(trimmed, "- ") and last != nil ->
            {Map.update!(
               acc,
               last,
               &(List.wrap(&1 || []) ++ [unquote_value(String.slice(trimmed, 2..-1//1))])
             ), last}

          match?([_, _], String.split(trimmed, ":", parts: 2)) ->
            [key, value] = String.split(trimmed, ":", parts: 2)
            key = String.trim(key)
            value = String.trim(value)
            {Map.put(acc, key, if(value == "", do: nil, else: unquote_value(value))), key}

          true ->
            {acc, last}
        end
      end)

    {:ok, fields}
  end

  defp unquote_value(value) do
    value |> String.trim() |> String.trim("\"") |> String.trim("'")
  end

  @doc """
  The mission item of `task`, keyed `adhoc/<key>`: the shape `Harness.Mission.Missions.define_and_approve_item/2`
  takes. `key` names the task (a unique string per submission).
  """
  @spec to_item(t(), String.t()) :: map()
  def to_item(task, key) do
    item_key = "adhoc/" <> key

    criteria =
      if task.read_only do
        [
          criterion(item_key, "AC-read-only", "No file changed: the task is a question.", [
            %{"type" => "footprint", "max_files" => 0}
          ])
        ]
      else
        [
          criterion(item_key, "AC-check", "The task's test command exits 0 on the result.", [
            %{"type" => "probe", "check" => "task-test", "command" => task.test}
          ]),
          criterion(item_key, "AC-scope", "Only the task's scope changed.", [
            %{"type" => "footprint", "within" => task.scope}
          ])
        ]
      end

    %{
      goal_item: item_key,
      goal_version: 1,
      goal: task.goal,
      prompt: task.goal,
      criteria: criteria,
      criteria_lock: Catalogue.criteria_lock(criteria),
      max_prompt_tokens: @envelope[:max_prompt_tokens],
      max_tool_calls: @envelope[:max_tool_calls],
      deadline: @envelope[:deadline],
      write_scope: %{"paths" => if(task.read_only, do: [], else: task.scope)}
    }
  end

  defp criterion(key, ac, wording, observe),
    do: %{
      "id" => "#{key}/#{ac}",
      "version" => 1,
      "item" => key,
      "wording" => wording,
      "observe" => observe
    }
end
