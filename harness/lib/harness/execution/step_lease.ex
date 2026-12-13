defmodule Harness.Execution.StepLease do
  @moduledoc """
  How long a step's lease lasts: the one number that decides whether a model call that is
  still decoding gets asked again.

  The vendor's `claim_step` takes a lease of `lease_for` milliseconds (default 300 000) and
  its `:recover` sweep queues a `running` run again once the lease has expired. A step does
  not renew it while its model call streams, and `AshAgent.Run.Stepper.step/3` passes no
  claim option, so a call that decodes for longer than the lease is claimed a second time
  while the first stream is still running: two live model calls for one step, and the first
  one's answer is thrown away when it finishes (`record_step` is fenced on the lease epoch,
  so the last claim's answer is the one journaled, exactly once). The local 27B
  thinks for up to ~16 minutes in a turn (25,520 output tokens at 27 tok/s), so on the local
  model that happened to 8 steps of one draw (12 extra calls, 4,659 s of duplicated decode).

  Neither the vendor's pin nor its main has a host option for this (`lease_for/2` is the
  done-condition's lease, not the model call's), so the host sets the argument itself: this
  module is a resource-level change on `Harness.Execution.Run`, scoped to `:claim_step`,
  that replaces the argument's default with `ms/0`. Nothing in the vendor is touched.

  `ms/0` is `config :harness, #{inspect(__MODULE__)}, ms:`: `config/runtime.exs` sets it
  from the model class (the local 27B: 30 minutes; a cloud model: the vendor's 300 s), and
  `HARNESS_STEP_LEASE_MS` overrides it. `Harness.AI.GuardedReqLLM` reads the same number to
  keep every attempt of a call inside the lease.
  """
  use Ash.Resource.Change

  @vendor_default_ms 300_000

  @doc "The lease, in milliseconds, a claim takes (the vendor's 300 000 when nothing is configured)."
  @spec ms() :: pos_integer()
  def ms,
    do: :harness |> Application.get_env(__MODULE__, []) |> Keyword.get(:ms, @vendor_default_ms)

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.set_argument(changeset, :lease_for, ms())

  # The change sits on the resource for every update action (the `where` picks
  # `:claim_step`); being atomic-capable keeps the others' atomic upgrade intact.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
