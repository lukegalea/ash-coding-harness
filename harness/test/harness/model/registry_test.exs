defmodule Harness.Model.RegistryTest do
  @moduledoc """
  The keyed model registry: selection by HARNESS_MODEL_KEY and the
  cloud gate, price and context from llm_db, cost arithmetic, the served
  provider and cloud fingerprint, the telemetry attributes and the scorecard
  figures they feed, and that a key's value never prints.

  Raises (not skips) when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias Harness.Model.{Cost, Registry, Select, Served}
  alias Harness.Telemetry
  alias Harness.Telemetry.{Scorecard, Writer}

  @owner Harness.Execution.Identity.owner_actor()
  @secret "sk-or-v1-TESTSECRET-0123456789"

  setup_all do
    case Ecto.Adapters.SQL.query(
           Harness.Repo,
           "SELECT column_name FROM information_schema.columns WHERE table_name = 'model_calls' AND column_name = 'cost_micro_usd'"
         ) do
      {:ok, %{rows: []}} ->
        raise "test database not migrated (model_calls.cost_micro_usd missing)"

      {:ok, _} ->
        :ok
    end

    Telemetry.attach()
    :ok
  end

  defp entries, do: Registry.entries()

  defp with_registry(active) do
    previous = Application.get_env(:harness, Registry, [])
    Application.put_env(:harness, Registry, entries: entries(), active: active)
    on_exit(fn -> Application.put_env(:harness, Registry, previous) end)
  end

  defp cloud_env(extra \\ %{}),
    do:
      Map.merge(
        %{"HARNESS_CLOUD_APPROVED" => "openrouter", "OPENROUTER_API_KEY" => @secret},
        extra
      )

  # Private addresses are built from parts, so no private address is written out.
  defp ip(parts), do: Enum.map_join(parts, ".", &to_string/1)

  describe "the entries" do
    test "name their credentials by variable, never by value" do
      assert map_size(entries()) >= 3
      assert Map.has_key?(entries(), "default")
      refute inspect(entries()) =~ "sk-"

      for {_key, entry} <- entries() do
        assert is_binary(entry.api_key_env)
        assert String.match?(entry.api_key_env, ~r/^[A-Z][A-Z0-9_]+$/)
      end

      assert Enum.sort(for {k, %{cloud?: true}} <- entries(), do: k) == [
               "deepseek-v41-flash",
               "deepseek-v41-flash-1214",
               "qwen38-2400b",
               "qwen38-27b",
               "sonnet-5-5",
               "weak-qwen35-122b",
               "weak-qwen35-9b"
             ]
    end

    test "price and context come from llm_db, with the cached price below the input price" do
      sonnet = Registry.price("sonnet-5-5")
      assert sonnet == %{input: 2.0, cached_input: 0.1, output: 10.0}
      assert Registry.context("sonnet-5-5") == 1_000_000

      qwen = Registry.price("qwen38-2400b")
      assert qwen == %{input: 2.0, cached_input: 0.25, output: 6.0}

      assert %{input: +0.0, output: +0.0} = Registry.price("default")
    end

    test "the 1214 flash is its own key beside the 1017 one, priced at its list price" do
      assert %{cloud?: true, provider: :openrouter, api_key_env: "OPENROUTER_API_KEY"} =
               Registry.get("deepseek-v41-flash-1214")

      assert Registry.get("deepseek-v41-flash-1214").model == "deepseek/deepseek-v4.1-flash-1214"
      assert Registry.get("deepseek-v41-flash").model == "deepseek/deepseek-v4.1-flash-1017"

      assert Registry.price("deepseek-v41-flash-1214") == %{
               input: 0.15,
               cached_input: 0.003,
               output: 0.60
             }

      assert Registry.context("deepseek-v41-flash-1214") == 1_048_576
    end

    test "an entry's own context overrides the catalogue; with neither, there is none" do
      assert Registry.context(%{context: 4096, llm_db: {:openrouter, "no/such-model"}}) == 4096
      assert Registry.context(%{llm_db: {:openrouter, "no/such-model"}}) == nil
      assert Registry.context(%{context: 0}) == nil
      assert Registry.context(%{context: "1048576"}) == nil
      assert Registry.context("not-a-key") == nil
    end

    test "an entry's own price overrides the catalogue, and an unknown model has none" do
      assert Registry.price(%{price: %{input: 1, output: 2}}) == %{
               input: 1.0,
               cached_input: 1.0,
               output: 2.0
             }

      assert Registry.price(%{llm_db: {:openrouter, "no/such-model"}}) == nil
      assert Registry.price("not-a-key") == nil
    end
  end

  describe "selecting by key" do
    test "no key and no cloud provider is nil: the older variables apply" do
      assert Select.from_env!(%{}, entries()) == nil
      assert Select.from_env!(%{"HARNESS_LLM_PROVIDER" => "openai"}, entries()) == nil
    end

    test "a local key needs no approval and carries the local's defaults" do
      sel = Select.from_env!(%{"HARNESS_MODEL_KEY" => "default"}, entries())
      assert sel.llm_provider == "openai"
      assert sel.model_id == "local-coder/qwen3.8-27b"
      assert sel.base_url =~ ~r{^http://}
      refute sel.cloud?

      sel =
        Select.from_env!(
          %{"HARNESS_MODEL_KEY" => "default", "HARNESS_LOCAL_URL" => "http://127.0.0.1:1/v1"},
          entries()
        )

      assert sel.base_url == "http://127.0.0.1:1/v1"

      assert_raise ArgumentError, ~r/names a public host \("x"\)/, fn ->
        Select.from_env!(
          %{"HARNESS_MODEL_KEY" => "default", "HARNESS_LOCAL_URL" => "http://x:1/v1"},
          entries()
        )
      end
    end

    test "the 1214 flash is refused without approval, and resolves to its own id with it" do
      env = %{"HARNESS_MODEL_KEY" => "deepseek-v41-flash-1214", "OPENROUTER_API_KEY" => @secret}
      error = assert_raise ArgumentError, fn -> Select.from_env!(env, entries()) end
      assert error.message =~ "HARNESS_CLOUD_APPROVED=openrouter"
      refute error.message =~ @secret

      sel =
        Select.from_env!(
          Map.put(cloud_env(), "HARNESS_MODEL_KEY", "deepseek-v41-flash-1214"),
          entries()
        )

      assert sel.llm_provider == "openrouter"
      assert sel.model_id == "deepseek/deepseek-v4.1-flash-1214"
      assert sel.cloud?
      assert sel.provider_order == nil
    end

    test "a cloud key is refused without HARNESS_CLOUD_APPROVED, and the refusal says what is missing" do
      env = %{"HARNESS_MODEL_KEY" => "sonnet-5-5", "OPENROUTER_API_KEY" => @secret}
      error = assert_raise ArgumentError, fn -> Select.from_env!(env, entries()) end
      assert error.message =~ "HARNESS_CLOUD_APPROVED=openrouter"
      assert error.message =~ "sonnet-5-5"
      refute error.message =~ @secret

      # An approval for another provider is not an approval.
      assert_raise ArgumentError, fn ->
        Select.from_env!(Map.put(env, "HARNESS_CLOUD_APPROVED", "other"), entries())
      end
    end

    test "an acknowledged cloud key resolves to OpenRouter, the model id, and the key from its variable" do
      sel = Select.from_env!(Map.put(cloud_env(), "HARNESS_MODEL_KEY", "qwen38-2400b"), entries())
      assert sel.llm_provider == "openrouter"
      assert sel.model_id == "qwen/qwen3.8-2.4t-a95b"
      assert sel.cloud?
      assert sel.base_url == nil
      assert sel.api_key == @secret
      assert sel.provider_order == nil

      sel =
        Select.from_env!(
          Map.merge(cloud_env(), %{
            "HARNESS_MODEL_KEY" => "sonnet-5-5",
            "HARNESS_PROVIDER_ORDER" => "A,B"
          }),
          entries()
        )

      assert sel.provider_order == ["A", "B"]
    end

    test "the weak-model entries pin their providers, price what the pinned providers charge, and cost cents" do
      for {key, order} <- [
            {"qwen38-27b", ["Near AI", "Chutes"]},
            {"weak-qwen35-9b", ["DeepInfra", "Together"]},
            {"weak-qwen35-122b", ["Alibaba"]}
          ] do
        sel = Select.from_env!(Map.put(cloud_env(), "HARNESS_MODEL_KEY", key), entries())
        assert sel.llm_provider == "openrouter"
        assert sel.cloud?
        assert sel.provider_order == order
        assert %{input: i, cached_input: c, output: o} = Registry.price(key)
        assert c <= i and i < 1.0 and o < 3.0
        # a whole 25-ticket arm at DeepSeek's measured token volume stays under the spend guard
        {:ok, est} = Cost.estimate(key, %{input: 24_000_000, cached: 0, output: 1_200_000})
        assert est.usd < 10.0
      end

      # the pin can still be overridden per run
      sel =
        Select.from_env!(
          Map.merge(cloud_env(), %{
            "HARNESS_MODEL_KEY" => "qwen38-27b",
            "HARNESS_PROVIDER_ORDER" => "Chutes"
          }),
          entries()
        )

      assert sel.provider_order == ["Chutes"]
      assert sel.model_id == "qwen/qwen3.8-27b"
    end

    test "a cloud key without its API variable fails by name, never by value" do
      env = %{"HARNESS_MODEL_KEY" => "sonnet-5-5", "HARNESS_CLOUD_APPROVED" => "openrouter"}
      error = assert_raise ArgumentError, fn -> Select.from_env!(env, entries()) end
      assert error.message =~ "OPENROUTER_API_KEY is not set"
    end

    test "an unknown key lists the known ones" do
      error =
        assert_raise ArgumentError, fn ->
          Select.from_env!(%{"HARNESS_MODEL_KEY" => "nope"}, entries())
        end

      assert error.message =~ "nope"
      assert error.message =~ "sonnet-5-5"
    end

    test "the older cloud variable goes through the same gate" do
      assert_raise ArgumentError, ~r/HARNESS_CLOUD_APPROVED=openrouter/, fn ->
        Select.from_env!(%{"HARNESS_LLM_PROVIDER" => "openrouter"}, entries())
      end

      env = %{"HARNESS_LLM_PROVIDER" => "openrouter", "HARNESS_CLOUD_APPROVED" => "openrouter"}
      assert Select.from_env!(env, entries()) == nil
      assert Select.approved?("openrouter", %{"HARNESS_CLOUD_APPROVED" => "x, openrouter"})
    end

    test "a selection never prints its API key" do
      sel = Select.from_env!(Map.put(cloud_env(), "HARNESS_MODEL_KEY", "sonnet-5-5"), entries())
      refute inspect(sel) =~ @secret
      refute inspect(sel, limit: :infinity, pretty: true) =~ "TESTSECRET"
    end
  end

  describe "the local gate" do
    test "a local entry accepts a private-address or local-name URL" do
      for url <- [
            "http://#{ip([10, 0, 0, 1])}:8080/v1",
            "http://#{ip([172, 16, 0, 1])}:8080/v1",
            "http://#{ip([192, 168, 0, 1])}:8080/v1",
            "http://#{ip([100, 64, 0, 1])}:8080/v1",
            "http://127.0.0.1:11434/v1",
            "http://[::1]:8080/v1",
            "http://omen.local:8080/v1",
            "http://localhost:8080/v1"
          ] do
        assert {:ok, %Select.Selection{base_url: ^url}} =
                 Select.resolve("default", %{"HARNESS_LOCAL_URL" => url}, entries())
      end
    end

    test "a local entry refuses a public host, and prints no key material" do
      assert {:error, message} =
               Select.resolve(
                 "default",
                 %{"HARNESS_LOCAL_URL" => "https://api.openai.com/v1"},
                 entries()
               )

      assert message =~ ~r/names a public host \("api.openai.com"\)/
      refute message =~ "sk-"
    end

    test "a cloud entry is never checked" do
      assert {:ok, %{base_url: nil}} = Select.resolve("sonnet-5-5", cloud_env(), entries())
    end
  end

  describe "cost" do
    test "list price from usage: uncached input, cached input and output, in micro-dollars" do
      price = %{input: 2.0, cached_input: 0.1, output: 10.0}

      assert Cost.micro_usd(price, %{input: 1_000_000, cached: 800_000, output: 100_000}) ==
               1_480_000

      assert Cost.micro_usd(price, %{input: 1000, cached: 800, output: 100}) == 1480
      # More cached than input is clamped to the input.
      assert Cost.micro_usd(price, %{input: 100, cached: 500, output: 0}) == 10
      assert Cost.micro_usd(price, %{}) == 0
      assert Cost.micro_usd(nil, %{input: 5}) == nil
    end

    test "the pre-flight estimate of one arm: the no-cache figure and the cached one" do
      {:ok, no_cache} = Cost.estimate("sonnet-5-5", Cost.rep3_arm())
      assert no_cache.usd == 32.0
      assert no_cache.cloud?

      cached = %{Cost.rep3_arm() | cached: 10_000_000}
      {:ok, est} = Cost.estimate("sonnet-5-5", cached)
      assert_in_delta est.usd, 2_500_000 * 2.0 / 1.0e6 + 10_000_000 * 0.1 / 1.0e6 + 7.0, 1.0e-9

      {:ok, qwen} = Cost.estimate("qwen38-2400b", Cost.rep3_arm())
      assert_in_delta qwen.usd, 29.2, 1.0e-9

      assert {:error, _} = Cost.estimate("nope", Cost.rep3_arm())
    end
  end

  describe "who served a cloud call" do
    test "reads the model and provider from the response req_llm hands over" do
      meta = %{
        response_payload: %{
          id: "gen-1",
          model: "qwen/qwen3.8-2.4t-a95b",
          provider_meta: %{"provider" => "Alibaba"}
        }
      }

      assert Served.extract(meta) == %{model: "qwen/qwen3.8-2.4t-a95b", provider: "Alibaba"}

      assert Served.extract(%{response_payload: %{"model" => "m", "provider" => "P"}}) == %{
               model: "m",
               provider: "P"
             }

      assert Served.extract(%{provider_meta: %{provider: "DeepInfra"}}).provider == "DeepInfra"
    end

    test "says nothing it was not told" do
      assert Served.extract(%{}) == %{model: nil, provider: nil}
      assert Served.extract(%{response_payload: nil}) == %{model: nil, provider: nil}
      assert Served.extract(:junk) == %{model: nil, provider: nil}
    end

    test "the cloud fingerprint is the key, the served model and the provider; unreported stays unreported" do
      assert Served.fingerprint("sonnet-5-5", %{
               model: "anthropic/claude-sonnet-5.5",
               provider: "Anthropic"
             }) ==
               "or1:sonnet-5-5:anthropic/claude-sonnet-5.5:Anthropic"

      assert Served.fingerprint("sonnet-5-5", %{model: nil, provider: nil}) ==
               "or1:sonnet-5-5:unreported:unreported"
    end
  end

  describe "telemetry" do
    defp meta(extra \\ %{}) do
      Map.merge(
        %{
          request_id: "req-#{System.unique_integer([:positive])}",
          provider: :openrouter,
          model: %{id: "anthropic/claude-sonnet-5.5"},
          usage: %{input_tokens: 1000, output_tokens: 100, cached_tokens: 800}
        },
        extra
      )
    end

    test "a run without a registry key gets none of the registry attributes" do
      with_registry(nil)
      attrs = Telemetry.model_call_attributes(meta())
      refute Map.has_key?(attrs, "harness.cost.micro_usd")
      refute Map.has_key?(attrs, "harness.model.key")
    end

    test "a cloud call gets its key, list-price cost, served provider and cloud fingerprint" do
      with_registry("sonnet-5-5")

      served = %{
        response_payload: %{
          id: "gen-9",
          model: "anthropic/claude-sonnet-5.5",
          provider_meta: %{"provider" => "Anthropic"}
        }
      }

      attrs = Telemetry.model_call_attributes(meta(served))

      assert attrs["harness.model.key"] == "sonnet-5-5"
      assert attrs["harness.cost.micro_usd"] == 1480
      assert attrs["harness.model.served_provider"] == "Anthropic"
      assert attrs["harness.model.served_model"] == "anthropic/claude-sonnet-5.5"

      assert attrs["harness.model.fingerprint"] ==
               "or1:sonnet-5-5:anthropic/claude-sonnet-5.5:Anthropic"

      refute inspect(attrs) =~ "gen-9"

      # Provider not reported: recorded as unreported, not guessed.
      attrs = Telemetry.model_call_attributes(meta())
      assert attrs["harness.model.fingerprint"] == "or1:sonnet-5-5:unreported:unreported"
      refute Map.has_key?(attrs, "harness.model.served_provider")
    end

    test "a local key adds the key and a zero cost, and keeps the behavioural fingerprint" do
      with_registry("default")

      attrs =
        Telemetry.model_call_attributes(
          meta(%{model: %{id: "local-coder/qwen3.8-27b"}, provider: :openai})
        )

      assert attrs["harness.model.key"] == "default"
      assert attrs["harness.cost.micro_usd"] == 0
      assert attrs["harness.model.fingerprint"] == "unknown"
    end

    test "the scorecard sums cost and lists who served the run" do
      s = fn a, b, attrs ->
        %{name: "chat m", start_us: a, end_us: b, status: :ok, attributes: attrs}
      end

      spans = [
        s.(0, 10, %{
          "harness.cost.micro_usd" => 1480,
          "harness.model.served_model" => "m",
          "harness.model.served_provider" => "P"
        }),
        s.(20, 30, %{
          "harness.cost.micro_usd" => 520,
          "harness.model.served_model" => "m",
          "harness.model.served_provider" => "P"
        }),
        s.(40, 50, %{
          "harness.cost.micro_usd" => 1000,
          "harness.model.served_model" => "m",
          "harness.model.served_provider" => "Q"
        })
      ]

      card = Scorecard.compute(spans, [])
      assert card.cost_usd == 0.003
      assert Enum.sort(card.served) == [{"m", "P"}, {"m", "Q"}]

      card = Scorecard.compute([s.(0, 10, %{})], [])
      assert card.cost_usd == nil
      assert card.served == []
    end

    test "a call's stop event fills the journal row's cost and who served it" do
      with_registry("sonnet-5-5")
      run_id = Ecto.UUID.generate()
      caller = "run:#{run_id}:1"
      trace = Telemetry.trace_id(run_id)

      on_exit(fn ->
        Ecto.Adapters.SQL.query!(
          Harness.Repo,
          "DELETE FROM telemetry_spans WHERE trace_id = $1",
          [trace]
        )
      end)

      {:ok, row} =
        Ash.create(Harness.ModelCall, %{caller: caller, model: "m", input: []},
          action: :open,
          actor: @owner
        )

      on_exit(fn ->
        Ecto.Adapters.SQL.query!(Harness.Repo, "DELETE FROM model_calls WHERE id = $1", [
          Ecto.UUID.dump!(row.id)
        ])
      end)

      base = meta(%{extra_metadata: %{caller: caller}})
      :telemetry.execute([:req_llm, :request, :start], %{system_time: System.system_time()}, base)
      Process.sleep(2)

      :telemetry.execute(
        [:req_llm, :request, :stop],
        %{
          duration: System.convert_time_unit(2, :millisecond, :native),
          system_time: System.system_time()
        },
        Map.merge(base, %{
          finish_reason: :stop,
          response_payload: %{
            id: "gen-1",
            model: "anthropic/claude-sonnet-5.5",
            provider_meta: %{"provider" => "Anthropic"}
          }
        })
      )

      Writer.flush()

      {:ok, row} = Ash.get(Harness.ModelCall, row.id, actor: @owner)
      assert row.cost_micro_usd == 1480
      assert row.served_provider == "Anthropic"
      assert row.served_model == "anthropic/claude-sonnet-5.5"
      assert row.fingerprint == "or1:sonnet-5-5:anthropic/claude-sonnet-5.5:Anthropic"
    end
  end
end
