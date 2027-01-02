defmodule Harness.Drive.RefusalFormatTest do
  @moduledoc """
  A refusal names the reason a caller can act on. An Ash error wrapping a
  database exception, a Splode error with no message field, or a nested error
  list is walked to its cause instead of collapsing to a bare "refused".
  """
  use ExUnit.Case, async: true

  alias Harness.Drive

  defmodule WrappedCause do
    defexception [:cause]

    @impl true
    def message(%{cause: cause}), do: "wrapped: #{cause}"
  end

  test "a message field on the error element is the reason" do
    assert Drive.format_refusal(%{errors: [%{message: "no workspace"}]}) == "no workspace"
  end

  test "a field-only error with an empty message names the field" do
    assert Drive.format_refusal(%{errors: [%{field: :status, message: ""}]}) == "status"
  end

  test "an Ash unknown error around a database exception names the exception's message" do
    postgres = %WrappedCause{cause: "column warm_exclude of relation runs does not exist"}
    error = %Ash.Error.Unknown{errors: [%Ash.Error.Unknown.UnknownError{error: postgres}]}

    assert Drive.format_refusal(error) ==
             "wrapped: column warm_exclude of relation runs does not exist"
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

  test "a wrapped database error keeps code, message and constraint only, capped" do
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

    assert reason =~ "23505"
    assert reason =~ "unique_violation"
    assert reason =~ "duplicate key value violates unique constraint"
    assert reason =~ "runs_pkey"
    refute reason =~ "local/path"
    refute reason =~ "INSERT"
    refute reason =~ "nbtinsert"
    assert String.length(reason) <= 240
  end

  test "a long database message is capped without inspecting fields" do
    postgres = %Postgrex.Error{
      postgres: %{
        pg_code: "23505",
        code: :unique_violation,
        message: String.duplicate("x", 500),
        constraint: "runs_pkey",
        detail: "must not appear"
      }
    }

    reason = Drive.format_refusal(%{errors: [postgres]})
    assert String.length(reason) <= 240
    assert reason =~ "database error"
    refute reason =~ "must not appear"
  end

  test "an unknown error term is not inspected" do
    assert Drive.format_refusal(%{
             errors: [%Ash.Error.Unknown.UnknownError{error: {:secret, "value"}}]
           }) ==
             "refused"

    assert Drive.format_refusal(%{errors: [%{error: {:secret, "value"}}]}) == "refused"
  end
end
