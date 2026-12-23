defmodule Fixture.AskTest do
  @moduledoc """
  The asker end to end, with a scripted model in place of the provider: the version built
  from the overlay, one run per question, the evidence re-run, and the record written for
  the grader. Then the refusals: a guess, a tool outside the ontology set, a citation the
  reads do not back, and a live run with no approval, no key or no room under the cap.
  """
  use Fixture.DataCase, async: false

  alias AshAcceptance.AgentRun
  alias AshAsker.{Address, Spend}
  alias AshAsker.{Command, Overlay}
  alias Fixture.Library
  alias Fixture.Test.ScriptedModel

  @transcript Path.expand("../fixtures/transcripts/hand_fixture.json", __DIR__)

  setup do
    ScriptedModel.script!([])
    :ok
  end

  defp prepared(place) do
    {:ok, setup} = AshAsker.prepare(place)
    setup
  end

  defp check(record, id) do
    check = Enum.find(record.checks, &(&1["id"] == id))
    Map.put(check, "output", Jason.decode!(check["output"]))
  end

  defp landing_modules, do: Enum.map(Fixture.Types.landing_types(), &inspect/1)

  defp key(stream, id), do: "source=toollib;stream=#{stream};external_id=#{id};region=main"

  defp addr(setup, key) do
    {:ok, address} = Address.of_key(key, setup.base)
    address
  end

  defp addrs(setup, keys), do: keys |> Enum.map(&addr(setup, &1)) |> Enum.sort()

  defp keys(rows), do: for(row <- rows, o <- row.origins, do: o["source_record_id"])

  describe "the version" do
    test "is built from the overlay alone: a read of every modelled type, none of a landing type" do
      document = Overlay.regenerate()
      content = AshAsker.version_content(document)

      targets = Enum.map(content.toolset, & &1["target"])

      assert Enum.sort(targets) ==
               Enum.sort(
                 for type <- Fixture.Types.asker_types(),
                     do: "#{inspect(type)}.#{Ash.Resource.Info.primary_action(type, :read).name}"
               )

      for landing <- landing_modules() do
        refute Enum.any?(targets, &String.starts_with?(&1, landing <> "."))
        refute content.instructions =~ landing
      end

      for %{"module" => module} <- Overlay.question_entries(document),
          do: assert(content.instructions =~ module)

      assert content.output_type == "AshAsker.Answer"
      assert content.model_profile == AshAsker.Execution.Runtime.profile()
    end

    test "the instructions say what to cite, in what form, and how to filter across a relationship" do
      document = Overlay.regenerate()
      instructions = AshAsker.version_content(document).instructions

      # What to cite, and in what form: the origins' source keys, copied exactly; never an id.
      assert instructions =~ "copied exactly as the row shows it"
      assert instructions =~ "An answer that is not a gap\n   must cite"
      assert instructions =~ "A row's `id` is not a key"

      assert instructions =~
               ~s({"answer": <value>, "refs": ["<source_record_id>", ...], "gap": null})

      # How to filter: in the read, on a field, and nested under a relationship's name, with
      # every relationship the overlay gives a question type named in the type list.
      assert instructions =~ ~s({"field": "<field>", "operator": "is_nil", "value": true})
      assert instructions =~ ~s({"<relationship>": {"<field>": {"<operator>": <value>}}})

      for entry <- Overlay.question_entries(document), rel <- entry["relationships"] || [] do
        assert instructions =~ "#{rel["name"]} (#{rel["type"]}, #{rel["destination"]})"
      end
    end

    test "the same overlay gives the same published version" do
      document = Overlay.regenerate()
      first = AshAsker.ensure_version!(document)
      assert first.status == :published
      assert AshAsker.ensure_version!(document).id == first.id
    end
  end

  describe "four questions from a fixed transcript" do
    test "each gives one record with its answer, its calls and its evidence, as addresses", %{
      place: place,
      tenant: tenant
    } do
      transcript = ScriptedModel.transcript(@transcript)
      ScriptedModel.transcript!(transcript)
      setup = prepared(place)

      records =
        for question <- transcript["questions"] do
          {record, run} = AshAsker.ask(setup, question)
          assert run.mode == :eval
          {question["id"], record}
        end
        |> Map.new()

      # Every model call was offered the modelled types' reads and nothing else.
      requests = ScriptedModel.requests()
      assert length(requests) == 9
      assert Enum.all?(requests, &(Enum.sort(&1.tools) == ["loan_read", "tool_read"]))

      system = [actor: system(), tenant: tenant]
      loans = Library.list_loans!(system)
      tools = Library.list_tools!(system)

      # A count: the answer, citing every row it counted, read as rows after the count.
      out = records["loans-still-out"]
      still_out = addrs(setup, keys(Enum.filter(loans, &is_nil(&1.returned_on))))
      assert %{status: "completed", agent: "ash_asker.asker"} = out
      assert out.answer == %{"answer" => length(still_out), "refs" => still_out, "gap" => nil}
      assert out.refs == still_out

      assert Enum.all?(out.refs, &String.starts_with?(&1, "https://toollib.example/seed-1/loan/"))

      assert [
               %{"name" => "loan_read", "args" => %{"result_type" => "count"}},
               %{"name" => "loan_read", "ok" => true, "target" => "Fixture.Library.Loan.read"}
             ] = out.tool_calls

      assert check(out, "read_backed")["exit"] == 0

      assert %{"exit" => 0, "output" => %{"cited" => 20, "uncited" => false, "unconfirmed" => []}} =
               check(out, "evidence")

      # A set of records: its members and its citations are the records' addresses.
      drills = records["drills-at-north"]

      expected =
        addrs(
          setup,
          keys(Enum.filter(tools, &(&1.category == "drill" and &1.branch_code == "NORTH")))
        )

      assert Enum.sort(drills.answer["answer"]) == expected
      assert Enum.sort(drills.answer["refs"]) == expected
      assert drills.answer["refs"] -- drills.refs == []

      assert %{"exit" => 0, "output" => %{"cited" => 3, "unconfirmed" => []}} =
               check(drills, "evidence")

      # Across a relationship: the tools with an open loan, in one filtered read of tools.
      loaned = records["tools-out-on-loan"]
      open_tool_ids = for l <- loans, is_nil(l.returned_on), uniq: true, do: l.tool_id
      expected = addrs(setup, keys(Enum.filter(tools, &(&1.id in open_tool_ids))))

      assert [%{"name" => "tool_read", "ok" => true, "args" => %{"filter" => %{"loans" => _}}}] =
               loaned.tool_calls

      assert Enum.sort(loaned.answer["answer"]) == expected
      assert loaned.refs == expected

      assert %{"exit" => 0, "output" => %{"reads" => 1, "rows" => 17}} =
               check(loaned, "evidence")

      # What no type holds is a gap, not a guess.
      shelf = records["shelf-of-tool"]
      assert shelf.answer == %{"answer" => nil, "refs" => [], "gap" => "not_recorded"}
      assert [%{"name" => "tool_read", "ok" => true}] = shelf.tool_calls
      assert check(shelf, "read_backed")["exit"] == 0
      assert check(shelf, "evidence")["exit"] == 0

      # Each record is an AgentRun as the grader reads it, and reads back the same; every
      # address in it parses as one, under the slice's base.
      for {_id, record} <- records do
        assert record.invocations == []
        assert record.records == []

        for text <- record.refs ++ record.answer["refs"] do
          assert {:ok, %{id: [{"external_id", _}, {"region", _}, {"source", "toollib"}, _]}} =
                   AshProvenance.Address.parse(text, base: setup.base)
        end

        assert AgentRun.new!(record |> AgentRun.to_json() |> Jason.encode!() |> Jason.decode!()) ==
                 record
      end
    end
  end

  describe "citing" do
    test "an uncited answer is sent back saying what to cite, and the cited one is kept", %{
      place: place,
      tenant: tenant
    } do
      call = %{"input" => %{}, "filter" => %{"category" => %{"eq" => "ladder"}}, "limit" => 250}

      ladders =
        Library.list_tools!(
          actor: system(),
          tenant: tenant,
          query: [filter: [category: "ladder"]]
        )

      ScriptedModel.script!([
        {:tools, [{"call-1", "tool_read", call}]},
        {:text, Jason.encode!(%{"answer" => length(ladders), "refs" => [], "gap" => nil})},
        {:text,
         Jason.encode!(%{"answer" => length(ladders), "refs" => keys(ladders), "gap" => nil})}
      ])

      setup = prepared(place)

      {record, run} =
        AshAsker.ask(setup, %{"id" => "ladders", "text" => "How many ladders are there?"})

      assert run.status == :completed
      assert run.repair_count == 1

      repair = ScriptedModel.requests() |> List.last() |> Map.fetch!(:messages) |> List.last()
      repair = Enum.map_join(repair.content, & &1.text)
      assert repair =~ ~s("refs" is empty: cite the source_record_id of every row)

      assert record.answer["refs"] == addrs(setup, keys(ladders))
      assert %{"exit" => 0, "output" => %{"uncited" => false}} = check(record, "evidence")
    end

    test "an answer that never cites is recorded with its value, no gap, and failing evidence",
         %{place: place} do
      uncited = Jason.encode!(%{"answer" => 40, "refs" => [], "gap" => nil})

      ScriptedModel.script!([
        {:tools, [{"call-1", "tool_read", %{"input" => %{}, "result_type" => "count"}}]},
        {:text, uncited},
        {:text, uncited},
        {:text, uncited}
      ])

      setup = prepared(place)

      {record, run} =
        AshAsker.ask(setup, %{"id" => "count", "text" => "How many tools are there?"})

      assert run.status == :failed
      assert run.error_code == "output_uncastable"
      assert record.answer == %{"answer" => 40, "refs" => [], "gap" => nil}
      assert check(record, "read_backed")["exit"] == 0

      assert %{"exit" => 1, "output" => %{"uncited" => true, "cited" => 0}} =
               check(record, "evidence")
    end

    test "an empty answer may cite nothing", %{place: place} do
      ScriptedModel.script!([
        {:tools,
         [
           {"call-1", "loan_read",
            %{"input" => %{}, "filter" => %{"loan_ref" => %{"eq" => "no-such-loan"}}}}
         ]},
        {:text, ~s({"answer": [], "refs": [], "gap": null})}
      ])

      setup = prepared(place)
      {record, _run} = AshAsker.ask(setup, %{"id" => "none", "text" => "Which such loans?"})

      assert record.answer == %{"answer" => [], "refs" => [], "gap" => nil}
      assert %{"exit" => 0, "output" => %{"uncited" => false}} = check(record, "evidence")
    end

    test "addresses are under the slice the asker is prepared for", %{place: place} do
      {:ok, setup} = AshAsker.prepare(place, Overlay.regenerate(), slice: "seed-7")
      assert setup.base == "https://toollib.example/seed-7"

      assert addr(setup, key("tools", "T0001")) ==
               "https://toollib.example/seed-7/tool/external_id=T0001;region=main;source=toollib;stream=tools"

      assert {:error, why} = AshAsker.prepare(place, Overlay.regenerate(), slice: "a/b")
      assert why =~ "one URI path segment"
    end
  end

  describe "refusals" do
    test "an answer that rests on no read is recorded as a gap, not passed on", %{place: place} do
      ScriptedModel.script!([
        {:text, Jason.encode!(%{"answer" => 7, "refs" => [key("tools", "T0001")], "gap" => nil})}
      ])

      setup = prepared(place)

      {record, _run} =
        AshAsker.ask(setup, %{"id" => "guess", "text" => "How many ladders are there?"})

      assert record.status == "completed"
      assert record.answer == %{"answer" => nil, "refs" => [], "gap" => "failed"}
      assert record.tool_calls == []
      assert record.refs == []

      assert %{"exit" => 1, "output" => %{"said" => %{"answer" => 7}}} =
               check(record, "read_backed")
    end

    test "a tool outside the ontology set is refused, never run, and the record says so", %{
      place: place
    } do
      [landing_tool] =
        for type <- Fixture.Types.landing_types(),
            do:
              AshAgent.Run.Toolset.tool_name(
                type,
                Ash.Resource.Info.primary_action(type, :read).name
              )

      ScriptedModel.script!([
        {:tools, [{"call-landing", landing_tool, %{"input" => %{}}}]},
        {:text, ~s({"answer": null, "refs": [], "gap": "unreadable"})}
      ])

      setup = prepared(place)

      {record, _run} =
        AshAsker.ask(setup, %{"id" => "raw", "text" => "What did the source send?"})

      assert [%{"name" => ^landing_tool, "ok" => false, "target" => nil}] = record.tool_calls
      assert record.refs == []
      refute landing_tool in hd(ScriptedModel.requests()).tools

      # A refused tool is not a read of the ontology, so the gap it gave is not passed on.
      assert record.answer["gap"] == "failed"

      assert %{"exit" => 1, "output" => %{"said" => %{"gap" => "unreadable"}}} =
               check(record, "read_backed")

      assert %{"exit" => 0, "output" => %{"reads" => 0}} = check(record, "evidence")
    end

    test "a gap given without any read is recorded as failed, not as a grounded gap", %{
      place: place
    } do
      ScriptedModel.script!([{:text, ~s({"answer": null, "refs": [], "gap": "not_recorded"})}])
      setup = prepared(place)

      {record, _run} =
        AshAsker.ask(setup, %{"id" => "lazy-gap", "text" => "On which shelf is tool T0001 kept?"})

      assert record.tool_calls == []
      assert record.answer == %{"answer" => nil, "refs" => [], "gap" => "failed"}

      assert %{"exit" => 1, "output" => %{"said" => %{"gap" => "not_recorded"}}} =
               check(record, "read_backed")
    end

    test "a gap after a read of an offered tool is passed on", %{place: place} do
      ScriptedModel.script!([
        {:tools,
         [{"call-1", "tool_read", %{"input" => %{}, "filter" => %{"code" => %{"eq" => "T0001"}}}}]},
        {:text, ~s({"answer": null, "refs": [], "gap": "not_recorded"})}
      ])

      setup = prepared(place)
      {record, _run} = AshAsker.ask(setup, %{"id" => "gap", "text" => "On which shelf is T0001?"})

      assert record.answer == %{"answer" => nil, "refs" => [], "gap" => "not_recorded"}
      assert %{"exit" => 0, "output" => %{"tried" => 1}} = check(record, "read_backed")
    end

    test "an answer resting only on reads that returned no row is not passed on", %{
      place: place
    } do
      ScriptedModel.script!([
        {:tools,
         [
           {"call-1", "loan_read",
            %{"input" => %{}, "filter" => %{"loan_ref" => %{"eq" => "no-such-loan"}}}}
         ]},
        {:text,
         Jason.encode!(%{"answer" => 42, "refs" => [key("loans", "L000001")], "gap" => nil})}
      ])

      setup = prepared(place)
      {record, _run} = AshAsker.ask(setup, %{"id" => "empty", "text" => "How many loans?"})

      assert [%{"name" => "loan_read", "ok" => true}] = record.tool_calls
      assert record.answer == %{"answer" => nil, "refs" => [], "gap" => "failed"}

      assert %{"exit" => 1, "output" => %{"rows" => 0, "said" => %{"answer" => 42}}} =
               check(record, "read_backed")
    end

    test "an empty answer may rest on a read that returned no row", %{place: place} do
      ScriptedModel.script!([
        {:tools,
         [
           {"call-1", "loan_read",
            %{"input" => %{}, "filter" => %{"loan_ref" => %{"eq" => "no-such-loan"}}}}
         ]},
        {:text, ~s({"answer": 0, "refs": [], "gap": null})}
      ])

      setup = prepared(place)
      {record, _run} = AshAsker.ask(setup, %{"id" => "zero", "text" => "How many such loans?"})

      assert record.answer == %{"answer" => 0, "refs" => [], "gap" => nil}
      assert check(record, "read_backed")["exit"] == 0
    end

    test "a row read's refs are the page the model was shown, not every matching row", %{
      place: place
    } do
      ScriptedModel.script!([
        {:tools,
         [
           {"call-1", "loan_read",
            %{
              "input" => %{},
              "limit" => 1,
              "sort" => [%{"field" => "loan_ref", "direction" => "asc"}]
            }}
         ]},
        {:text,
         Jason.encode!(%{"answer" => 1, "refs" => [key("loans", "L000001")], "gap" => nil})}
      ])

      setup = prepared(place)
      {record, _run} = AshAsker.ask(setup, %{"id" => "one-row", "text" => "Show me one loan."})

      assert [one] = record.refs
      assert one == addr(setup, key("loans", "L000001"))
      assert %{"exit" => 0, "output" => %{"reads" => 1, "rows" => 1}} = check(record, "evidence")
    end

    test "a key cited twice that the reads return is confirmed", %{place: place} do
      key = key("tools", "T0001")

      ScriptedModel.script!([
        {:tools,
         [{"call-1", "tool_read", %{"input" => %{}, "filter" => %{"code" => %{"eq" => "T0001"}}}}]},
        {:text, Jason.encode!(%{"answer" => ["T0001"], "refs" => [key, key], "gap" => nil})}
      ])

      setup = prepared(place)
      {record, _run} = AshAsker.ask(setup, %{"id" => "twice", "text" => "Which tool is T0001?"})

      assert record.refs == [addr(setup, key)]
      assert record.answer["refs"] == [addr(setup, key), addr(setup, key)]
      assert %{"exit" => 0, "output" => %{"unconfirmed" => []}} = check(record, "evidence")
    end

    test "a cited key the reads do not return fails the evidence check", %{place: place} do
      ScriptedModel.script!([
        {:tools,
         [{"call-1", "tool_read", %{"input" => %{}, "filter" => %{"code" => %{"eq" => "T0001"}}}}]},
        {:text,
         Jason.encode!(%{
           "answer" => ["T0001"],
           "refs" => [key("tools", "T9999")],
           "gap" => nil
         })}
      ])

      setup = prepared(place)
      {record, _run} = AshAsker.ask(setup, %{"id" => "bad-ref", "text" => "Which tool is T0001?"})

      assert %{"exit" => 1, "output" => %{"unconfirmed" => [unconfirmed]}} =
               check(record, "evidence")

      assert unconfirmed == addr(setup, key("tools", "T9999"))
      assert record.refs == [addr(setup, key("tools", "T0001"))]
    end

    test "a run stopped by the cap is cancelled and gives no answer", %{place: place} do
      ScriptedModel.script!([{:text, ~s({"answer": 1, "refs": [], "gap": null})}])
      setup = prepared(place)

      {record, run} =
        AshAsker.ask(setup, %{"id" => "capped", "text" => "How many?"},
          before_step: fn _run -> {:stop, :cap} end
        )

      assert run.status == :cancelled
      assert record.status == "cancelled"
      assert record.answer == nil
      assert ScriptedModel.requests() == []
    end
  end

  describe "the live command" do
    setup do
      dir = Path.join(System.tmp_dir!(), "fixture-ask-#{System.unique_integer([:positive])}")
      questions = Path.join(dir, "questions.jsonl")
      File.mkdir_p!(dir)

      File.write!(questions, """
      {"id": "loans-still-out", "text": "How many loans have not been returned?"}
      {"id": "shelf-of-tool", "text": "On which shelf is tool T0001 kept?"}
      """)

      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir, questions: questions, out: Path.join(dir, "out")}
    end

    defp quiet(_line), do: :ok

    defp env(vars), do: fn name -> Map.get(vars, name) end

    defp refused(argv, getenv) do
      Command.run(argv,
        guard: fn -> Spend.guard(getenv) end,
        shell: &quiet/1,
        bootstrap: &Fixture.AskerHost.bootstrap/0
      )
    end

    defp nothing_happened(out) do
      assert ScriptedModel.requests() == []
      assert Fixture.Repo.aggregate("agent_runs", :count) == 0
      assert Fixture.Repo.aggregate("agent_versions", :count) == 0
      refute File.exists?(out)
    end

    test "refuses without the owner's approval, before any call", %{questions: q, out: out} do
      assert {:error, message} =
               refused(
                 ["--questions", q, "--out", out],
                 env(%{"OPENROUTER_API_KEY" => "placeholder"})
               )

      assert message =~ "HARNESS_CLOUD_APPROVED=openrouter"
      nothing_happened(out)
    end

    test "refuses without the key, before any call", %{questions: q, out: out} do
      assert {:error, message} =
               refused(
                 ["--questions", q, "--out", out],
                 env(%{"HARNESS_CLOUD_APPROVED" => "openrouter"})
               )

      assert message =~ "OPENROUTER_API_KEY is not set"
      nothing_happened(out)
    end

    test "prints the estimate and refuses when it is over the cap", %{questions: q, out: out} do
      parent = self()

      assert {:error, message} =
               Command.run(["--questions", q, "--out", out, "--max-cost-usd", "0.01"],
                 bootstrap: &Fixture.AskerHost.bootstrap/0,
                 guard: fn -> flunk("the guard runs after the cap") end,
                 shell: fn line ->
                   send(parent, {:printed, line})
                   :ok
                 end
               )

      assert message =~ "over the cap"
      assert_received {:printed, printed}
      assert printed =~ "$0.15/M input tokens, $0.6/M output tokens"
      assert printed =~ "estimated cost, at most: $0.1800"
      assert printed =~ "hard cap: $0.0100"
      nothing_happened(out)
    end

    test "a tenant the task did not load needs a slice", %{questions: q, out: out} do
      assert {:error, message} =
               refused(
                 ["--questions", q, "--out", out, "--tenant", Ash.UUID.generate()],
                 env(%{})
               )

      assert message =~ "give --tenant and --slice together"
      nothing_happened(out)
    end

    test "a question still holding a slot is refused", %{dir: dir, out: out} do
      path = Path.join(dir, "slots.jsonl")
      File.write!(path, ~s({"id": "x", "text": "How many notices were open at {instant}?"}\n))

      assert {:error, message} = refused(["--questions", path, "--out", out], env(%{}))
      assert message =~ "still holds a slot"
      nothing_happened(out)
    end

    test "with the guard passed, writes one record per question, the overlay and a summary", %{
      questions: q,
      out: out
    } do
      transcript = ScriptedModel.transcript(@transcript)

      ScriptedModel.transcript!(%{
        "questions" =>
          Enum.filter(
            transcript["questions"],
            &(&1["id"] in ["loans-still-out", "shelf-of-tool"])
          )
      })

      assert {:ok, summary} =
               Command.run(["--questions", q, "--out", out],
                 bootstrap: &Fixture.AskerHost.bootstrap/0,
                 guard: fn -> :ok end,
                 shell: &quiet/1
               )

      assert Enum.map(summary["questions"], & &1["id"]) == ["loans-still-out", "shelf-of-tool"]
      assert Enum.all?(summary["questions"], &(&1["status"] == "completed"))
      assert summary["model"] == "deepseek/deepseek-v4.1-flash-1214"
      assert summary["tokens"] == %{"input" => 2_000, "output" => 300}
      assert summary["address_base"] == "https://toollib.example/seed-1"

      for %{"id" => id, "record_sha256" => sha} <- summary["questions"] do
        record =
          out |> Path.join("#{id}.json") |> File.read!() |> Jason.decode!() |> AgentRun.new!()

        assert AgentRun.digest(record) == sha
      end

      overlay = out |> Path.join("overlay.json") |> File.read!() |> Jason.decode!()
      assert overlay["digest"] == summary["overlay_digest"]
      assert File.exists?(Path.join(out, "ask.json"))
    end
  end

  describe "the runtime" do
    test "the configured model is an inline OpenRouter spec ReqLLM accepts, with no network" do
      config = Application.fetch_env!(:ash_asker, :runtime)
      assert config[:model] == "deepseek/deepseek-v4.1-flash-1214"
      assert {:ok, _model} = ReqLLM.model(%{id: config[:model], provider: config[:provider]})
    end

    test "the real client is refused without approval, whatever started the run" do
      config = Application.fetch_env!(:ash_asker, :runtime)

      Application.put_env(
        :ash_asker,
        :runtime,
        Keyword.put(config, :req_llm, ReqLLM)
      )

      on_exit(fn -> Application.put_env(:ash_asker, :runtime, config) end)

      assert Spend.guard() != :ok

      assert {:error, :not_approved} =
               AshAsker.Execution.Runtime.loop_options(%{model_profile: "asker"}, nil, "run:x:1")
    end

    test "the real client is refused without the key, even with approval" do
      config = Application.fetch_env!(:ash_asker, :runtime)
      key_env = config[:api_key_env]
      approval = Spend.approval_env()
      saved = for name <- [key_env, approval], into: %{}, do: {name, System.get_env(name)}

      Application.put_env(
        :ash_asker,
        :runtime,
        Keyword.put(config, :req_llm, ReqLLM)
      )

      System.put_env(approval, Spend.provider())
      System.delete_env(key_env)

      on_exit(fn ->
        Application.put_env(:ash_asker, :runtime, config)

        for {name, value} <- saved,
            do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
      end)

      assert {:error, :api_key_missing} =
               AshAsker.Execution.Runtime.loop_options(%{model_profile: "asker"}, nil, "run:x:1")
    end
  end
end
