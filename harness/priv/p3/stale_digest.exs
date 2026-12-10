# P3.4 acceptance: an ash_edit carrying a STALE expected-digest must be
# refused by the vendor and auto-rolled back (the file is untouched).
#
#   export HARNESS_WORKTREE=<workspace worktree path>
#   mix run priv/p3/stale_digest.exs
#
# The expected-digest below is a 64-zero constant: it can never match the
# live file, so the vendor's digest check fires on apply. The rollback is
# the vendor's; we assert the worktree diff is unchanged (the bash script
# snapshots the diff before and after).

alias Harness.Edit.Facade

worktree =
  System.get_env("HARNESS_WORKTREE") ||
    raise "HARNESS_WORKTREE is unset (point it at the p3-selfbuild worktree)"

result =
  Facade.edit(worktree, %{
    name_path: "lib/harness/note.ex",
    op: "edit",
    anchor: "def attributes do",
    body: """
    defmodule Harness.Note do
      use Ash.Resource,
        data_layer: Ash.DataLayer.Postgres.DataLayer,
        repo: Harness.Repo

      postgrex do
        table: "notes"
        schema: "public"
      end

      attributes do
        uuid_primary_key :id
        attributes do
          integer :flag, default: 7 do
            doc "Stale-digest acceptance marker."
          end
        end
      end

      relationships do
      end
    end
    """,
    expected_digest: String.duplicate("0", 64),
    auto_rollback: true
  })

case result do
  {:error, _err} ->
    IO.puts("REJECTED (facade error)")
    IO.puts(inspect(_err))

  other ->
    IO.puts("FACADE RESULT: #{inspect(other)}")

    applied? =
      inspect(other) |> String.downcase() |> String.contains?("applied") &&
        !inspect(other) |> String.downcase() |> String.contains?("rejected")

    if applied? do
      IO.puts("P3.4: the stale-digest edit APPLIED - the digest handshake did not fire")
      System.halt(1)
    else
      IO.puts("REJECTED (digest handshake refused the stale apply)")
    end
end
