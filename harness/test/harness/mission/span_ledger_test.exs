defmodule Harness.Mission.SpanLedgerTest do
  use ExUnit.Case, async: true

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
  end
end
