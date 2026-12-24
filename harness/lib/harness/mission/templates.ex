defmodule Harness.Mission.Templates do
  @moduledoc """
  Render a template into a normal mission (#180 stage 1).

  `render/2` substitutes `{{slot}}` placeholders with params — strict both
  ways: an unknown param or a missing declared slot is an error, never a
  silent empty. The rendered task text goes through `Drive.Task.parse` and
  `Task.to_item`, so an instance is exactly the mission a hand-written task
  would produce: same criteria, same envelope handling, same write scope, its
  own digest. Nothing about approval changes.
  """

  require Ash.Query

  alias Harness.Drive.Task
  alias Harness.Mission.Template

  @doc """
  Render a template (a record or a title) to task text. `params` maps slot
  names to strings.
  """
  @spec render(Template.record() | String.t(), %{String.t() => String.t()}) ::
          {:ok, String.t()} | {:error, term()}
  def render(%Template{} = template, params) do
    declared = template.params || []
    params = params || %{}

    with :ok <- check_params(declared, params) do
      goal =
        Enum.reduce(declared, template.goal_text, fn slot, acc ->
          String.replace(acc, slot_token(slot), Map.fetch!(params, slot))
        end)

      {:ok, task_text(template, goal)}
    end
  end

  def render(title, params) when is_binary(title) do
    case by_title(title) do
      {:ok, [template]} -> render(template, params)
      {:ok, []} -> {:error, "no such template #{title}"}
      {:ok, _} -> {:error, "duplicate template #{title}"}
      e -> e
    end
  end

  @doc """
  Define and approve a mission from a template instance. `key` names the
  instance (a unique string per instance, like a submission's key); the
  catalogue key is `template/<title>/<params digest>` so the same rendered
  instance shares a catalogue entry.
  """
  @spec instance(
          Template.record() | String.t(),
          %{String.t() => String.t()},
          String.t(),
          keyword()
        ) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def instance(template, params, _key, opts \\ []) do
    with {:ok, text} <- render(template, params),
         {:ok, task} <- Task.parse(text) do
      title = if is_binary(template), do: template, else: template.title
      item_key = "template/" <> title <> "/" <> params_digest(params)

      case Harness.Mission.Missions.define_and_approve_item(Task.to_item(task, item_key), opts) do
        {:ok, mission} -> {:ok, mission}
        other -> other
      end
    end
  end

  # -- internals -------------------------------------------------------------

  defp check_params(declared, params) do
    unknown = params |> Map.keys() |> Enum.reject(&(&1 in declared))
    missing = declared -- Map.keys(params)

    cond do
      unknown != [] ->
        {:error,
         "unknown params: #{Enum.join(unknown, ", ")} (declared: #{Enum.join(declared, ", ")})"}

      missing != [] ->
        {:error, "missing params: #{Enum.join(missing, ", ")}"}

      true ->
        :ok
    end
  end

  defp slot_token(slot), do: "{{" <> slot <> "}}"

  defp task_text(template, goal) do
    header = ["---", "title: " <> template.title]

    header =
      if template.test in [nil, ""],
        do: header ++ ["read_only: true"],
        else: header ++ ["test: " <> template.test]

    header =
      if template.scope in [nil, []],
        do: header,
        else: header ++ ["scope:"] ++ Enum.map(template.scope, &("  - " <> &1))

    header = header ++ envelope_lines(template.envelope)
    header = header ++ ["---", ""]

    Enum.join(header ++ [goal], "\n")
  end

  defp envelope_lines(envelope) when envelope == %{} or is_nil(envelope), do: []

  defp envelope_lines(envelope) do
    known = Task.envelope() |> Map.new(fn {k, _v} -> {Atom.to_string(k), true} end)

    case Enum.reject(Map.keys(envelope), &(&1 in Map.keys(known))) do
      [] ->
        ["envelope:"] ++
          Enum.map(envelope, fn {key, value} -> "  #{key}: #{value}" end)

      unknown ->
        raise ArgumentError, "unknown envelope keys: #{Enum.join(unknown, ", ")}"
    end
  end

  defp by_title(title) do
    Template |> Ash.Query.filter(title == ^title) |> Ash.read(authorize?: false)
  end

  defp params_digest(params) do
    :crypto.hash(:sha256, :erlang.term_to_binary(Map.to_list(params || %{}) |> Enum.sort()))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end
end
