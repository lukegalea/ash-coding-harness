defmodule Harness.Execution.EditSet do
  @moduledoc """
  What a run has written, shaped for a reviewer of one of its pending writes: the
  `edits` section of `Harness.Execution.ReviewPacket`.

  The reading is the harness's own: `Harness.Edit.Set` folds the journal rows of the run's
  applied edits (a path, the digest it held before the run's first edit of it, the digest it
  held after the last). The rules that turn it into a section and a keyed digest are the
  package's (`AshAgent.ReviewPacket.EditSet`); this module only reads and hands over.

    * **Edits** are the files the set holds, one entry each, with the calls that touched it.
    * **Files** are the same files as the package shows a changed path, with whether the path
      is inside the run's mission write scope (`:unknown` when the run has none).
    * **Coverage** is `:complete` only when the journal can say every write. A call that may
      change files and leaves no digests (`shell`, `rewrite`, a catalog verb of the `effect`
      class) makes the set `file_edits_not_recorded`: the journal then holds the digests of
      what the edit tools wrote and nothing about what these wrote. An incomplete set has no
      digest.
    * **Digest** is the package's keyed digest (`Harness.Execution.DigestKey`) over each file's
      digests, before and after. It is the same whoever reads it.
    * **Footprint** names what the target declares it writes. Writes are not compared with it:
      the harness journals files, not records, so there are no record writes to compare.

  A run that has edited nothing has an empty, complete set, which has a digest like any other:
  "nothing written yet" is what an approval then binds.
  """

  alias AshAgent.ReviewPacket.EditSet, as: Core
  alias Harness.Action.Catalog
  alias Harness.Edit.Set
  alias Harness.Execution.DigestKey

  require Ash.Query

  # A call of these may change files and records no digest of them.
  @opaque_tools ["shell", "rewrite"]

  @type t :: Core.t()

  @doc """
  The edit set of `invocation`'s run, given the `target` it resolved to
  (`{:ok, %{resource:, action:}}` or an error).
  """
  @spec read(map(), term()) :: t()
  def read(%{run_id: nil}, target), do: Core.empty(Core.declared(target), [:no_correlation])

  def read(%{run_id: run_id} = invocation, target) do
    entries = Set.for_run(run_id)
    reasons = reasons(run_id)
    scope = scope_paths(run_id)

    %{
      edits: Enum.with_index(entries, 1) |> Enum.map(&edit/1),
      records: [],
      files: Enum.with_index(entries, 1) |> Enum.map(&file(&1, scope)),
      footprint: %{declared: Core.declared(target), undeclared: []},
      coverage: Core.coverage(reasons),
      digest: digest_of(seal(invocation, entries, reasons))
    }
  end

  @doc """
  The keyed digest of the run's edit set as it stands now: `{:ok, digest}`, or
  `{:incomplete, reasons}` when the journal cannot say every write or there is no key.
  """
  @spec current_digest(map()) :: {:ok, String.t()} | {:incomplete, [Core.reason()]}
  def current_digest(%{run_id: nil}), do: {:incomplete, [:no_correlation]}

  def current_digest(%{run_id: run_id} = invocation),
    do: seal(invocation, Set.for_run(run_id), reasons(run_id))

  defp seal(invocation, entries, reasons) do
    events =
      for entry <- entries,
          do: %{id: entry.path, hash: "#{entry.digest_before}>#{entry.digest_after}"}

    files = for entry <- entries, do: %{path: entry.path, digest: entry.digest_after}
    Core.seal(DigestKey.digest_key(invocation), events, files, reasons)
  end

  defp digest_of({:ok, digest}), do: digest
  defp digest_of({:incomplete, _reasons}), do: nil

  defp edit({entry, sequence}) do
    %{
      sequence: sequence,
      op: :edit,
      path: entry.path,
      digest_before: entry.digest_before,
      digest_after: entry.digest_after,
      calls: entry.calls
    }
  end

  defp file({entry, sequence}, scope) do
    Core.file(
      %{
        seq: sequence,
        path: entry.path,
        from_path: nil,
        change: if(is_nil(entry.digest_before), do: :created, else: :modified),
        additions: nil,
        deletions: nil,
        patch_digest: entry.digest_after,
        too_large: false
      },
      scope
    )
  end

  # --- what the journal cannot say -----------------------------------------------------

  defp reasons(run_id) do
    if Enum.any?(applied_calls(run_id), &opaque?/1), do: [:file_edits_not_recorded], else: []
  end

  defp applied_calls(run_id) do
    Harness.ToolCall
    |> Ash.Query.filter(
      run_id == ^run_id and status == :ok and tool in ["shell", "rewrite", "run"]
    )
    |> Ash.Query.select([:tool, :args])
    |> Ash.read!(authorize?: false)
  end

  defp opaque?(%{tool: tool}) when tool in @opaque_tools, do: true

  defp opaque?(%{tool: "run", args: %{"verb" => verb}}),
    do: Catalog.effect_class(verb) != :observation

  defp opaque?(%{tool: "run"}), do: true
  defp opaque?(_call), do: false

  # --- the run's write scope ----------------------------------------------------------

  defp scope_paths(run_id) do
    with {:ok, %{mission_id: mission_id}} when is_binary(mission_id) <-
           Ash.get(Harness.Execution.Run, run_id, authorize?: false),
         {:ok, %{write_scope: %{"paths" => paths}}} when is_list(paths) <-
           Ash.get(Harness.Execution.Mission, mission_id, authorize?: false) do
      paths
    else
      _no_scope -> nil
    end
  end
end
