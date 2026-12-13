defmodule Harness.Induction.IR do
  @moduledoc """
  The contract one closed induction target implements.

  One module per target IR. The IR declares its own `Space`, the proposers
  that explore it and the scorer that costs them; it owns the only checker
  that can accept or refuse a candidate — a candidate is data, and the IR's
  own checker is the sandbox. `context/2` receives the whole run's options,
  so an IR reads its own options from it (recorded outcomes, for example).

  The red lines, in the IR's own words: nothing here induces against
  authorization, guards, grants or projectors; nothing adopts without a
  person recording the adoption; and while `calibrated?` is false the
  posterior's probabilities gate nothing.
  """

  @callback name() :: :laws | :judge_prompts | :failure_clusters | :coder_prompts
  @callback space() :: module()
  @callback proposers() :: [module()]
  @callback scorer() :: module()
  @callback context(optimise_cases :: [map()], opts :: keyword()) :: map()
  @callback actual(case :: map()) :: [term()]
  @callback normalise(prediction :: term()) :: [term()]
  @callback describe(candidate :: term()) :: map()
  @callback search_opts() :: keyword()

  @doc """
  Run the whole search for an IR over recorded cases and read back the
  proposed candidates, their evaluations and their assurance claims.
  """
  @spec propose(module(), [map()], keyword()) :: {:ok, map()} | {:error, term()}
  def propose(ir, cases, opts \\ []), do: Harness.Induction.Run.run(ir, cases, opts)
end
