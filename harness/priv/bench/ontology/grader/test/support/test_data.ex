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

  @doc "A source key of `stream` for `id`."
  @spec sk(String.t(), String.t()) :: String.t()
  def sk(stream, id), do: "source=lib;stream=#{stream};external_id=#{id};region=main"

  @doc "A key file's bytes and their SHA-256, for `fields` over a format-1 key."
  @spec key(map()) :: {binary(), String.t()}
  def key(fields) do
    bytes = %{"format" => 1, "gap" => nil} |> Map.merge(fields) |> Jason.encode!()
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
