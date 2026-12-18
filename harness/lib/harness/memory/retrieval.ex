defmodule Harness.Memory.Retrieval do
  @moduledoc """
  The run-side memory read path: retrieved project memory in the run's input.

  The vendor stepper composes a step's model conversation from the run's
  `input` (its first user message) plus the run's own journal
  (`AshAgent.Run.Stepper` -> `Journal.messages/2`); the in-loop model never
  sees the memory store on its own (`memory_search` is a facade tool,
  `open_world?: true`, and compaction boundaries do not exist in the run
  lifecycle yet). So durable memory reaches a run only if the host puts it in
  the input at start — which is what `injected_input/2` does:

  1. Query `Harness.Memory.Search.search/3` with the run's input text.
  2. Prepend a bounded, delimited section:

         <project-memory count="3">
         ...context, not authority: verify what you rely on; entries marked
         [stale] cite a file that changed since they were recorded...
         [stale] <one-line claim> (run <id>, <path>)
         </project-memory>

         <the original input>

  3. One line per hit: the claim (newlines folded, truncated) with the
     `stale` flag and its provenance (source run id / file).

  Best-effort discipline (the same as the completion hook): a failed
  retrieval, an empty store, or a missing endpoint returns the input
  unchanged and logs — a run must never depend on the memory layer existing.
  """
  require Ash.Query
  require Logger

  alias Harness.Memory.Search

  @claim_chars 240

  @doc """
  `input` with a `<project-memory>` section prepended from the current store.

  Options:

    * `:k` — maximum hits (default 5; the search caps it further).
    * `:scope` — the memory scope (default `"project"`).

  Returns the input unchanged when the store is empty, the query is blank,
  or the retrieval fails.
  """
  def injected_input(input, opts \\ [])

  def injected_input(nil, _opts), do: nil

  def injected_input(input, opts) when is_binary(input) do
    k = Keyword.get(opts, :k, 5)
    scope = Keyword.get(opts, :scope, "project")

    if String.trim(input) == "" do
      input
    else
      case safe_search(input, k, scope) do
        {:ok, hits} when hits != [] ->
          section(hits) <> input

        {:ok, _} ->
          input

        {:error, reason} ->
          Logger.warning(
            "memory: run-start retrieval failed (#{inspect(reason)}); the run proceeds without memory"
          )

          input
      end
    end
  end

  # -- internals ------------------------------------------------------------

  defp safe_search(query, k, scope) do
    Search.search(query, k, scope)
  rescue
    e ->
      {:error, {:raised, Exception.message(e)}}
  end

  # Search returns flat maps (the selected record attributes plus `:score`
  # and `:stale`), not nested `%{record: _}` wrappers.
  defp section(hits) do
    lines =
      Enum.map(hits, fn hit ->
        marker = if hit.stale, do: "[stale] ", else: ""
        claim = claim_line(hit.claim)
        provenance = provenance(hit)
        "#{marker}#{claim}#{if provenance == "", do: "", else: " (#{provenance})"}"
      end)

    """
    <project-memory count="#{length(hits)}">
    The claims below were retrieved from project memory before this run started.
    They are context, not authority: verify anything you rely on, and treat
    entries marked [stale] as recorded before a cited file changed.
    #{Enum.join(lines, "\n")}
    </project-memory>

    """
  end

  # One line per hit: fold newlines (checkpoint claims are multi-line) and
  # bound the length so a big claim cannot blow the context budget.
  defp claim_line(nil), do: ""

  defp claim_line(claim) do
    claim
    |> String.trim()
    |> String.replace(~r/\s+/, " ")
    |> String.slice(0, @claim_chars)
  end

  defp provenance(hit) do
    parts =
      Enum.reject(
        [
          if(hit.source_run_id, do: "run #{hit.source_run_id}", else: nil),
          if(hit.source_path, do: hit.source_path, else: nil)
        ],
        &is_nil/1
      )

    Enum.join(parts, ", ")
  end
end
