defmodule Fixture.Seed do
  @moduledoc """
  Deterministic sample data: raw rows landed under their source keys, then projected
  into the modelled types, each modelled row citing the landed row it came from.

  The same `seed` gives the same rows. The projection reads the landed payloads, as a
  builder's projection would; it does not reuse the generator's values.
  """

  alias Fixture.{Landing, Library}

  @source "toollib"
  @region "main"
  @categories ~w(drill saw ladder sander clamp)
  @branches ~w(NORTH SOUTH EAST)
  @members 300

  @doc """
  Lands and projects `tools` tools and `loans` loans into `tenant`.
  Returns the counts written.
  """
  @spec load(Ash.UUID.t(), keyword()) :: %{landed: integer(), tools: integer(), loans: integer()}
  def load(tenant, opts \\ []) do
    tools = Keyword.get(opts, :tools, 40)
    loans = Keyword.get(opts, :loans, 1_000)
    state = :rand.seed_s(:exsss, {Keyword.get(opts, :seed, 1), 7, 11})

    {raw_tools, state} = raw_tools(tools, state)
    {raw_loans, _state} = raw_loans(loans, tools, state)

    landed = land(raw_tools, "tools", tenant) + land(raw_loans, "loans", tenant)

    tool_ids = project_tools(raw_tools, tenant)
    project_loans(raw_loans, tool_ids, tenant)

    %{landed: landed, tools: tools, loans: loans}
  end

  @doc "The one-string form of a landed row's identity, as `origins` cite it."
  @spec source_key(String.t(), String.t(), String.t(), String.t()) :: String.t()
  def source_key(source, stream, external_id, region),
    do: "source=#{source};stream=#{stream};external_id=#{external_id};region=#{region}"

  # --- raw rows, as a source would send them --------------------------------

  defp raw_tools(count, state) do
    Enum.map_reduce(1..count//1, state, fn n, state ->
      {category, state} = pick(@categories, state)
      {branch, state} = pick(@branches, state)
      {days, state} = :rand.uniform_s(1_400, state)
      {cents, state} = :rand.uniform_s(90_000, state)

      row = %{
        "code" => "T" <> pad(n, 4),
        "name" => "#{category} #{n}",
        "category" => category,
        "branch" => branch,
        "acquired" => Date.to_iso8601(Date.add(~D[2020-01-01], days)),
        "value" => cents_to_string(cents + 1_000),
        "service_note" => "inspected #{rem(days, 12) + 1} times"
      }

      {row, state}
    end)
  end

  defp raw_loans(count, tools, state) do
    Enum.map_reduce(1..count//1, state, fn n, state ->
      {tool, state} = :rand.uniform_s(tools, state)
      {member, state} = :rand.uniform_s(@members, state)
      {start, state} = :rand.uniform_s(700, state)
      {kept, state} = :rand.uniform_s(21, state)
      {open, state} = :rand.uniform_s(20, state)
      {fee, state} = :rand.uniform_s(500, state)
      loaned = Date.add(~D[2024-01-01], start)

      row = %{
        "ref" => "L" <> pad(n, 6),
        "tool" => "T" <> pad(tool, 4),
        "member" => "M" <> pad(member, 4),
        "loaned" => Date.to_iso8601(loaned),
        "due" => Date.to_iso8601(Date.add(loaned, 14)),
        "returned" => if(open == 1, do: nil, else: Date.to_iso8601(Date.add(loaned, kept))),
        "fee" => cents_to_string(fee - 1)
      }

      {row, state}
    end)
  end

  # --- landing -------------------------------------------------------------

  defp land(rows, stream, tenant) do
    rows
    |> Enum.map(fn row ->
      %{
        source: @source,
        stream: stream,
        external_id: external_id(stream, row),
        region: @region,
        payload: row
      }
    end)
    |> Landing.land!(actor: actor(), tenant: tenant, bulk_options: bulk())
    |> success!()

    length(rows)
  end

  # --- projection, from the landed payloads ----------------------------------

  defp project_tools(rows, tenant) do
    rows
    |> Enum.map(fn row ->
      %{
        code: row["code"],
        name: row["name"],
        category: row["category"],
        branch_code: row["branch"],
        acquired_on: Date.from_iso8601!(row["acquired"]),
        replacement_value: Decimal.new(row["value"]),
        service_note: row["service_note"],
        origins: [origin("tools", row)]
      }
    end)
    |> Library.project_tool!(
      actor: actor(),
      tenant: tenant,
      bulk_options: Keyword.put(bulk(), :return_records?, true)
    )
    |> success!()
    |> then(fn result -> Map.new(result.records, &{&1.code, &1.id}) end)
  end

  defp project_loans(rows, tool_ids, tenant) do
    rows
    |> Enum.map(fn row ->
      %{
        loan_ref: row["ref"],
        tool_id: Map.fetch!(tool_ids, row["tool"]),
        member_code: row["member"],
        loaned_on: Date.from_iso8601!(row["loaned"]),
        due_on: Date.from_iso8601!(row["due"]),
        returned_on: row["returned"] && Date.from_iso8601!(row["returned"]),
        fee: Decimal.new(row["fee"]),
        origins: [origin("loans", row)]
      }
    end)
    |> Library.project_loan!(actor: actor(), tenant: tenant, bulk_options: bulk())
    |> success!()
  end

  defp origin(stream, row) do
    %{
      "source_record_id" => source_key(@source, stream, external_id(stream, row), @region),
      "projector" => "fixture.seed",
      "source" => @source
    }
  end

  defp external_id("tools", row), do: row["code"]
  defp external_id("loans", row), do: row["ref"]

  defp success!(%Ash.BulkResult{status: :success} = result), do: result

  defp success!(%Ash.BulkResult{errors: errors}),
    do: raise("the fixture's sample data did not load: #{inspect(errors)}")

  defp bulk, do: [batch_size: 1_000, return_errors?: true, stop_on_error?: true]

  defp actor, do: Fixture.SystemActor.seed()

  defp pick(list, state) do
    {i, state} = :rand.uniform_s(length(list), state)
    {Enum.at(list, i - 1), state}
  end

  defp pad(n, width), do: n |> Integer.to_string() |> String.pad_leading(width, "0")

  defp cents_to_string(cents),
    do:
      "#{div(cents, 100)}.#{cents |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")}"
end
