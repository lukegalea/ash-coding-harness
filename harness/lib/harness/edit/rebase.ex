defmodule Harness.Edit.Rebase do
  @moduledoc """
  When may an `apply_edit` call that carries a stale digest be applied to the
  file as it stands now? Pure: no
  file, no process; `Harness.Tools.Kit` supplies the file's current text and
  the run's applied-edit records (`Harness.Edit.PathLedger`).

  The digest guard is a hard gate against lost updates and stays one. In the
  12-10..12 journals 26 of 38 stale refusals were *siblings*: several edits
  of one file sent in one model turn, each carrying the digest of the one
  read the model had. The first edit moves the digest, so every later one is
  refused, and the model could not have held a digest that did not exist yet.
  A call is rebased ONLY when all of these hold, otherwise the refusal
  stands (with its fresh-digest text):

    * **(a) the digest is a sibling's.** It equals the digest before an edit
      that this same run applied successfully to this same path in this same
      step. A step is the model turn whose message made the call: the
      turn's tool calls are one batch, the stepper waits for all of them
      before the next model turn, so a call of the NEXT turn has seen the
      earlier edit's new digest in its context and is not a sibling (the
      refusal text hands it that digest again). Failed edits write nothing
      and leave no record.
    * **(b) the siblings are the only change.** The file's current digest is
      the last sibling's digest after, reached link by link: each record's
      `before` is the previous record's `after`. Chains follow siblings
      applied in any order; a link missing between them (a format run, a
      shell edit, another run, an edit in another step) breaks the chain.
    * **(c) the selector still resolves, and does not overlap.** `old_text`
      occurs exactly once in the current text (and `replace_all` is not
      asked for) and is not contained in, nor contains, any text a sibling
      replaced or wrote. A symbol, heading or pointer is rebased only over
      siblings that edited a *different* symbol, heading or pointer of the
      same kind (no equal name, no name that is a prefix of the other);
      whether it exists is left to the mechanism, which refuses it unwritten
      and the kit then restores the original refusal.

  `decide/5` returns `{:rebase, %{digest: current, over: [call ids]}}` or
  `{:refuse, reason}`; the reason names the first rule that failed and is
  for tests and telemetry only (the model reads the standard stale refusal).
  """

  alias AshAgentTools.Kit

  @typedoc "The call being decided: its run, its model turn and its own id."
  @type call :: %{run: String.t(), step: integer(), id: String.t()}

  @typedoc """
  What an applied edit left in `Harness.Edit.PathLedger`: who applied it, the
  file's digest before and after, and the selector it edited.
  """
  @type applied :: %{
          run: String.t(),
          step: integer(),
          call: String.t(),
          before: String.t(),
          after: String.t(),
          selector: selector()
        }

  @type selector ::
          {:text, old :: String.t(), new :: String.t()}
          | {:symbol | :heading | :pointer, String.t()}

  @type reason ::
          :no_call
          | :no_digest
          | :unexplained
          | :chain_broken
          | :replace_all
          | :selector_not_found
          | :selector_ambiguous
          | :overlap
          | :mixed_selectors

  @doc """
  The selector an applied edit is recorded under, from the router's
  mechanism and the tool arguments it picked.
  """
  @spec selector(atom(), map()) :: selector()
  def selector(:text, args), do: {:text, args["old_text"], args["new_text"] || ""}
  def selector(:symbol, args), do: {:symbol, args["symbol"]}
  def selector(:section, args), do: {:heading, args["heading"]}

  def selector(:json, %{"operations" => [%{"pointer" => pointer} | _]}),
    do: {:pointer, pointer}

  @doc """
  Decides one stale call. `mechanism` and `args` are the router's pick
  (`Harness.Edit.Route.pick/1`), `current` the file's text now, `records` the
  path's applied-edit records, oldest first.
  """
  @spec decide(atom(), map(), call() | nil, String.t(), [applied()]) ::
          {:rebase, %{digest: String.t(), over: [String.t()]}} | {:refuse, reason()}
  def decide(mechanism, args, call, current, records) when is_binary(current) do
    digest = args["digest"]
    now = Kit.digest(current)

    with :ok <- check_call(call),
         :ok <- check_digest(digest),
         {:ok, chain} <- chain(records, call, digest, now),
         :ok <- resolves(mechanism, args, current),
         :ok <- disjoint(selector(mechanism, args), chain) do
      {:rebase, %{digest: now, over: Enum.map(chain, & &1.call)}}
    else
      {:refuse, _} = refusal -> refusal
    end
  end

  defp check_call(%{run: run, step: step, id: id})
       when is_binary(run) and is_integer(step) and is_binary(id),
       do: :ok

  defp check_call(_), do: {:refuse, :no_call}

  defp check_digest(digest) when is_binary(digest) and digest != "", do: :ok
  defp check_digest(_), do: {:refuse, :no_digest}

  # (a) and (b): the records from the first edit this call's digest precedes
  # up to the newest one, all of this call's run and step, each following the
  # last, ending at the file's digest now.
  defp chain(records, call, digest, now) do
    case Enum.drop_while(records, &(not sibling_start?(&1, call, digest))) do
      [] ->
        {:refuse, :unexplained}

      [_ | _] = suffix ->
        if Enum.all?(suffix, &same_turn?(&1, call)) and linked?(suffix) and
             List.last(suffix).after == now,
           do: {:ok, suffix},
           else: {:refuse, :chain_broken}
    end
  end

  defp sibling_start?(record, call, digest),
    do: same_turn?(record, call) and record.before == digest

  defp same_turn?(record, call), do: record.run == call.run and record.step == call.step

  defp linked?(suffix),
    do:
      suffix
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.all?(fn [a, b] -> a.after == b.before end)

  # (c), the part that needs the text: an in-line replace must still match
  # exactly once. A structured selector is resolved by its mechanism.
  defp resolves(:text, %{"replace_all" => true}, _current), do: {:refuse, :replace_all}

  defp resolves(:text, args, current) do
    case args["old_text"] do
      old when is_binary(old) and old != "" ->
        case :binary.matches(current, old) do
          [_one] -> :ok
          [] -> {:refuse, :selector_not_found}
          _many -> {:refuse, :selector_ambiguous}
        end

      _ ->
        {:refuse, :selector_not_found}
    end
  end

  defp resolves(_structured, _args, _current), do: :ok

  # (c), the part about the siblings: the edits must not be about the same
  # text or the same place.
  defp disjoint({:text, old, _new}, chain) do
    texts = for %{selector: {:text, o, n}} <- chain, t <- [o, n], t != "", do: t

    if Enum.any?(texts, &(String.contains?(&1, old) or String.contains?(old, &1))),
      do: {:refuse, :overlap},
      else: :ok
  end

  defp disjoint({kind, name}, chain) do
    Enum.reduce_while(chain, :ok, fn
      %{selector: {^kind, other}}, :ok ->
        if overlapping?(name, other), do: {:halt, {:refuse, :overlap}}, else: {:cont, :ok}

      _other_kind, :ok ->
        {:halt, {:refuse, :mixed_selectors}}
    end)
  end

  defp overlapping?(a, b), do: String.starts_with?(a, b) or String.starts_with?(b, a)
end
