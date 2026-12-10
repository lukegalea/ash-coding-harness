defmodule Harness.Induction.Laws.Space do
  @moduledoc """
  The kernel's view of the law-detector IR.

  Both callbacks the kernel calls unguarded are total: `canonical_key/1`
  accepts anything, `valid?/2` answers for anything. A candidate is refused,
  never crashed, when its tokens are outside the vocabulary or its law
  cannot project through the vendored validator.
  """

  @behaviour AshInduction.Space

  alias Harness.Induction.Laws

  @impl true
  def root(_ctx), do: %{kind: :line, all: [], none: [], window: nil}

  @impl true
  def canonical_key(c) when is_map(c) do
    {Map.get(c, :kind), c |> Map.get(:all, []) |> List.wrap() |> Enum.sort(),
     c |> Map.get(:none, []) |> List.wrap() |> Enum.sort(), Map.get(c, :window)}
  end

  def canonical_key(other), do: {:not_a_map, :erlang.phash2(other)}

  @impl true
  def complexity(c, _ctx) do
    all = c |> Map.get(:all, []) |> List.wrap() |> length()
    none = c |> Map.get(:none, []) |> List.wrap() |> length()
    all + none
  end

  @impl true
  def valid?(c, ctx) when is_map(c) do
    kind = Map.get(c, :kind)
    all = Map.get(c, :all, [])
    none = Map.get(c, :none, [])

    checklist? =
      kind in ctx.kinds and
        token_list?(all, ctx.tokens) and
        token_list?(none, ctx.tokens) and
        length(List.wrap(all)) + length(List.wrap(none)) <= ctx.max_atoms and
        window?(Map.get(c, :window), kind, ctx.windows) and
        (kind != :file or all != [])

    checklist? and projects?(c)
  end

  def valid?(_c, _ctx), do: false

  @impl true
  def evaluate(c, case, _ctx) do
    report =
      AshAgentTools.Laws.judge(case.source,
        extra_laws: [Laws.law(c)],
        laws: ["induced"],
        file: case.file,
        min_tier: :review
      )

    {:ok, report.violations |> Enum.map(& &1.line) |> Enum.uniq() |> Enum.sort()}
  end

  defp token_list?(value, tokens) when is_list(value),
    do: Enum.all?(value, &(&1 in tokens))

  defp token_list?(_value, _tokens), do: false

  defp window?(window, :window, windows), do: is_integer(window) and window in windows
  defp window?(window, _kind, _windows), do: window == nil

  defp projects?(c) do
    AshAgentTools.Laws.project_laws(extra_laws: [Laws.law(c)])
    true
  rescue
    ArgumentError -> false
  end
end
