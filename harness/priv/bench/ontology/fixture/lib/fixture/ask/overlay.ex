defmodule Fixture.Ask.Overlay do
  @moduledoc """
  The asker's one description of the model: the ontology overlay (`ash_ontology/1`),
  regenerated from the compiled declarations every time the asker is built, never read
  from the committed file.

  A type is a question type of the asker when its overlay entry's kind is not
  `Fixture.OntologySource.landing_kind/0`. Its tool is its primary read, as the entry's
  `actions` list it. Nothing here names a type of the model, and nothing reads a list of
  resources other than the overlay's.
  """

  @doc "The overlay of `source`, built now from what is compiled."
  @spec regenerate(module()) :: map()
  def regenerate(source \\ Fixture.OntologySource), do: AshOntology.Generator.build(source)

  @doc "The overlay as the committed file would hold it."
  @spec encode(map()) :: String.t()
  def encode(document), do: AshOntology.Document.encode(document)

  @doc "The entries the asker may ask about: every entry whose kind is not landing."
  @spec question_entries(map()) :: [map()]
  def question_entries(%{"resources" => entries}),
    do: Enum.reject(entries, &(&1["kind"] == Fixture.OntologySource.landing_kind()))

  @doc "The entries that hold landed source rows."
  @spec landing_entries(map()) :: [map()]
  def landing_entries(%{"resources" => entries}),
    do: Enum.filter(entries, &(&1["kind"] == Fixture.OntologySource.landing_kind()))

  @doc """
  The toolset entries of the asker: the primary read of each question entry, as
  `%{"target" => "<module>.<action>"}`. An entry with no primary read gives none; the
  lint (`Fixture.Asker.lint/4`) names it.
  """
  @spec toolset(map()) :: [map()]
  def toolset(document) do
    for entry <- question_entries(document),
        action = primary_read(entry),
        action != nil,
        do: %{"target" => "#{entry["module"]}.#{action["name"]}"}
  end

  @doc """
  The modules of the question entries, for the lint. Each must already be loaded: an
  entry naming a module this VM does not know is an error, never a new atom.
  """
  @spec question_types(map()) :: {:ok, [module()]} | {:error, String.t()}
  def question_types(document) do
    document
    |> question_entries()
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case module(entry["module"]) do
        {:ok, module} -> {:cont, {:ok, [module | acc]}}
        :error -> {:halt, {:error, "the overlay names #{entry["module"]}, which is not loaded"}}
      end
    end)
    |> case do
      {:ok, modules} -> {:ok, Enum.reverse(modules)}
      error -> error
    end
  end

  @doc """
  The asker's instructions: what it may read, how to cite, and how to answer, built from
  the question entries of `document` alone.
  """
  @spec instructions(map()) :: String.t()
  def instructions(document) do
    types =
      document
      |> question_entries()
      |> Enum.map_join("\n", &describe/1)

    """
    You answer questions about the data of one application. You may read it only through
    the read tools you are given, one tool for each type below. You cannot change anything.

    Types:
    #{types}

    Each read tool takes a filter, a sort, a limit and a result type: rows, a count, whether
    any row exists, or one aggregate (min, max, sum, avg or count) of one field. A page holds
    at most 250 rows; when a result says there is more, read the next page.

    Every row has `origins`: the landed source rows it was projected from. Each origin's
    `source_record_id` is that source row's key.

    Rules:
    1. Read before you answer. An answer rests only on what your tools returned in this
       conversation, never on what you expect the data to hold.
    2. Cite in `refs` the `source_record_id` of every row your answer rests on. An answer
       read from a count or an aggregate cites `[]`.
    3. When the tools cannot answer, because no type or field holds what is asked, do not
       guess: answer with a gap naming why. `not_recorded`: the data does not record it.
       `unreadable`: you may not read it. `failed`: your reads failed.
    4. Reply with one JSON object and nothing else, with exactly the keys "answer", "refs"
       and "gap". An answer: {"answer": <value>, "refs": [<source_record_id>, ...], "gap": null}.
       A gap: {"answer": null, "refs": [], "gap": "<kind>"}. A value is a number, a string,
       a list of strings, or a list of objects for a table.
    """
  end

  defp describe(entry) do
    read = primary_read(entry)

    relations =
      case entry["relationships"] || [] do
        [] ->
          ""

        rels ->
          "; related: " <>
            Enum.map_join(rels, ", ", &"#{&1["name"]} (#{&1["type"]}, #{&1["destination"]})")
      end

    read_text = if read, do: "read with its `#{read["name"]}` action", else: "no read"
    "- #{entry["module"]}: #{read_text}#{relations}"
  end

  defp primary_read(entry) do
    Enum.find(entry["actions"] || [], &(&1["action_type"] == "read" and &1["primary"] == true))
  end

  defp module(name) when is_binary(name) do
    module = Module.safe_concat([name])
    if Code.ensure_loaded?(module), do: {:ok, module}, else: :error
  rescue
    ArgumentError -> :error
  end

  defp module(_name), do: :error
end
