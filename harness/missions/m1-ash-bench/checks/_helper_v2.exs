# Helpers for the v2 check scripts (f5 and later). The v1 helper stays untouched.
Code.require_file(Path.join(__DIR__, "_helper.exs"))

defmodule Check2 do
  @doc "Run `{label, fun}` steps; a step passes when its fun returns true. Returns the failing labels, with what raised."
  def failures(steps) do
    for {label, fun} <- steps, reduce: [] do
      acc ->
        try do
          if fun.() == true, do: acc, else: acc ++ [label]
        rescue
          e -> acc ++ ["#{label} (raised #{Exception.message(e) |> String.slice(0, 160)})"]
        end
    end
  end

  def report(id, steps) do
    bad = failures(steps)
    Check.report(id, bad == [], "failed: " <> Enum.join(bad, "; "))
  end

  def rows(sql, params \\ []), do: Harness.Repo.query!(sql, params).rows

  def table?(name), do: rows("select 1 from information_schema.tables where table_name = $1", [name]) != []

  def column(table, name) do
    case rows(
           "select data_type, column_default, is_nullable from information_schema.columns where table_name = $1 and column_name = $2",
           [table, name]
         ) do
      [[type, default, nullable]] -> %{type: type, default: default, nullable?: nullable == "YES"}
      _ -> nil
    end
  end

  def index_defs(table), do: rows("select indexdef from pg_indexes where tablename = $1", [table]) |> List.flatten()

  def foreign_keys(table) do
    rows(
      "select count(*) from information_schema.table_constraints where table_name = $1 and constraint_type = 'FOREIGN KEY'",
      [table]
    )
    |> hd()
    |> hd()
  end

  def count_notes(run_id) when is_nil(run_id),
    do: rows("select count(*) from notes where run_id is null") |> hd() |> hd()

  def count_notes(run_id),
    do: rows("select count(*) from notes where run_id = $1", [Ecto.UUID.dump!(run_id)]) |> hd() |> hd()

  def invalid?({:error, %Ash.Error.Invalid{}}), do: true
  def invalid?(_), do: false

  def forbidden?({:error, %Ash.Error.Forbidden{}}), do: true
  def forbidden?(_), do: false

  def auditor, do: %{id: "bench-auditor", type: :person, roles: ["auditor"]}
end
