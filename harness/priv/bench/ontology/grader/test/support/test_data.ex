defmodule CqGrader.TestData do
  @moduledoc "Templates, keys and runs for the grader's tests."

  @smoke Path.expand("../../../cq/smoke/dev.jsonl", __DIR__)

  @doc "The smoke template `id`."
  @spec template(String.t()) :: map()
  def template(id) do
    @smoke
    |> File.stream!()
    |> Enum.map(&Jason.decode!/1)
    |> Enum.find(&(&1["id"] == id)) || raise "no smoke template #{id}"
  end

  @base "https://library.example/smoke-1"

  @doc "The base of the tests' slice."
  @spec base() :: String.t()
  def base, do: @base

  @doc "The address of the record of `type` whose source key is `id`, in the tests' slice."
  @spec addr(String.t(), String.t()) :: String.t()
  def addr(type, id), do: "#{@base}/#{type}/#{id}"

  @doc "Every record address of the tests' slice."
  @spec slice() :: [String.t()]
  def slice do
    for {type, prefix, n} <- [
          {"member", "M", 9},
          {"loan", "L", 9},
          {"notice", "N", 9},
          {"branch", "B", 3},
          {"item", "I", 9}
        ],
        i <- 1..n,
        do: addr(type, "#{prefix}#{i}")
  end

  @doc "A key's `slice` field pinning `addresses` (the tests' slice by default)."
  @spec pin([String.t()]) :: map()
  def pin(addresses \\ slice()),
    do: %{"base" => @base, "sha256" => CqGrader.Address.digest(addresses)}

  @doc """
  A key file's bytes and their SHA-256, for `fields` over a format-1 key that pins the
  tests' slice.
  """
  @spec key(map()) :: {binary(), String.t()}
  def key(fields) do
    bytes =
      %{"format" => 1, "gap" => nil, "slice" => pin()}
      |> Map.merge(fields)
      |> Jason.encode!()

    {bytes, :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)}
  end

  @doc "A completed run record answering `answer`, whose reads returned `refs`."
  @spec run(map(), [String.t()] | nil, keyword()) :: map()
  def run(answer, refs, opts \\ []) do
    %{
      "id" => Keyword.get(opts, :id, "run-1"),
      "agent" => "fixture.asker",
      "status" => Keyword.get(opts, :status, "completed"),
      "answer" => answer,
      "tool_calls" => [],
      "refs" => refs,
      "checks" => Keyword.get(opts, :checks, [])
    }
  end
end
