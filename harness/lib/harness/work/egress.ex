defmodule Harness.Work.Egress do
  @moduledoc """
  Writes what the harness stated about an item out to every system the item
  is named in.

  This is the other half of the sync. The ingress lands what a system says;
  the egress carries what the harness says back. Two rules decide what goes:

    * **Only the attributes the policy says the harness owns** (`state`,
      `owner`, `kind`). A harness edit to a person's title is not written
      over their title in their system.
    * **Only where the harness's statement is the standing one.** If a
      person's or a source's statement won the fold, the held value is not
      the harness's to push.

  ## Each write is recorded, made, then read back

  `Harness.Work.Outbound` gets a row before the call, keyed by a delivery
  key derived from the exact statements being written, so a retry of one
  write is one row. The version the system reports afterwards is recorded on
  it, and that is what the ingress recognises the echo against when the
  system's own notification comes back.

  A write that fails leaves its row without a version. The harness's
  statement still stands on the item; the write can be made again.

  Nothing is written where the system has no state to write to: a canonical
  state the system's project has no column for is `unmapped_state`, never a
  guess.
  """

  alias Harness.Work.{Adapter, Fold, Intake, Item, Outbound, Policy, Ref}

  require Ash.Query

  @doc """
  Writes the harness's standing statements about `item` out.

  `changed` names the attributes a materialise just moved. Options:
  `:policy` (the survivorship policy the item was folded under).

  Returns `{:ok, results}`, one entry per reference of the item:
  `%{system:, status: :written | :skipped | :failed, version:, reason:}`.
  A reference whose system has no egress configured is `:skipped`.
  """
  @spec push(Item.t(), [String.t()], keyword()) :: {:ok, [map()]}
  def push(%Item{} = item, changed, opts \\ []) do
    policy = Keyword.get(opts, :policy, Policy.new([]))
    view = Fold.view(item, policy: policy)

    outgoing =
      for name <- changed,
          name in Policy.harness_owned(),
          view.provenance[name]["source"] == Policy.harness_source(),
          into: %{},
          do: {name, view.merged[name]}

    if outgoing == %{} do
      {:ok, []}
    else
      digest = digest_of(outgoing, view)
      {:ok, refs_of(item.id) |> Enum.map(&write(&1, outgoing, digest))}
    end
  end

  defp refs_of(item_id) do
    Ref
    |> Ash.Query.filter(item_id == ^item_id)
    |> Ash.read!(authorize?: false)
  end

  defp write(ref, outgoing, digest) do
    config = Intake.config(ref.system)[:egress]

    cond do
      Intake.adapter(ref.system) == {:error, :unknown_system} ->
        result(ref, :skipped, reason: :unknown_system)

      not is_map(config) ->
        result(ref, :skipped, reason: :no_egress_config)

      true ->
        {:ok, adapter} = Intake.adapter(ref.system)

        if Enum.any?(Adapter.writable(adapter), &Map.has_key?(outgoing, &1)),
          do: make_write(ref, adapter, config, outgoing, delivery_key(ref, digest)),
          else: result(ref, :skipped, reason: :nothing_writable)
    end
  end

  # The delivery key is per system, on purpose: two writes of one push are
  # two rows. Keyed on the statements alone they would collide, the second
  # upsert would return the first system's row, and its read-back version
  # would be recorded on it — the echo would then be recognised against the
  # wrong system's version, depending on reference order.
  defp delivery_key(ref, digest), do: "egress:" <> ref.system <> ":" <> digest

  defp make_write(ref, adapter, config, outgoing, delivery_key) do
    outbound =
      Ash.create!(
        Outbound,
        %{
          item_id: ref.item_id,
          system: ref.system,
          project: ref.project,
          external_id: ref.external_id,
          operation: operation(outgoing),
          delivery_key: delivery_key
        },
        action: :record,
        domain: Harness.Domain,
        authorize?: false
      )

    change = %{attributes: outgoing, delivery_key: delivery_key}

    case adapter.write(Harness.Work.plain(ref), change, config) do
      {:ok, %{version: version}} ->
        Ash.update!(outbound, %{source_version: version},
          action: :reconcile,
          domain: Harness.Domain,
          authorize?: false
        )

        result(ref, :written, version: version)

      {:error, reason} ->
        result(ref, :failed, reason: reason)
    end
  end

  defp operation(outgoing) do
    case Map.keys(outgoing) do
      ["state"] -> "state"
      _ -> "update"
    end
  end

  # One delivery key per set of statements: the assertions that stand behind
  # the values, so restating the same thing later is a new delivery and a
  # retry of this write is the same one.
  defp digest_of(outgoing, view) do
    ids =
      outgoing
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(&view.provenance[&1]["assertion_id"])

    ids
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp result(ref, status, extra) do
    Map.merge(
      %{system: ref.system, project: ref.project, external_id: ref.external_id, status: status},
      Map.new(extra)
    )
  end
end
