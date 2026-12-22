defmodule Fixture.EvidenceCapTest do
  @moduledoc """
  The evidence re-run at the cap: every row of a 10,000-row answer read back through
  `AshAgent.Run.Toolset.run_read/3` as the asker, page by page, and the digest of the
  cited source keys compared with the digest of the same set read directly.

  The base's reads are paginated (at most 250 rows a page), so a read asked for more
  rows than that gets one page of 250 and says there is more: the re-run must page.
  """
  use Fixture.DataCase, async: false

  alias AshAgent.Run.Toolset
  alias Fixture.Library

  @moduletag loans: 10_000
  @moduletag timeout: 600_000

  test "10,000 rows re-read page by page give the same source-key digest", %{
    place: place,
    tenant: tenant
  } do
    %{toolset: toolset, context: context} = asker_in(place)
    tool = Toolset.lookup(toolset, "loan_read")

    first = read(tool, context, %{"input" => %{}, "limit" => 10_000})
    assert first["limit"] == 250
    assert first["has_more"]

    {micros, {keys, pages}} = :timer.tc(fn -> all_keys(tool, context, nil, [], 0) end)

    assert length(keys) == 10_000

    expected =
      [actor: system(), tenant: tenant]
      |> Library.list_loans!()
      |> Enum.flat_map(fn loan -> Enum.map(loan.origins, & &1["source_record_id"]) end)

    assert digest(keys) == digest(expected)

    ProbeLog.record("cap timing", %{
      rows: length(keys),
      pages: pages,
      page_size: 250,
      asked_limit: 10_000,
      returned_limit: first["limit"],
      milliseconds: div(micros, 1000),
      digest_matches: true,
      sha256: digest(keys)
    })
  end

  defp all_keys(tool, context, cursor, acc, pages) do
    arguments =
      %{"input" => %{}, "limit" => 250, "sort" => [%{"field" => "id", "direction" => "asc"}]}
      |> then(&if(cursor, do: Map.put(&1, "after", cursor), else: &1))

    page = read(tool, context, arguments)

    keys =
      for row <- page["results"], origin <- row["origins"], do: origin["source_record_id"]

    acc = [keys | acc]

    if page["has_more"],
      do: all_keys(tool, context, page["end_keyset"], acc, pages + 1),
      else: {acc |> Enum.reverse() |> List.flatten(), pages + 1}
  end

  defp read(tool, context, arguments),
    do: tool |> Toolset.run_read(%{arguments: arguments}, context) |> Jason.decode!()

  defp digest(keys) do
    keys
    |> Enum.sort()
    |> Enum.join("\n")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
