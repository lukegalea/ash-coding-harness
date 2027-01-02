defmodule Harness.Mission.SpanLedgerTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Harness.Mission.Judge.SpanLedger

  test "error causes name the type and Postgres code only, never row text" do
    error = %Ash.Error.Unknown{
      errors: [
        %Ash.Error.Unknown.UnknownError{
          error: "** (Postgrex.Error) ERROR P0001 (raise_exception) MARKER_ROW_VALUE"
        }
      ]
    }

    cause = SpanLedger.error_cause(error)
    assert cause == "type=Ash.Error.Unknown postgres_code=P0001"
    refute cause =~ "MARKER_ROW_VALUE"

    pg = %Postgrex.Error{
      message: "MARKER_ROW_VALUE",
      postgres: %{pg_code: "23505", message: "MARKER_ROW_VALUE"}
    }

    pg_cause = SpanLedger.error_cause(pg)
    assert pg_cause == "type=Postgrex.Error postgres_code=23505"
    refute pg_cause =~ "MARKER_ROW_VALUE"

    for {kind, code} <- [
          {"check_constraint", "23514"},
          {"unique_constraint", "23505"},
          {"exclusion_constraint", "23P01"}
        ] do
      error = %Ash.Error.Unknown{
        errors: [
          %Ash.Error.Unknown.UnknownError{
            error:
              "** (Ecto.ConstraintError) constraint error when attempting to insert struct:\n\n    * \"name\" (#{kind}) MARKER_ROW_VALUE"
          }
        ]
      }

      cause = SpanLedger.error_cause(error)
      assert cause == "type=Ash.Error.Unknown postgres_code=#{code}"
      refute cause =~ "MARKER_ROW_VALUE"
    end

    marker = %Ash.Error.Unknown{
      errors: [
        %Ash.Error.Unknown.UnknownError{
          error: "** (Postgrex.Error) ERROR NOTFIVE (raise_exception) MARKER_ROW_VALUE"
        }
      ]
    }

    assert SpanLedger.error_cause(marker) == "type=Ash.Error.Unknown"
  end

  test "record logs and returns the same short cause for a Postgres failure" do
    alias Ecto.Adapters.SQL

    SQL.query!(Harness.Repo, "DROP TRIGGER IF EXISTS span_ledger_test_fail ON telemetry_spans")
    SQL.query!(Harness.Repo, "DROP FUNCTION IF EXISTS span_ledger_test_fail_fn()")

    SQL.query!(
      Harness.Repo,
      "CREATE FUNCTION span_ledger_test_fail_fn() RETURNS trigger AS $$ BEGIN RAISE EXCEPTION 'MARKER_ROW_VALUE' USING ERRCODE = 'P0001'; END; $$ LANGUAGE plpgsql"
    )

    SQL.query!(
      Harness.Repo,
      "CREATE TRIGGER span_ledger_test_fail BEFORE INSERT ON telemetry_spans FOR EACH ROW EXECUTE FUNCTION span_ledger_test_fail_fn()"
    )

    try do
      log =
        capture_log(fn ->
          result = SpanLedger.record(%{}, %{"answer_kind" => "decision", "run_ids" => []})
          send(self(), {:span_record_result, result})
        end)

      assert_receive {:span_record_result, {:error, cause}}
      assert cause == "type=Ash.Error.Unknown postgres_code=P0001"
      refute cause =~ "MARKER_ROW_VALUE"

      assert log =~
               "acceptance judge ledger: could not record span (type=Ash.Error.Unknown postgres_code=P0001)"

      refute log =~ "MARKER_ROW_VALUE"
    after
      SQL.query!(Harness.Repo, "DROP TRIGGER IF EXISTS span_ledger_test_fail ON telemetry_spans")
      SQL.query!(Harness.Repo, "DROP FUNCTION IF EXISTS span_ledger_test_fail_fn()")
    end
  end
end
