defmodule Harness.Model.Stall do
  @moduledoc """
  How long a model call may stall before `Harness.AI.GuardedReqLLM` asks again, and the step lease that
  leaves room for it. Pure: `config/runtime.exs` calls it with the resolved selection, the
  registry entries and the environment; tests drive it the same way.

  The limit is per model. A registry entry (`config/models.exs`) may carry

    * `stall_limit_ms` (cloud): the whole-attempt limit (`stall: :total`), derived from the model's journal by
      `scripts/stall-limit.sh` (rule in `models.exs`). No field means no usable journal: `#{60_000}` ms.
    * `stall_idle_ms` (local): the inactivity limit (`stall: :idle`): a stream that is still reasoning is
      never cut, silence is.

  `HARNESS_STREAM_STALL_MS` overrides either ("0" = no limit).

  The lease follows from the limit. Every attempt of a call must end inside the step's lease (else the vendor
  claims the step again, `Harness.Execution.StepLease`), and the last attempt must have room for a call longer
  than any limited one, so a cloud lease is `(attempts + 1) * limit + 30 s`, never under the vendor's 300 s. The
  local model's is 30 minutes (the longest call that can finish: 32,768 tokens at 27 tok/s is 20 minutes).
  `HARNESS_STEP_LEASE_MS` overrides it.
  """

  @default_stall_ms 60_000
  @local_idle_ms 480_000
  @local_lease_ms 1_800_000
  @vendor_lease_ms 300_000
  # Claiming a step, rebuilding the conversation and holding the budget happen between the claim and the first
  # request: no call is planned to run into the last 30 s of its lease (`GuardedReqLLM` uses the same number).
  @lease_margin_ms 30_000

  @type policy :: %{stall_ms: pos_integer() | nil, stall: :total | :idle, attempts: pos_integer()}

  @doc "The lease margin, in ms: what `GuardedReqLLM` keeps free at the end of the step's lease."
  @spec lease_margin_ms() :: pos_integer()
  def lease_margin_ms, do: @lease_margin_ms

  @doc """
  The stall policy for a run: `selection` is the resolved `Harness.Model.Select.Selection` (or nil), `local?` says
  the model is the local fleet's, `entries` the registry, `env` the environment.
  """
  @spec policy(struct() | nil, boolean(), map(), map()) :: policy()
  def policy(selection, local?, entries, env) do
    base =
      if local? do
        %{
          stall_ms: local_idle_ms(entries),
          stall: :idle,
          attempts: 2
        }
      else
        %{
          stall_ms: (selection && selection.stall_limit_ms) || @default_stall_ms,
          stall: :total,
          attempts: 3
        }
      end

    case env["HARNESS_STREAM_STALL_MS"] do
      nil -> base
      "" -> base
      value -> %{base | stall_ms: positive(value)}
    end
  end

  # The local entry is found by what it is (`cloud?: false`), not by its key: a registry
  # names its local model whatever it likes.
  defp local_idle_ms(entries) do
    entries
    |> Map.values()
    |> Enum.find_value(fn entry -> entry[:cloud?] == false && entry[:stall_idle_ms] end) ||
      @local_idle_ms
  end

  @doc "The step lease, in ms, for `policy` (`HARNESS_STEP_LEASE_MS` overrides)."
  @spec step_lease_ms(policy(), boolean(), map()) :: pos_integer()
  def step_lease_ms(policy, local?, env) do
    case env["HARNESS_STEP_LEASE_MS"] do
      value when value not in [nil, ""] -> String.to_integer(value)
      _ -> default_lease(policy, local?)
    end
  end

  defp default_lease(_policy, true), do: @local_lease_ms
  defp default_lease(%{stall_ms: nil}, false), do: @vendor_lease_ms

  defp default_lease(%{stall_ms: ms, attempts: attempts}, false),
    do: max(@vendor_lease_ms, (attempts + 1) * ms + @lease_margin_ms)

  defp positive(value) do
    case String.to_integer(value) do
      ms when ms > 0 -> ms
      _off -> nil
    end
  end
end
