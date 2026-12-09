defmodule Harness.Mission.Envelope do
  @moduledoc """
  The live budget envelope of a running mission (programme P6): the
  remaining wall-clock, token and step budgets, plus the repair counter
  (how many failed-step repair cycles have been spent).

  The mission runner checks the envelope around every step
  (claim -> settle -> model call -> effect). Exhaustion is a *stop
  condition*, not an error: the runner checkpoints the run and parks the
  mission with `state: "parked"` and the exhaustion reason, per the
  policy's failure block.

  Pure value semantics: `init/1` + `consume/2` return new structs; the
  runner (or its supervised process) holds the current one.
  """

  defstruct [
    :wall_ms,
    :tokens,
    :steps,
    :repairs,
    :wall_started_at,
    exhausted: nil
  ]

  @doc """
  Build an envelope from the contract budget + policy repair budget.
  `:wall_ms/:tokens/:steps` from the contract; `:repairs` from the
  policy (falls back to 3).
  """
  def init(%{budget: budget, policy: %{budgets: policy_budgets}}) do
    do_init(budget, policy_budgets)
  end

  def init(budget) when is_map(budget) do
    do_init(budget, %{repairs: 3})
  end

  defp do_init(budget, policy_budgets) do
    %__MODULE__{
      wall_ms: budget[:wall_ms] || 21_600_000,
      tokens: budget[:tokens] || 4_000_000,
      steps: budget[:steps] || 800,
      repairs: policy_budgets[:repairs] || 3,
      wall_started_at: DateTime.utc_now()
    }
  end

  @doc """
  Consume a step's usage. `usage` keys: `:tokens` (integer), `:wall_ms`
  (integer), `:repair` (boolean — a repair cycle was spent).

  Returns `{:ok, envelope}` or `{:exhausted, envelope, [reasons]}` where
  `reasons` is the non-empty list of `:wall` / `:tokens` / `:steps` /
  `:repairs` that hit zero. An exhausted envelope stays valid for
  reading (the `exhausted` field carries the reasons).
  """
  def consume(%__MODULE__{} = env, usage) when is_map(usage) do
    wall = env.wall_ms - usage[:wall_ms]
    tokens = env.tokens - usage[:tokens]
    steps = env.steps - 1
    repairs = if usage[:repair], do: env.repairs - 1, else: env.repairs

    reasons =
      []
      |> add_if(wall <= 0, :wall)
      |> add_if(tokens <= 0, :tokens)
      |> add_if(steps <= 0, :steps)
      |> add_if(repairs < 0, :repairs)

    next =
      %__MODULE__{
        env
        | wall_ms: max(wall, 0),
          tokens: max(tokens, 0),
          steps: max(steps, 0),
          repairs: max(repairs, 0),
          exhausted: if(reasons == [], do: env.exhausted, else: reasons)
      }

    if reasons == [], do: {:ok, next}, else: {:exhausted, next, reasons}
  end

  @doc "True once any budget hit zero."
  def exhausted?(%__MODULE__{exhausted: reasons}), do: reasons != nil

  defp add_if(acc, true, reason), do: [reason | acc]
  defp add_if(acc, false, _), do: acc
end
