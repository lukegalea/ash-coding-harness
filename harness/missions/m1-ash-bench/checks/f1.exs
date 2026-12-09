# Check for f1-note-priority: attribute declared correctly, a NEW migration
# file exists, and the migrated scratch DB has the column. An Ash :integer attribute
# migrates to a bigint column (ash_postgres), so any integer column type is right.
Code.require_file(Path.join(__DIR__, "_helper.exs"))

a = Check.attr(:priority)
col = Check.column(:priority)

{out, code} =
  System.cmd("git", ["status", "--porcelain", "priv/repo/migrations"], stderr_to_stdout: true)

migrations_new? = code == 0 and String.trim(out) != ""

ok =
  a != nil and Check.type?(a, :integer) and a.default == 0 and a.public? == true and
    migrations_new? and col != nil and col.type in ["integer", "bigint", "smallint"] and
    col.default in ["0", "'0'"]

Check.report("f1-note-priority", ok,
  "attr=#{inspect(a)} col=#{inspect(col)} new_migration=#{migrations_new?}"
)
