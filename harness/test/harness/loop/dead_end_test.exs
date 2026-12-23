defmodule Harness.Loop.DeadEndTest do
  @moduledoc """
  The dead-end reading. The conversations are built in the journal's shape (`{"value": "<json string>"}`).
  The pattern under test is the recorded casualty: a `test` tool that could not run the task's tests
  answered `exit_status 2` with an empty tail to 21 calls whose `target` changed every time, and later a
  dozen scope refusals for different paths.
  """
  use ExUnit.Case, async: false

  alias Harness.Loop.DeadEnd

  defp journaled(payload), do: Jason.encode!(%{"value" => Jason.encode!(payload)})

  defp history(specs) do
    specs
    |> Enum.with_index()
    |> Enum.flat_map(fn {{name, args, text}, i} ->
      [
        %{
          role: :assistant,
          content: [],
          tool_calls: [%{id: "c#{i}", function: %{name: name, arguments: Jason.encode!(args)}}]
        },
        %{role: :tool, tool_call_id: "c#{i}", content: [%{text: text}]}
      ]
    end)
  end

  defp empty_failure,
    do:
      journaled(%{"ok" => true, "result" => %{"exit_status" => 2, "tail" => "", "total" => nil}})

  defp test_call(i),
    do: {"test", %{"target" => "tests/t#{i}.py", "tag" => "t#{i}"}, empty_failure()}

  defp refusal(i),
    do:
      {"run", %{"verb" => "fs.rm", "params" => %{"paths" => ["tests/__pycache__/#{i}"]}},
       journaled(%{
         "ok" => false,
         "error" =>
           "run_contract: fs.rm: \"tests/__pycache__/#{i}\": outside the mission's write scope"
       })}

  defp edit_ok,
    do:
      {"apply_edit", %{"path" => "pkg/slug.py", "old_text" => "a", "new_text" => "b"},
       journaled(%{"ok" => true, "result" => %{"path" => "pkg/slug.py", "diff" => "..."}})}

  @opts [edits: ["apply_edit"]]

  describe "read/2" do
    test "one failing outcome counts across calls whose arguments all differ" do
      reading = DeadEnd.read(history(for(i <- 1..6, do: test_call(i))), @opts)

      assert reading.repeat == 6
      assert reading.repeat_outcome =~ "test: exit #"
    end

    test "a successful edit starts the count again" do
      msgs = history(for(i <- 1..4, do: test_call(i)) ++ [edit_ok()] ++ [test_call(5)])

      assert DeadEnd.read(msgs, @opts).repeat == 1
    end

    test "different failures do not add up" do
      msgs =
        history(
          for i <- 1..8 do
            {"test", %{"target" => "t"},
             journaled(%{
               "ok" => true,
               "result" => %{"exit_status" => 1, "tail" => "failure number-#{i}x"}
             })}
          end
        )

      # digits are noise, so these are one outcome; the text differs in letters below
      assert DeadEnd.read(msgs, @opts).repeat == 8

      moving =
        history(
          for i <- 1..8 do
            {"test", %{"target" => "t"},
             journaled(%{
               "ok" => true,
               "result" => %{"exit_status" => 1, "tail" => "failure in test_#{<<96 + i>>}"}
             })}
          end
        )

      assert DeadEnd.read(moving, @opts).repeat == 1
    end

    test "a reading tool never counts, however often it comes back empty or failing" do
      empty = journaled(%{"ok" => false, "error" => "not found"})
      msgs = history(for i <- 1..10, do: {"grep", %{"pattern" => "x#{i}"}, empty})

      assert DeadEnd.read(msgs, @opts).repeat == 0
    end

    test "write-scope refusals are counted over the whole run, edits between them included" do
      msgs = history([refusal(1), edit_ok(), refusal(2), edit_ok(), refusal(3)])

      assert DeadEnd.read(msgs, @opts).refused == 3
    end
  end

  describe "verdict/2" do
    test "observe makes nothing of any reading" do
      reading = DeadEnd.read(history(for(i <- 1..9, do: test_call(i))), @opts)

      assert DeadEnd.verdict(reading, :observe) == %{notes: [], stop: nil}
    end

    test "steer speaks from the third repeat and never stops the run" do
      for {n, notes?} <- [{2, false}, {3, true}, {9, true}] do
        reading = DeadEnd.read(history(for(i <- 1..n, do: test_call(i))), @opts)
        verdict = DeadEnd.verdict(reading, :steer)

        assert verdict.stop == nil
        assert verdict.notes != [] == notes?
      end
    end

    test "stop ends the run at the sixth repeat, with the reason" do
      five = DeadEnd.read(history(for(i <- 1..5, do: test_call(i))), @opts)
      six = DeadEnd.read(history(for(i <- 1..6, do: test_call(i))), @opts)

      assert %{stop: nil, notes: [_]} = DeadEnd.verdict(five, :stop)
      assert %{stop: {"dead_end", reason}} = DeadEnd.verdict(six, :stop)
      assert reason =~ "6 times"
    end

    test "a repeated refusal stops sooner than a repeated failure: nothing the model sends changes it" do
      two = DeadEnd.read(history([refusal(1), refusal(2)]), @opts)
      three = DeadEnd.read(history([refusal(1), refusal(2), refusal(3)]), @opts)

      assert %{stop: nil, notes: [note]} = DeadEnd.verdict(two, :stop)
      assert note =~ "outside your write scope"
      assert %{stop: {"dead_end", reason}} = DeadEnd.verdict(three, :stop)
      assert reason =~ "someone with authority"
    end
  end

  test "a run ended as a dead end is reported to a driver as stuck" do
    assert Harness.Drive.blocked_on(%{status: :failed, error_code: "dead_end"}, nil) == "stuck"
    assert "stuck" in Harness.Drive.blocked_on_values()
  end

  describe "the window of a reading" do
    defp note(text), do: %{role: :user, content: [%{text: text}]}

    test "a person's note starts the count again: a resumed run is not parked on what it was parked on" do
      before_note = history(for i <- 1..6, do: test_call(i))
      after_note = history(for i <- 7..8, do: test_call(i))

      assert DeadEnd.read(before_note).repeat == 6

      assert DeadEnd.read(before_note ++ [note("the test command was wrong")] ++ after_note).repeat ==
               2

      # The task is the first user turn and does not cut the run's own calls.
      assert DeadEnd.read([note("the task")] ++ before_note).repeat == 6
    end

    test "scope refusals are counted since the note as well" do
      refused = history(for i <- 1..3, do: refusal(i))

      assert DeadEnd.read(refused).refused == 3
      assert DeadEnd.read(refused ++ [note("scope widened")]).refused == 0
    end
  end

  describe "in the run's loop" do
    setup do
      previous = Application.fetch_env(:harness, :supervision)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:harness, :supervision, value)
          :error -> Application.delete_env(:harness, :supervision)
        end
      end)
    end

    defp steering?(%{role: :user, content: parts}, text),
      do: Enum.any?(List.wrap(parts), &(is_struct(&1) and String.contains?(&1.text || "", text)))

    defp steering?(_message, _text), do: false

    defp prepare(strategy, specs) do
      Application.put_env(:harness, :supervision, strategy)
      Harness.AgentRuntime.prepare_messages(%{id: Ecto.UUID.generate()}, history(specs))
    end

    test "stop parks the run for a person with the reason; the default observes and lets it go on" do
      specs = for i <- 1..6, do: test_call(i)

      assert {:park, :needs_person, "dead_end: " <> reason} = prepare(:stop, specs)
      assert reason =~ "came back 6 times"
      assert {:ok, prepared} = prepare(:observe, specs)
      refute Enum.any?(prepared, &steering?(&1, "same failing result"))
    end

    test "steer adds a note and goes on" do
      assert {:ok, prepared} = prepare(:steer, for(i <- 1..4, do: test_call(i)))
      assert Enum.any?(prepared, &steering?(&1, "same failing result"))
    end

    test "a package guard kill parks under :stop and keeps its fail elsewhere" do
      # Five identical failing calls: the package's loop_repeat stop line (the dead-end
      # reading's own stop is 6, so this kill comes from the package guard, not here).
      same = for _ <- 1..5, do: {"run", %{"cmd" => "make"}, empty_failure()}

      assert {:park, :needs_person, "loop_repeat: " <> reason} = prepare(:stop, same)
      assert reason =~ "5 times"

      assert {:fail, :permanent, "loop_repeat", _reason} = prepare(:observe, same)
    end
  end
end
