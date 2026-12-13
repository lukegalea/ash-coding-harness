defmodule Harness.Bench.CallLevel.Refusals do
  @moduledoc """
  The census of the command catalog's contract refusals (`run_contract:` results of the journaled
  `run` calls), and the replay of each recorded refusal through the argument-alias layer
  (`Harness.Action.Catalog.normalize/2`). Pure over the journal's `run` rows.

  The classes, by the refusal's own text:

    * `:unknown_verb` — the verb is not in the catalog;
    * `:missing_required` — a required argument is absent;
    * `:near_miss_name` — an argument the verb does not take, but whose name is a real argument's
      singular or plural (`path` for `paths`), or one the verb's declaration lists as an alias
      (`limit` for `count`): the model's intent is legible, only the spelling is off;
    * `:foreign_param` — an argument the verb does not take and no real argument is near
      (`env` on `mix.eval`): nothing to rename it to;
    * `:wrong_type` — a value outside its declared type, range or allowed set;
    * `:path_rule` — a path outside the catalog's lexical rules (app-relative, globbed, `..`);
    * `:policy` — the lane or a scope gate (a reserved verb, a protected path);
    * `:fence` — the composed command met the shell fence (`not_allowed:` / `shell_syntax:`);
    * `:other`.

  `now_ok?` replays the recorded declaration through `normalize` → `validate` → `authorize` (no
  mission scope): true means the call would have passed the contract on the first try, by
  construction. It says nothing about what the command then does.
  """

  alias Harness.Action.Catalog
  alias Harness.Loop.ResultShape

  @type row :: %{required(:args) => String.t() | nil, required(:result) => String.t() | nil}

  @doc """
  The census of `run` rows: every row that is a contract refusal (or any `ok: false`) classified.
  Returns `%{calls, refused, by_class, by_param, now_ok, rows}`; `rows` carry the verb, params, the
  class, the unknown argument, and `now_ok?`.
  """
  @spec census([row()]) :: map()
  def census(rows) do
    refused =
      for row <- rows,
          body = ResultShape.body(row.result),
          body != nil and body["ok"] == false,
          args = decode(row.args),
          is_binary(body["error"]) do
        verb = args["verb"]
        params = args["params"]
        class = classify(verb, params, body["error"])
        unknown = unknown_param(body["error"])

        %{
          verb: verb,
          params: params,
          error: body["error"],
          class: class,
          unknown: unknown,
          now_ok?: String.starts_with?(body["error"], "run_contract:") and now_ok?(verb, params)
        }
      end

    %{
      calls: length(rows),
      refused: length(refused),
      contract_refused: Enum.count(refused, &String.starts_with?(&1.error, "run_contract:")),
      by_class: Enum.frequencies_by(refused, & &1.class),
      by_param:
        refused
        |> Enum.filter(& &1.unknown)
        |> Enum.frequencies_by(&{&1.verb, &1.unknown, &1.class, &1.now_ok?}),
      now_ok: Enum.count(refused, & &1.now_ok?),
      rows: refused
    }
  end

  @doc "The class of one refusal (see the moduledoc)."
  @spec classify(term(), term(), String.t()) :: atom()
  def classify(verb, _params, error) do
    cond do
      not String.starts_with?(error, "run_contract:") ->
        if String.starts_with?(error, ["not_allowed:", "shell_syntax:"]), do: :fence, else: :other

      error =~ ~r/\Arun_contract: unknown verb/ ->
        :unknown_verb

      error =~ ~r/ takes no "/ ->
        if near_miss?(verb, unknown_param(error)), do: :near_miss_name, else: :foreign_param

      error =~ ~r/ needs "/ ->
        :missing_required

      error =~ ~r/reserved lane|outside the mission|repository or harness state/ ->
        :policy

      error =~
          ~r/workspace-root-relative|no globs|no "\.\."|line suffix|mix\.exs|non-empty strings|root-relative/ ->
        :path_rule

      error =~ ~r/must be|names at least one path|paths are strings|params must be/ ->
        :wrong_type

      true ->
        :other
    end
  end

  @doc "The argument name a `takes no \"x\"` refusal names, or nil."
  @spec unknown_param(String.t()) :: String.t() | nil
  def unknown_param(error) do
    case Regex.run(~r/ takes no "([^"]+)"/, error) do
      [_, name] -> name
      _ -> nil
    end
  end

  # `name` is a near miss when it is the singular or plural of a real argument, or a declared alias.
  defp near_miss?(verb, name) when is_binary(verb) and is_binary(name) do
    case Catalog.fetch(verb) do
      {:ok, decl} ->
        args = Map.keys(decl.args)

        Map.has_key?(decl.aliases, name) or (name <> "s") in args or
          (String.ends_with?(name, "s") and String.trim_trailing(name, "s") in args)

      _ ->
        false
    end
  end

  defp near_miss?(_verb, _name), do: false

  @doc """
  Whether the recorded declaration passes the contract now: the verb exists, the declared aliases
  apply, the params validate, and the policy gate (no mission scope) admits them.
  """
  @spec now_ok?(term(), term()) :: boolean()
  def now_ok?(verb, params) do
    with {:ok, decl} <- Catalog.fetch(verb),
         {params, _applied} = Catalog.normalize(decl, params || %{}),
         {:ok, clean} <- Catalog.validate(decl, params),
         :ok <- Catalog.authorize(decl, clean, nil) do
      true
    else
      _ -> false
    end
  end

  @doc "The census as text."
  @spec format(map()) :: String.t()
  def format(c) do
    classes =
      c.by_class
      |> Enum.sort_by(fn {class, n} -> {-n, class} end)
      |> Enum.map_join("\n", fn {class, n} ->
        "  #{String.pad_trailing(to_string(class), 18)} #{n}"
      end)

    params =
      c.by_param
      |> Enum.sort_by(fn {key, n} -> {-n, key} end)
      |> Enum.map_join("\n", fn {{verb, param, class, ok?}, n} ->
        "  #{String.pad_leading(Integer.to_string(n), 3)}  #{String.pad_trailing(verb || "?", 12)} #{String.pad_trailing(inspect(param), 16)} #{String.pad_trailing(to_string(class), 15)} #{if ok?, do: "passes now", else: "still refused"}"
      end)

    """
    == run refusals: #{c.refused} refused of #{c.calls} run calls (#{c.contract_refused} run_contract); #{c.now_ok} would pass the contract first try now
    by class:
    #{classes}
    unknown arguments (count, verb, argument, class, now):
    #{params}\
    """
  end

  defp decode(nil), do: %{}

  defp decode(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end
end
