defmodule Harness.Execution.ReviewPacket do
  @moduledoc """
  What a reviewer is shown about a write that waits for approval: an invocation of the run's
  tool call, read from the harness's own records.

  The rules that turn facts into sections are the package's (`AshAgent.ReviewPacket`); the
  reading is this module's. It reads the invocation, its stored arguments, the run's edit set
  (`Harness.Execution.EditSet`) and the run, and hands each to the package. Nothing here
  decides what a section says.

    * **target**: the action that would run and what its effects declaration says.
    * **reason**: why the request was made, in the requester's own words. A claim to check,
      never a fact; render it as escaped text.
    * **arguments**: named and typed by the target's input schema; a sensitive input is
      `:sensitive`.
    * **edits**: the files the run changed so far, each with the digests either side, and the
      keyed digest of the set (`nil` when the journal cannot say every write).
    * **digest**: the digest the approval binds.
    * **currency**: whether the approval would still bind the request now: `{:current, nil}`,
      `{:stale, reason}`, `{:decided, status}` or `{:unknown, why}`.
    * **evidence**: the run the request belongs to, cited when it can be read.

  The harness has no decision records, approval tasks, escalations or information requests, so
  the package's `decisions`, `due`, `escalation` and `questions` sections are not offered
  (`sections/0`). The edit set's digest is not bound by the approval: the invocation has no
  column for it, so a file that changes after the packet is shown is not a staleness reason
  here.

  A request the reader may not read gives `:unreadable` for each section, never an empty or a
  current one.
  """

  alias AshAgent.Invocation.{Approval, Executor, Target}
  alias AshAgent.ReviewPacket, as: Core
  alias Harness.Execution.{EditSet, Invocation}

  @sections [:target, :reason, :arguments, :edits, :digest, :currency, :evidence]

  @doc "The packet's sections, in the order a reviewer reads them."
  @spec sections() :: [atom()]
  def sections, do: @sections

  @doc """
  The packet for the invocation `id`, read with `opts` (`:actor`): each section under its name,
  and the invocation as `:invocation`. `nil` for an invocation that is not waiting for approval.
  """
  @spec build(String.t(), keyword(), [atom()]) :: map() | nil
  def build(id, opts \\ [], sections \\ @sections) do
    case Ash.get(Invocation, id, Keyword.take(opts, [:actor, :tenant, :authorize?])) do
      {:ok, %{status: status} = invocation} when status in [:awaiting_approval, :request_info] ->
        sections
        |> Map.new(&{&1, section(&1, invocation, opts)})
        |> Map.put(:invocation, invocation)

      {:ok, _decided_or_running} ->
        nil

      {:error, _not_found_or_forbidden} ->
        sections
        |> Map.new(&{&1, Core.unreadable(&1, %{due_at: nil})})
        |> Map.put(:invocation, nil)
    end
  end

  defp section(:target, invocation, _opts),
    do: Core.target(invocation, Target.resolve(invocation.target))

  defp section(:reason, invocation, _opts), do: invocation.reason
  defp section(:digest, invocation, _opts), do: invocation.approval_digest
  defp section(:currency, invocation, _opts), do: currency(invocation)
  defp section(:arguments, invocation, opts), do: arguments(invocation, opts)

  defp section(:edits, invocation, _opts),
    do: EditSet.read(invocation, Target.resolve(invocation.target))

  defp section(:evidence, invocation, _opts), do: evidence(invocation)

  @doc """
  Whether the approval `invocation` waits for would still bind it now: `{:current, nil}`,
  `{:stale, reason}`, `{:decided, status}` or `{:unknown, why}`.
  """
  @spec currency(map() | nil) :: {:current | :stale | :decided | :unknown, term()}
  def currency(invocation), do: Core.currency(invocation, &Approval.stale_reason(&1, []))

  defp arguments(invocation, opts) do
    case Target.resolve(invocation.target) do
      {:ok, %{resource: resource, action: action}} ->
        invocation |> Executor.stored_args(opts) |> Core.arguments(resource, action)

      {:error, _unresolvable} ->
        :unreadable
    end
  rescue
    _cannot_open -> :unreadable
  end

  # The only source is the run's own journal: the request is tied to its run, and the run is
  # cited when it can be read.
  defp evidence(%{run_id: nil} = invocation),
    do: Core.evidence(invocation, {:ok, [], [%{source: :journal, status: :complete}]}, [:journal])

  defp evidence(%{run_id: run_id} = invocation) do
    trace =
      case Ash.get(Harness.Execution.Run, run_id, authorize?: false) do
        {:ok, run} ->
          {:ok, [%{kind: :run, source: :journal, source_ref: "run:#{run.id}"}],
           [%{source: :journal, status: :complete}]}

        {:error, _unread} ->
          {:unknown, :unread}
      end

    Core.evidence(invocation, trace, [:journal])
  end
end
