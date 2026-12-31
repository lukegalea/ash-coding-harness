defmodule Harness.TypedStopTest do
  @moduledoc """
  Typed stops: the four reasons a run may stop with, the stop tool's payload
  validation, reading a successful stop call from the conversation, and the
  runtime parking the run with the reason as data.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Run.Park
  alias Harness.TypedStop

  defp journaled(payload), do: Jason.encode!(%{"value" => Jason.encode!(payload)})

  defp history(specs) do
    specs
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{name, args}, i} ->
        [
          %{
            role: :assistant,
            content: [],
            tool_calls: [%{id: "c#{i}", function: %{name: name, arguments: Jason.encode!(args)}}]
          },
          %{
            role: :tool,
            tool_call_id: "c#{i}",
            content: [
              %{
                text:
                  journaled(%{
                    "ok" => true,
                    "result" => %{
                      "stopped" => true,
                      "kind" => args["kind"],
                      "detail" => args["detail"]
                    }
                  })
              }
            ]
          }
        ]

      {text, _i} ->
        [%{role: :user, content: [%{text: text}]}]
    end)
  end

  @stop {"stop", %{"kind" => "environment_broken", "detail" => "the database is not reachable"}}

  describe "new/1" do
    test "accepts the four reasons by string or atom, with a short detail" do
      for kind <- TypedStop.kinds() do
        assert {:ok, %Park{kind: ^kind}} =
                 TypedStop.new(%{"kind" => Atom.to_string(kind), "detail" => "why"})

        assert {:ok, %Park{kind: ^kind}} = TypedStop.new(%{kind: kind, detail: "why"})
      end

      assert TypedStop.kinds() ==
               [:environment_broken, :capability_missing, :test_looks_wrong, :scope_must_change]
    end

    test "refuses anything else, naming the allowed kinds; :other is not a model-reachable stop" do
      assert {:error, reason} = TypedStop.new(%{"kind" => "other", "detail" => "why"})
      assert reason =~ "kind must be one of"
      assert reason =~ "environment_broken"
      assert reason =~ "scope_must_change"

      assert {:error, reason} = TypedStop.new(%{"kind" => "nonsense", "detail" => "why"})
      assert reason =~ "kind must be one of"

      assert {:error, reason} =
               TypedStop.new(%{"kind" => "environment_broken", "detail" => "   "})

      assert reason =~ "detail is required"

      assert {:error, reason} = TypedStop.new(%{"kind" => "environment_broken"})
      assert reason =~ "detail is required"
    end

    test "a long detail is cut to the park's limit, not refused" do
      long = String.duplicate("a", 5_000)
      assert {:ok, park} = TypedStop.new(%{"kind" => "test_looks_wrong", "detail" => long})
      assert String.length(park.detail) == 2_000
    end
  end

  describe "from_messages/1" do
    test "a successful stop call in the current turn is a park with the tool call as evidence" do
      assert {:ok,
              %Park{
                kind: :environment_broken,
                detail: "the database is not reachable",
                evidence: ["tool_call:c0"]
              }} =
               TypedStop.from_messages(history([@stop]))
    end

    test "a namespaced tool name is read the same way" do
      {"stop", args} = @stop

      assert {:ok, %Park{kind: :environment_broken}} =
               TypedStop.from_messages(history([{"Harness.ToolCall__stop", args}]))
    end

    test "reads a provider-shaped ReqLLM.ToolCall whose arguments wrap the input" do
      detail = "needs paths outside lib/**"

      call = %ReqLLM.ToolCall{
        id: "c-wrapped",
        type: "function",
        function: %{
          name: "stop",
          arguments:
            Jason.encode!(%{
              "input" => %{"kind" => "scope_must_change", "detail" => detail}
            })
        }
      }

      messages = [
        %{role: :assistant, content: [], tool_calls: [call]},
        %{
          role: :tool,
          tool_call_id: "c-wrapped",
          content: [
            %{
              text:
                journaled(%{
                  "ok" => true,
                  "result" => %{
                    "stopped" => true,
                    "kind" => "scope_must_change",
                    "detail" => detail
                  }
                })
            }
          ]
        }
      ]

      assert {:ok,
              %Park{
                kind: :scope_must_change,
                detail: ^detail,
                evidence: ["tool_call:c-wrapped"]
              }} = TypedStop.from_messages(messages)
    end

    test "a flat ReqLLM.ToolCall is still read" do
      call = %ReqLLM.ToolCall{
        id: "c-flat",
        type: "function",
        function: %{
          name: "stop",
          arguments:
            Jason.encode!(%{
              "kind" => "test_looks_wrong",
              "detail" => "the test asserts the opposite"
            })
        }
      }

      messages = [
        %{role: :assistant, content: [], tool_calls: [call]},
        %{
          role: :tool,
          tool_call_id: "c-flat",
          content: [
            %{
              text:
                journaled(%{
                  "ok" => true,
                  "result" => %{
                    "stopped" => true,
                    "kind" => "test_looks_wrong",
                    "detail" => "the test asserts the opposite"
                  }
                })
            }
          ]
        }
      ]

      assert {:ok, %Park{kind: :test_looks_wrong, evidence: ["tool_call:c-flat"]}} =
               TypedStop.from_messages(messages)
    end

    test "a failed stop result is not a stop" do
      history = [
        %{
          role: :assistant,
          content: [],
          tool_calls: [
            %{
              id: "c0",
              function: %{name: "stop", arguments: Jason.encode!(Map.new(elem(@stop, 1)))}
            }
          ]
        },
        %{
          role: :tool,
          tool_call_id: "c0",
          content: [
            %{
              text:
                journaled(%{"ok" => false, "error" => "stop_refused: kind must be one of ..."})
            }
          ]
        }
      ]

      assert TypedStop.from_messages(history) == :none
    end

    test "a stop before a person's resume note is not read again" do
      messages = history([@stop]) ++ [%{role: :user, content: [%{text: "The service is back."}]}]
      assert TypedStop.from_messages(messages) == :none

      new_stop =
        {"stop", %{"kind" => "scope_must_change", "detail" => "needs paths outside lib/"}}

      assert {:ok, %Park{kind: :scope_must_change, evidence: ["tool_call:c0"]}} =
               TypedStop.from_messages(messages ++ history([new_stop]))
    end

    test "no stop call is :none" do
      assert TypedStop.from_messages(history([{"read", %{"path" => "a"}, "ok"}])) == :none
      assert TypedStop.from_messages([]) == :none
    end
  end

  describe "the runtime" do
    test "prepare_messages parks the run for a person with the payload, before any model call" do
      messages = history([@stop])

      assert {:park, :needs_person, park} = Harness.AgentRuntime.prepare_messages(%{}, messages)

      assert %Park{
               kind: :environment_broken,
               detail: "the database is not reachable",
               evidence: ["tool_call:c0"]
             } = park
    end
  end

  describe "needed requests" do
    @capability %{
      "what" => "command",
      "name" => "acme-migrate",
      "why" => "the task needs a command this run was not given"
    }

    @scope %{
      "what" => "path",
      "name" => "lib/**",
      "why" => "the change belongs outside the approved scope"
    }

    test "capability_missing and scope_must_change accept 1 to 5 structured entries" do
      assert {:ok, _park, [entry]} =
               TypedStop.new_with_request(%{
                 "kind" => "capability_missing",
                 "detail" => "needs a command",
                 "needed" => [@capability]
               })

      assert entry == @capability

      assert {:ok, _park, [entry]} =
               TypedStop.new_with_request(%{
                 "kind" => "scope_must_change",
                 "detail" => "needs another path",
                 "needed" => [@scope]
               })

      assert entry == @scope

      five = for i <- 1..5, do: %{@capability | "name" => "cmd-#{i}"}

      assert {:ok, _park, entries} =
               TypedStop.new_with_request(%{
                 "kind" => "capability_missing",
                 "detail" => "needs commands",
                 "needed" => five
               })

      assert length(entries) == 5
    end

    test "a stop without needed still works" do
      assert {:ok, %Park{kind: :capability_missing}, []} =
               TypedStop.new_with_request(%{
                 "kind" => "capability_missing",
                 "detail" => "something is missing"
               })

      assert {:ok, %Park{kind: :environment_broken}, []} =
               TypedStop.new_with_request(%{
                 "kind" => "environment_broken",
                 "detail" => "the toolchain is broken",
                 "needed" => nil
               })
    end

    test "needed is refused for the other two kinds, naming needed" do
      for kind <- ["environment_broken", "test_looks_wrong"] do
        assert {:error, reason} =
                 TypedStop.new(%{
                   "kind" => kind,
                   "detail" => "why",
                   "needed" => [@capability]
                 })

        assert reason =~ "needed"
      end
    end

    test "bad entries are refused with a sentence naming the field" do
      cases = [
        {%{"kind" => "capability_missing", "detail" => "why", "needed" => "x"},
         "needed must be a list"},
        {%{
           "kind" => "capability_missing",
           "detail" => "why",
           "needed" => List.duplicate(@capability, 6)
         }, "needed must have 1 to 5"},
        {%{"kind" => "capability_missing", "detail" => "why", "needed" => ["x"]}, "needed[0]"},
        {%{
           "kind" => "capability_missing",
           "detail" => "why",
           "needed" => [%{@capability | "what" => "path"}]
         }, "needed[0].what"},
        {%{
           "kind" => "scope_must_change",
           "detail" => "why",
           "needed" => [%{@scope | "what" => "command"}]
         }, "needed[0].what"},
        {%{
           "kind" => "capability_missing",
           "detail" => "why",
           "needed" => [Map.delete(@capability, "name")]
         }, "needed[0].name"},
        {%{
           "kind" => "capability_missing",
           "detail" => "why",
           "needed" => [Map.put(@capability, "name", " ")]
         }, "needed[0].name"},
        {%{
           "kind" => "capability_missing",
           "detail" => "why",
           "needed" => [Map.put(@capability, "name", String.duplicate("n", 501))]
         }, "needed[0].name"},
        {%{
           "kind" => "capability_missing",
           "detail" => "why",
           "needed" => [Map.put(@capability, "why", String.duplicate("w", 1001))]
         }, "needed[0].why"},
        {%{
           "kind" => "scope_must_change",
           "detail" => "why",
           "needed" => [Map.put(@scope, "name", "/absolute/lib/**")]
         }, "needed[0].name"},
        {%{
           "kind" => "scope_must_change",
           "detail" => "why",
           "needed" => [Map.put(@scope, "name", "../lib/**")]
         }, "needed[0].name"}
      ]

      for {params, field} <- cases do
        assert {:error, reason} = TypedStop.new(params)
        assert reason =~ field
      end
    end

    test "empty needed values are treated as not given for all four kinds" do
      for kind <- TypedStop.kinds(),
          value <- [[], "", nil] do
        assert {:ok, %Park{kind: ^kind}, []} =
                 TypedStop.new_with_request(%{
                   "kind" => Atom.to_string(kind),
                   "detail" => "why",
                   "needed" => value
                 })
      end
    end

    test "needed may be a JSON string list or a single object" do
      list = Jason.encode!([@capability])

      assert {:ok, _park, [entry]} =
               TypedStop.new_with_request(%{
                 "kind" => "capability_missing",
                 "detail" => "why",
                 "needed" => list
               })

      assert entry == @capability

      object = Jason.encode!(@scope)

      assert {:ok, _park, [entry]} =
               TypedStop.new_with_request(%{
                 "kind" => "scope_must_change",
                 "detail" => "why",
                 "needed" => object
               })

      assert entry == @scope

      assert {:ok, _park, [entry]} =
               TypedStop.new_with_request(%{
                 "kind" => "capability_missing",
                 "detail" => "why",
                 "needed" => @capability
               })

      assert entry == @capability

      assert {:error, reason} =
               TypedStop.new_with_request(%{
                 "kind" => "capability_missing",
                 "detail" => "why",
                 "needed" => "[not json]"
               })

      assert reason =~ "needed"
    end

    test "from_messages_with_request returns the validated entries beside the park" do
      stop =
        {"stop",
         %{
           "kind" => "capability_missing",
           "detail" => "needs a command",
           "needed" => [@capability]
         }}

      assert {:ok, %Park{kind: :capability_missing, evidence: ["tool_call:c0"]}, [entry]} =
               TypedStop.from_messages_with_request(history([stop]))

      assert entry == @capability

      assert {:ok, %Park{kind: :environment_broken}, []} =
               TypedStop.from_messages_with_request(history([@stop]))
    end
  end
end
