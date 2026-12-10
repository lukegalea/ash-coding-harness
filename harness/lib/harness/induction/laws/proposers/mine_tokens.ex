defmodule Harness.Induction.Laws.Proposers.MineTokens do
  @moduledoc """
  Generation one: every single-token detector the vocabulary allows.

  One candidate per token per kind (`:line`, `:mount`, `:file`), and one per
  token per window for `:window`. Bounded by the vocabulary; `rng` passes
  through untouched because nothing here is random.
  """

  @behaviour AshInduction.Proposer

  @impl true
  def name, do: :mine_tokens

  @impl true
  def propose(_parents, _cases, ctx, rng) do
    candidates =
      for kind <- [:line, :mount, :file], token <- ctx.tokens do
        %{kind: kind, all: [token], none: [], window: nil}
      end ++
        for token <- ctx.tokens, window <- ctx.windows do
          %{kind: :window, all: [token], none: [], window: window}
        end

    {candidates, rng}
  end
end
