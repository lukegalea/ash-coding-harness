defmodule Harness.AI.ReasoningCapTest do
  use ExUnit.Case, async: false

  alias Harness.AI.ReasoningCap

  setup do
    previous = Application.get_env(:harness, :reasoning_cap)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:harness, :reasoning_cap),
        else: Application.put_env(:harness, :reasoning_cap, previous)
    end)
  end

  describe "parse/1" do
    test "none, one number for every version, or a number per version key" do
      assert ReasoningCap.parse(nil) == {:ok, nil}
      assert ReasoningCap.parse("") == {:ok, nil}
      assert ReasoningCap.parse(1200) == {:ok, 1200}
      assert ReasoningCap.parse(" 1200 ") == {:ok, 1200}

      assert ReasoningCap.parse("coder-bench-wall:1200,coder:900") ==
               {:ok, %{"coder-bench-wall" => 1200, "coder" => 900}}

      assert ReasoningCap.parse(%{"coder" => 5}) == {:ok, %{"coder" => 5}}
    end

    test "anything else is an error, never a silent no-cap" do
      for bad <- [
            0,
            -5,
            "0",
            "abc",
            "coder",
            "coder:",
            ":5",
            "coder:0",
            "coder:5,x",
            "12x",
            %{},
            %{"coder" => 0},
            1.5,
            :on
          ] do
        assert {:error, {:bad_reasoning_cap, _}} = ReasoningCap.parse(bad),
               "#{inspect(bad)} must not parse"
      end
    end
  end

  describe "for_version/1" do
    test "default: no cap" do
      Application.delete_env(:harness, :reasoning_cap)
      assert ReasoningCap.for_version(%{key: "coder-bench-wall"}) == {:ok, nil}
    end

    test "a number caps every version; a map only the versions it names" do
      Application.put_env(:harness, :reasoning_cap, "1200")
      assert ReasoningCap.for_version(%{key: "a"}) == {:ok, 1200}
      assert ReasoningCap.for_version(%{}) == {:ok, 1200}

      Application.put_env(:harness, :reasoning_cap, "coder-bench-wall:1200")
      assert ReasoningCap.for_version(%{key: "coder-bench-wall"}) == {:ok, 1200}
      assert ReasoningCap.for_version(%{key: "coder"}) == {:ok, nil}
    end

    test "a malformed setting fails the lookup" do
      Application.put_env(:harness, :reasoning_cap, "twelve")
      assert {:error, {:bad_reasoning_cap, "twelve"}} = ReasoningCap.for_version(%{key: "coder"})
    end
  end

  describe "the agent runtime hands the cap to the transport" do
    @version %{key: "coder-bench-wall", model_profile: "default"}

    test "no cap, no option: the request options are what they were" do
      Application.delete_env(:harness, :reasoning_cap)
      assert {:ok, opts} = Harness.AgentRuntime.loop_options(@version, nil, "run:x:1")
      refute Keyword.has_key?(opts[:req_llm_opts], :reasoning_cap)
      assert opts[:req_llm_opts][:caller] == "run:x:1"
    end

    test "the version's cap rides in the request options" do
      Application.put_env(:harness, :reasoning_cap, "coder-bench-wall:1200")
      assert {:ok, opts} = Harness.AgentRuntime.loop_options(@version, nil, "run:x:1")
      assert opts[:req_llm_opts][:reasoning_cap] == 1200

      assert {:ok, other} =
               Harness.AgentRuntime.loop_options(%{@version | key: "coder"}, nil, "run:x:1")

      refute Keyword.has_key?(other[:req_llm_opts], :reasoning_cap)
    end

    test "a malformed cap refuses the run instead of ignoring it" do
      Application.put_env(:harness, :reasoning_cap, "coder-bench-wall")

      assert {:error, {:bad_reasoning_cap, _}} =
               Harness.AgentRuntime.loop_options(@version, nil, "run:x:1")
    end
  end

  describe "thinking off for every call (HARNESS_REASONING=off)" do
    setup do
      previous = Application.get_env(:harness, :reasoning)

      on_exit(fn ->
        if previous == nil,
          do: Application.delete_env(:harness, :reasoning),
          else: Application.put_env(:harness, :reasoning, previous)
      end)
    end

    test "parse: off, off per version, empty; anything else is an error" do
      assert ReasoningCap.parse_thinking(nil) == {:ok, nil}
      assert ReasoningCap.parse_thinking("") == {:ok, nil}
      assert ReasoningCap.parse_thinking(" off ") == {:ok, :off}

      assert ReasoningCap.parse_thinking("coder:off,x:off") ==
               {:ok, %{"coder" => :off, "x" => :off}}

      for bad <- ["on", "low", "coder", "coder:on", ":off", "coder:off,x", 1, :off] do
        assert {:error, {:bad_reasoning, _}} = ReasoningCap.parse_thinking(bad), inspect(bad)
      end
    end

    test "default none; off for every version, or only the named ones" do
      Application.delete_env(:harness, :reasoning)
      assert ReasoningCap.thinking_for_version(%{key: "a"}) == {:ok, nil}
      Application.put_env(:harness, :reasoning, "off")
      assert ReasoningCap.thinking_for_version(%{key: "a"}) == {:ok, :off}
      Application.put_env(:harness, :reasoning, "a:off")
      assert ReasoningCap.thinking_for_version(%{key: "a"}) == {:ok, :off}
      assert ReasoningCap.thinking_for_version(%{key: "b"}) == {:ok, nil}
      Application.put_env(:harness, :reasoning, "sometimes")

      assert {:error, {:bad_reasoning, "sometimes"}} =
               ReasoningCap.thinking_for_version(%{key: "a"})
    end

    test "the agent runtime passes it to the transport, and only when set" do
      version = %{key: "coder-bench-wall", model_profile: "default"}
      Application.delete_env(:harness, :reasoning)
      assert {:ok, opts} = Harness.AgentRuntime.loop_options(version, nil, "run:x:1")
      refute Keyword.has_key?(opts[:req_llm_opts], :thinking)

      Application.put_env(:harness, :reasoning, "off")
      assert {:ok, opts} = Harness.AgentRuntime.loop_options(version, nil, "run:x:1")
      assert opts[:req_llm_opts][:thinking] == :off

      Application.put_env(:harness, :reasoning, "sometimes")

      assert {:error, {:bad_reasoning, _}} =
               Harness.AgentRuntime.loop_options(version, nil, "run:x:1")
    end
  end

  test "the estimate is the larger of the chunk count and a quarter of the bytes (rounded up)" do
    assert ReasoningCap.estimate(0, 0) == 0
    assert ReasoningCap.estimate(10, 20) == 10
    assert ReasoningCap.estimate(3, 15) == 4
    assert ReasoningCap.estimate(1, 4000) == 1000
    assert ReasoningCap.estimate(1, 1) == 1
  end

  describe "thinking_off_hook/1" do
    defp request(extra) do
      body =
        Jason.encode!(
          Map.merge(
            %{
              "model" => "m",
              "stream" => true,
              "messages" => [%{"role" => "user", "content" => "hi"}]
            },
            extra
          )
        )

      Finch.build(
        :post,
        "http://127.0.0.1/v1/chat/completions",
        [{"content-type", "application/json"}, {"authorization", "Bearer k"}],
        body
      )
    end

    test "OpenRouter: reasoning.enabled=false, keeping what else the body says about reasoning" do
      assert {:ok, hook} = ReasoningCap.thinking_off_hook(%{id: "q/q", provider: :openrouter})

      out =
        hook.(
          request(%{"reasoning" => %{"effort" => "low"}, "provider" => %{"order" => ["Near AI"]}})
        )

      body = Jason.decode!(out.body)
      assert body["reasoning"] == %{"effort" => "low", "enabled" => false}
      assert body["provider"] == %{"order" => ["Near AI"]}
      assert body["messages"] == [%{"role" => "user", "content" => "hi"}]
      assert out.headers == request(%{}).headers
    end

    test "an OpenAI-compatible server (the local serve): reasoning_effort none, the switch it honours, and the template kwarg" do
      assert {:ok, hook} = ReasoningCap.thinking_off_hook(%{id: "q/q", provider: :openai})
      body = hook.(request(%{})).body |> Jason.decode!()
      assert body["reasoning_effort"] == "none"
      assert body["chat_template_kwargs"] == %{"enable_thinking" => false}
      assert body["stream"] == true
    end

    test "any other provider has no switch" do
      assert {:error, {:reasoning_cap_unsupported, :anthropic}} =
               ReasoningCap.thinking_off_hook(%{id: "q", provider: :anthropic})

      refute ReasoningCap.supported?(%{id: "q", provider: :anthropic})
      assert ReasoningCap.supported?(%{id: "q", provider: :openai})

      assert {:error, {:reasoning_cap_unsupported, nil}} =
               ReasoningCap.thinking_off_hook("a string spec")
    end
  end
end
