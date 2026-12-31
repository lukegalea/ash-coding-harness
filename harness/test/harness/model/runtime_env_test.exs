defmodule Harness.Model.RuntimeEnvTest do
  @moduledoc """
  The suite is hermetic with respect to the model registry: `config/runtime.exs` ignores
  HARNESS_MODEL_KEY, HARNESS_CLOUD_APPROVED, HARNESS_PROVIDER_ORDER and HARNESS_LLM_PROVIDER
  when it runs for the test environment. A cloud bench arm sets them, and the suite its
  evaluator and mission done-check run must not depend on them.
  """
  # async: false, because the test changes the process environment.
  use ExUnit.Case, async: false

  @vars ~w(HARNESS_MODEL_KEY HARNESS_CLOUD_APPROVED HARNESS_PROVIDER_ORDER HARNESS_LLM_PROVIDER OPENROUTER_API_KEY HARNESS_LOCAL_URL)
  @runtime Path.expand("../../../config/runtime.exs", __DIR__)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)
  end

  defp read(env), do: Config.Reader.read!(@runtime, env: env)

  test "the test environment ignores a cloud registry key set in the process environment" do
    System.put_env("HARNESS_MODEL_KEY", "deepseek-v41-flash")
    System.put_env("HARNESS_CLOUD_APPROVED", "openrouter")
    System.put_env("OPENROUTER_API_KEY", "not-a-real-key")

    registry = read(:test) |> get_in([:harness, Harness.Model.Registry])
    assert registry[:active] == nil
  end

  test "any other environment honours the registry key" do
    System.put_env("HARNESS_MODEL_KEY", "deepseek-v41-flash")
    System.put_env("HARNESS_CLOUD_APPROVED", "openrouter")
    System.put_env("OPENROUTER_API_KEY", "not-a-real-key")

    registry = read(:dev) |> get_in([:harness, Harness.Model.Registry])
    assert registry[:active] == "deepseek-v41-flash"
  end

  test "the older variables default to the registry entry's local URL" do
    # the older-variables path: no registry key, no override
    System.delete_env("HARNESS_MODEL_KEY")
    System.delete_env("HARNESS_LOCAL_URL")

    assert read(:dev)
           |> get_in([:harness, :local_model, :models])
           |> Map.values()
           |> hd()
           |> Map.fetch!(:base_url) == "http://localhost:8080/v1"
  end

  test "an older-variables setup refuses a public local URL" do
    System.delete_env("HARNESS_MODEL_KEY")
    System.put_env("HARNESS_LOCAL_URL", "https://api.openai.com/v1")

    assert_raise ArgumentError, ~r/HARNESS_LOCAL_URL names a public host/, fn -> read(:dev) end
  end
end
