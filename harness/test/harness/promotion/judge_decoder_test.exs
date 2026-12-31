defmodule Harness.Promotion.JudgeDecoderTest do
  @moduledoc """
  The judge digest names the configured judge, not only the loaded struct:
  changing a configured model or its pinned digest changes the digest.
  """

  use ExUnit.Case, async: false

  alias Harness.Promotion.JudgeDecoder

  setup do
    old = Application.get_env(:harness, Harness.Mission.Judge)

    on_exit(fn ->
      if old,
        do: Application.put_env(:harness, Harness.Mission.Judge, old),
        else: Application.delete_env(:harness, Harness.Mission.Judge)
    end)

    :ok
  end

  test "changing a pinned component digest changes the judge digest" do
    put_config("model-a", "pin-1")
    assert {:ok, first} = JudgeDecoder.digest()

    put_config("model-a", "pin-2")
    assert {:ok, second} = JudgeDecoder.digest()
    assert first != second
  end

  test "changing a configured model changes the judge digest" do
    put_config("model-a", "pin-1")
    assert {:ok, first} = JudgeDecoder.digest()

    put_config("model-b", "pin-1")
    assert {:ok, second} = JudgeDecoder.digest()
    assert first != second
  end

  test "max_tokens changes the digest while api_key does not" do
    put_config("model-a", "pin-1", max_tokens: 100, api_key: "first-key")
    assert {:ok, first} = JudgeDecoder.digest()

    put_config("model-a", "pin-1", max_tokens: 5_000, api_key: "first-key")
    assert {:ok, second} = JudgeDecoder.digest()
    assert first != second

    put_config("model-a", "pin-1", max_tokens: 5_000, api_key: "second-key")
    assert {:ok, third} = JudgeDecoder.digest()
    assert second == third
  end

  test "the judge being off gives :judge_off" do
    Application.delete_env(:harness, Harness.Mission.Judge)
    assert {:error, :judge_off} = JudgeDecoder.digest()
    assert {:error, :judge_off} = JudgeDecoder.artifact()
  end

  defp put_config(model, pin, extra \\ []) do
    component = {Harness.Promotion.Test.JudgeComponent, [model: model, digest: pin] ++ extra}

    Application.put_env(:harness, Harness.Mission.Judge,
      judge: [
        embedder: component,
        reranker: {Harness.Promotion.Test.JudgeComponent, []},
        decider: component,
        verdicter: component,
        ledger: {Harness.Promotion.Test.JudgeComponent, []}
      ]
    )
  end
end
