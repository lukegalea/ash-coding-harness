defmodule Harness.Bench.Suite do
  @moduledoc """
  Reads an ExUnit run's output for the A/B evaluator's suite check.

  Only ExUnit's *failure headers* count: a line `  N) test ... (Module)`
  followed by its location line `     test/....exs:LINE`. A bare scan for test
  file paths also matched compiler-warning locations
  (`└─ test/harness/memory/search_test.exs:38`), so the known pool-4321
  flake was misread as a real failure and every r*/f* ticket would have
  scored `suite=fail` in every arm.
  """

  @flake "test/harness/daemons/pool_test.exs"

  @header ~r/^\s+\d+\) test .*\n\s+(test\/[A-Za-z0-9_\/]+_test\.exs):\d+/m

  @doc "Unique failing test files, in order of first failure."
  @spec failing_files(String.t()) :: [String.t()]
  def failing_files(output) when is_binary(output) do
    @header
    |> Regex.scan(output, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  @doc """
  Classifies a non-green run: `{:flake, files}` when every failure is the
  known pool flake, `{:fail, files}` otherwise (`files` may be empty when
  no header was in the captured tail).
  """
  @spec classify(String.t()) :: {:flake | :fail, [String.t()]}
  def classify(output) do
    files = failing_files(output)

    if files != [] and Enum.all?(files, &(&1 == @flake)),
      do: {:flake, files},
      else: {:fail, files}
  end
end
