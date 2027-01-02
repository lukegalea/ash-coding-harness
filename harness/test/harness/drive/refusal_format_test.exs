defmodule Harness.Drive.RefusalFormatTest do
  @moduledoc """
  A refusal names the reason a caller can act on. An Ash error wrapping a
  database exception, a Splode error with no message field, or a nested error
  list is walked to its cause instead of collapsing to a bare "refused".
  Database error text is reduced to the PostgreSQL code, its name and the
  constraint; the harness's own refusal text is never capped here.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias Harness.Drive
  alias Harness.Repo

  defmodule WrappedCause do
    defexception [:cause]

    @impl true
    def message(%{cause: cause}), do: "wrapped: #{cause}"
  end

  defmodule ShortNameError do
    defexception [:message]
  end

  setup do
    suffix = System.unique_integer([:positive])
    table = "format_probe_#{suffix}"
    fun = "format_probe_fn_#{suffix}"

    SQL.query!(Repo, "CREATE TABLE #{table} (id integer PRIMARY KEY, value text)")
    SQL.query!(Repo, "INSERT INTO #{table} (id, value) VALUES (1, 'first')")

    SQL.query!(Repo, """
    CREATE FUNCTION #{fun}() RETURNS trigger AS $$
    BEGIN
      IF NEW.id >= 2 THEN
        RAISE EXCEPTION 'probe secret %', NEW.value;
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    SQL.query!(
      Repo,
      "CREATE TRIGGER #{table}_trg BEFORE INSERT OR UPDATE ON #{table} " <>
        "FOR EACH ROW EXECUTE FUNCTION #{fun}()"
    )

    on_exit(fn ->
      SQL.query!(Repo, "DROP TABLE IF EXISTS #{table} CASCADE")
      SQL.query!(Repo, "DROP FUNCTION IF EXISTS #{fun}() CASCADE")
    end)

    %{table: table}
  end

  test "a message field on the error element is the reason" do
    assert Drive.format_refusal(%{errors: [%{message: "no workspace"}]}) == "no workspace"
  end

  test "a field-only error with an empty message names the field" do
    assert Drive.format_refusal(%{errors: [%{field: :status, message: ""}]}) == "status"
  end

  test "an Ash unknown error around an arbitrary exception gives a fixed shape" do
    postgres = %WrappedCause{
      cause: "column warm_exclude of relation runs does not contain SECRET"
    }

    error = %Ash.Error.Unknown{errors: [%Ash.Error.Unknown.UnknownError{error: postgres}]}

    assert Drive.format_refusal(error) == "WrappedCause"
  end

  test "an Ash unknown error around a string cause names the string" do
    error = %Ash.Error.Unknown{errors: [%Ash.Error.Unknown.UnknownError{error: "boom"}]}

    assert Drive.format_refusal(error) == "boom"
  end

  test "nested error lists are walked and repeated reasons are joined once" do
    error = %Ash.Error.Invalid{
      errors: [
        %Ash.Error.Unknown{errors: [%Ash.Error.Unknown.UnknownError{error: "first"}]},
        %{message: "second"},
        %{message: "second"}
      ]
    }

    assert Drive.format_refusal(error) == "first; second"
  end

  test "an error that names nothing stays refused" do
    assert Drive.format_refusal(%{errors: [%{}]}) == "refused"
    assert Drive.format_refusal(%{errors: []}) == "refused"
  end

  test "non-map errors keep their plain rendering" do
    assert Drive.format_refusal("plain text") == "plain text"
    assert Drive.format_refusal(:boom) == ":boom"
  end

  test "a wrapped database error keeps code, its name and constraint only" do
    postgres = %Postgrex.Error{
      postgres: %{
        severity: "ERROR",
        pg_code: "23505",
        code: :unique_violation,
        message: "duplicate key value violates unique constraint \"runs_pkey\"",
        constraint: "runs_pkey",
        detail: "Key (id)=(local/path/to/row) already exists.",
        query: "INSERT INTO runs (id) VALUES ('local/path/to/row')",
        file: "nbtinsert.c",
        line: "664"
      }
    }

    error = %Ash.Error.Unknown{errors: [%Ash.Error.Unknown.UnknownError{error: postgres}]}
    reason = Drive.format_refusal(error)

    assert reason == "database error 23505 (unique_violation) (constraint runs_pkey)"
    refute reason =~ "duplicate key"
    refute reason =~ "local/path"
    refute reason =~ "INSERT"
    refute reason =~ "nbtinsert"
    assert String.length(reason) <= 240
  end

  test "a formatted exception string is parsed, never passed through", %{table: table} do
    error = failed_sql!("INSERT INTO #{table} (id, value) VALUES (1, 'SECRET-INSERT')")
    formatted = Ash.Error.to_ash_error(error)
    reason = Drive.format_refusal(formatted)

    assert reason == "database error 23505 (unique_violation) (constraint #{table}_pkey)"
    refute reason =~ "duplicate key"
    refute reason =~ "Key (id)"
    refute reason =~ "SECRET-INSERT"
  end

  test "a real missing column keeps only its code and name", %{table: table} do
    error = failed_sql!("SELECT missing_column FROM #{table}")
    reason = Drive.format_refusal(Ash.Error.to_ash_error(error))

    assert reason == "database error 42703 (undefined_column)"
    refute reason =~ "missing_column"
  end

  test "a real trigger RAISE keeps only its code and name", %{table: table} do
    error = failed_sql!("INSERT INTO #{table} (id, value) VALUES (2, 'SECRET-RAISE')")
    reason = Drive.format_refusal(Ash.Error.to_ash_error(error))

    assert reason == "database error P0001 (raise_exception)"
    refute reason =~ "probe secret"
    refute reason =~ "SECRET-RAISE"
  end

  test "an unknown formatted exception is not passed through" do
    error = %Ash.Error.Unknown{
      errors: [
        %Ash.Error.Unknown.UnknownError{error: "** (RuntimeError) boom SECRET-VALUE"}
      ]
    }

    assert Drive.format_refusal(error) == "unknown exception"
  end

  test "rendered exception text is found after a prefix or leading newline" do
    text =
      "\n  prefix ** (Postgrex.Error) ERROR 23505 (unique_violation) duplicate key SECRET\n" <>
        " constraint: runs_pkey\nKey (id)=(SECRET)"

    error = %Ash.Error.Unknown{errors: [%Ash.Error.Unknown.UnknownError{error: text}]}

    assert Drive.format_refusal(error) ==
             "database error 23505 (unique_violation) (constraint runs_pkey)"

    assert Drive.format_refusal(%Ash.Error.Unknown.UnknownError{
             error: "\nprefix ** (RuntimeError) SECRET"
           }) == "unknown exception"
  end

  test "a harness refusal containing ** ( is not rewritten" do
    text = "setup exited 1: mix test\n** (Mix) The task \"test\" could not be found"
    assert Drive.format_refusal(text) == text
    assert Drive.format_refusal(%{errors: [%{message: text}]}) == text
  end

  test "ordinary Ash refusals get safe fixed texts" do
    assert Drive.format_refusal(%Ash.Error.Query.NotFound{}) == "not found"
    assert Drive.format_refusal(%Ash.Error.Changes.Required{field: :name}) == "name is required"
    assert Drive.format_refusal(%Ash.Error.Query.Required{field: :limit}) == "limit is required"

    assert Drive.format_refusal(%Ash.Error.Invalid.NoSuchInput{input: :bogus}) ==
             "unknown input bogus"

    assert Drive.format_refusal(%Ash.Error.Changes.StaleRecord{}) == "changed since it was read"
    assert Drive.format_refusal(%Ash.Error.Forbidden{}) == "forbidden"
    assert Drive.format_refusal(%Ash.Error.Forbidden.Policy{}) == "forbidden"
  end

  test "an ordinary exception struct prints only its short type name" do
    reason = Drive.format_refusal(%KeyError{key: :secret_key, term: "SECRET-TERM"})
    assert reason == "KeyError"
    refute reason =~ "SECRET"

    assert Drive.format_refusal(%ShortNameError{message: "SECRET"}) == "ShortNameError"
  end

  test "a lost database connection says database unreachable" do
    assert Drive.format_refusal(%Postgrex.Error{postgres: nil}) == "database unreachable"

    assert Drive.format_refusal(%Ash.Error.Unknown.UnknownError{
             error: "** (DBConnection.ConnectionError) SECRET"
           }) == "database unreachable"
  end

  test "an Ecto constraint error keeps the constraint name and type only" do
    message = """
    constraint error when attempting to insert struct:

        * :runs_pkey (unique_constraint)

    SECRET-VALUE
    """

    assert Drive.format_refusal(%Ecto.ConstraintError{
             type: :unique,
             constraint: :runs_pkey,
             message: message
           }) == "database constraint error runs_pkey (unique_constraint)"

    formatted = "** (Ecto.ConstraintError) " <> message
    error = %Ash.Error.Unknown{errors: [%Ash.Error.Unknown.UnknownError{error: formatted}]}
    reason = Drive.format_refusal(error)
    assert reason == "database constraint error runs_pkey (unique_constraint)"
    refute reason =~ "SECRET"

    quoted =
      "** (Ecto.ConstraintError) constraint error when attempting to insert struct:\n" <>
        "    * \"runs_pkey\" (unique_constraint)\nSECRET"

    assert Drive.format_refusal(%Ash.Error.Unknown.UnknownError{error: quoted}) ==
             "database constraint error runs_pkey (unique_constraint)"
  end

  test "a failing Ash write does not leak its row value" do
    alias Harness.Drive.Acceptance

    run_id = Ecto.UUID.generate()

    attrs = %{
      run_id: run_id,
      digest: "digest",
      signed_text: "text",
      signature: "signature",
      key_fingerprint: "fingerprint",
      target_branch: "main",
      base_commit: "base"
    }

    {:ok, _} = Ash.create(Acceptance, attrs, action: :record, authorize?: false)

    on_exit(fn ->
      _ = SQL.query(Repo, "DELETE FROM drive_acceptances WHERE run_id::text = $1", [run_id])
    end)

    {:error, error} = Ash.create(Acceptance, attrs, action: :record, authorize?: false)
    reason = Drive.format_refusal(error)
    assert reason == "has already been taken"
    refute reason =~ run_id
  end

  test "the harness's own long refusal is not capped" do
    long = "setup exited 1: mix test\n" <> String.duplicate("tail output ", 300)
    assert Drive.format_refusal(long) == long
    assert Drive.format_refusal(%{errors: [%{message: long}]}) == long
  end

  test "a long exception string is capped" do
    long = String.duplicate("x", 500)
    reason = Drive.format_refusal(%Ash.Error.Unknown.UnknownError{error: long})
    assert String.length(reason) <= 240
  end

  test "an unknown error term is not inspected" do
    assert Drive.format_refusal(%{
             errors: [%Ash.Error.Unknown.UnknownError{error: {:secret, "value"}}]
           }) ==
             "refused"

    assert Drive.format_refusal(%{errors: [%{error: {:secret, "value"}}]}) == "refused"
  end

  defp failed_sql!(sql) do
    case SQL.query(Repo, sql) do
      {:error, error} -> error
      {:ok, _} -> flunk("expected the query to fail: #{sql}")
    end
  end
end
