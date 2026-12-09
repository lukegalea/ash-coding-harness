# Shared helpers for the m1-ash-bench check scripts (plan A1). Each check
# `Code.require_file`s this, then runs under `mix run` with the scratch
# check database already migrated (PGDATABASE=harness_chk_<ticket>).

defmodule Check do
  def owner, do: Harness.Execution.Identity.owner_actor()

  def stranger, do: %{id: "bench-stranger", type: :person, roles: []}

  def attr(name), do: safe(fn -> Ash.Resource.Info.attribute(Harness.Note, name) end)
  def action(name), do: safe(fn -> Ash.Resource.Info.action(Harness.Note, name) end)
  def calc(name), do: safe(fn -> Ash.Resource.Info.calculation(Harness.Note, name) end)

  @doc "Whether an attribute's type is `expected` (`:integer`): Ash resolves the short name to a module."
  def type?(%{type: type}, expected), do: Ash.Type.get_type(type) == Ash.Type.get_type(expected)
  def type?(_, _), do: false

  def arg(action_name, arg_name) do
    case action(action_name) do
      nil -> nil
      act -> Enum.find(act.arguments || [], &(&1.name == arg_name))
    end
  end

  defp safe(fun) do
    fun.()
  rescue
    _ -> nil
  end

  @doc "The information_schema row for a notes column: %{type:, default:} or nil."
  def column(name) when is_atom(name), do: column(Atom.to_string(name))

  def column(name) do
    %{rows: rows} =
      Harness.Repo.query!(
        "select data_type, column_default from information_schema.columns " <>
          "where table_name = 'notes' and column_name = $1",
        [name]
      )

    case rows do
      [[type, default]] -> %{type: type, default: default}
      _ -> nil
    end
  end

  @doc "A uuid as the raw-query parameter Postgrex wants (16 bytes), from the string Ash returns."
  def uuid(id), do: Ecto.UUID.dump!(id)

  def report(id, ok?, detail) do
    if ok? do
      IO.puts("CHECK #{id} ok")
      System.halt(0)
    else
      IO.puts("CHECK #{id} fail: #{detail}")
      System.halt(1)
    end
  end
end
