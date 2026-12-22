defmodule Harness.Model.StallTest do
  @moduledoc """
  The stall limit is the model's, not the provider class's: the registry entry names it,
  `HARNESS_STREAM_STALL_MS` overrides it, a model with no journal falls back to 60 s, and the step lease that
  follows from it leaves room for every attempt. Pure; the registry is the real `config/models.exs`.
  """
  use ExUnit.Case, async: true

  alias Harness.Model.{Select, Stall}

  @cloud_env %{"HARNESS_CLOUD_APPROVED" => "openrouter", "OPENROUTER_API_KEY" => "not-a-key"}

  defp entries, do: Harness.Model.Registry.entries()

  defp selection(key, env \\ %{}) do
    assert {:ok, selection} = Select.resolve(key, Map.merge(@cloud_env, env), entries())
    selection
  end

  defp policy(selection, env \\ %{}), do: Stall.policy(selection, false, entries(), env)

  describe "policy/4 for a cloud model" do
    test "each registry entry's own limit is the one resolved" do
      assert %{stall_ms: 90_000, stall: :total, attempts: 3} =
               policy(selection("deepseek-v41-flash"))

      assert %{stall_ms: 140_000, stall: :total, attempts: 3} = policy(selection("qwen38-27b"))
    end

    test "a model with no journal data keeps the 60 s default" do
      for key <- [
            "weak-qwen35-9b",
            "weak-qwen35-122b",
            "sonnet-5-5",
            "qwen38-2400b",
            "deepseek-v41-flash-1214"
          ] do
        refute Map.has_key?(Map.fetch!(entries(), key), :stall_limit_ms), key
        assert %{stall_ms: 60_000} = policy(selection(key)), key
      end

      # the older HARNESS_LLM_PROVIDER=openrouter path resolves no selection at all
      assert %{stall_ms: 60_000, stall: :total} = policy(nil)
    end

    test "HARNESS_STREAM_STALL_MS wins over the entry, and 0 turns the limit off" do
      qwen = selection("qwen38-27b")
      assert %{stall_ms: 45_000} = policy(qwen, %{"HARNESS_STREAM_STALL_MS" => "45000"})
      assert %{stall_ms: nil} = policy(qwen, %{"HARNESS_STREAM_STALL_MS" => "0"})
      assert %{stall_ms: 140_000} = policy(qwen, %{"HARNESS_STREAM_STALL_MS" => ""})
    end
  end

  describe "policy/4 for the local model" do
    test "the limit is inactivity, from the local entry, 2 attempts" do
      assert %{stall_ms: 480_000, stall: :idle, attempts: 2} =
               Stall.policy(nil, true, entries(), %{})

      # The local entry is found by being local, not by its key: another registry's value wins.
      other = %{"any-key" => %{cloud?: false, stall_idle_ms: 123_000}}
      assert %{stall_ms: 123_000, stall: :idle, attempts: 2} = Stall.policy(nil, true, other, %{})
    end

    test "the override applies to it too" do
      assert %{stall_ms: 120_000, stall: :idle} =
               Stall.policy(nil, true, entries(), %{"HARNESS_STREAM_STALL_MS" => "120000"})
    end
  end

  describe "step_lease_ms/3" do
    test "a cloud lease leaves room for every attempt, and is never under the vendor's 300 s" do
      # 60 s: 4 * 60 + 30 = 270 s < 300 s
      assert Stall.step_lease_ms(policy(selection("weak-qwen35-9b")), false, %{}) == 300_000
      # 90 s: 4 * 90 + 30 = 390 s
      assert Stall.step_lease_ms(policy(selection("deepseek-v41-flash")), false, %{}) == 390_000
      # 140 s: 4 * 140 + 30 = 590 s
      assert Stall.step_lease_ms(policy(selection("qwen38-27b")), false, %{}) == 590_000
    end

    test "every limited attempt and a last attempt twice as long fit inside the lease, whatever the limit" do
      for ms <- [60_000, 90_000, 140_000, 400_000] do
        policy = %{stall_ms: ms, stall: :total, attempts: 3}
        lease = Stall.step_lease_ms(policy, false, %{})
        assert (policy.attempts - 1) * ms + 2 * ms <= lease - Stall.lease_margin_ms()
      end
    end

    test "no stall limit is the vendor's lease; the local lease is 30 minutes; the override wins" do
      assert Stall.step_lease_ms(%{stall_ms: nil, stall: :total, attempts: 3}, false, %{}) ==
               300_000

      assert Stall.step_lease_ms(Stall.policy(nil, true, entries(), %{}), true, %{}) == 1_800_000

      assert Stall.step_lease_ms(policy(selection("qwen38-27b")), false, %{
               "HARNESS_STEP_LEASE_MS" => "123000"
             }) ==
               123_000
    end
  end
end
