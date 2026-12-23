defmodule AshAsker.ToolsetReadPathTest do
  @moduledoc """
  The asker's read path, run in this VM: the tools `AshAgent.Run.Toolset.build/3` offers
  the asker over the fixture's types, called the way an agent run's tool loop calls them.

  Every answer a tool gives is checked against the same question answered directly, as
  the grading step's system actor. Refusals and drops are tested first: a read the asker
  may not make, a type whose tool was dropped and a field it may not see must never come
  back as an empty answer or a pass.
  """
  use Fixture.DataCase, async: false

  alias AshAgent.Run.Toolset
  alias AshAsker.Toolset, as: Asker
  alias Fixture.{Grants, Library, Security, Types}

  describe "what is offered, and to whom" do
    test "a person with no role is offered no tool, and the lint says why for each type", %{
      place: place,
      tenant: tenant
    } do
      stranger = Grants.stranger(place)
      toolset = Asker.toolset(stranger, tenant, Fixture.Types.question_types())

      assert toolset.by_name == %{}

      assert {:error, findings} = Asker.lint(Types.asker_types(), toolset, stranger, tenant)

      assert Enum.sort(findings) ==
               Enum.sort(for t <- Types.asker_types(), do: {:missing, t, :not_permitted})

      ProbeLog.record("grant: before provisioning", %{offered: [], lint: findings})
    end

    test "the provisioned grant offers a read of every modelled type and none of a landing type",
         %{place: place, tenant: tenant} do
      %{toolset: toolset, asker: asker} = asker_in(place)

      offered = for {_name, tool} <- toolset.by_name, do: tool.resolved.resource
      assert Enum.sort(offered) == Enum.sort(Types.asker_types())
      assert Enum.all?(toolset.by_name, fn {_name, tool} -> tool.in_loop? end)

      for landing <- Types.landing_types() do
        refute landing in offered
        assert {:error, %Ash.Error.Forbidden{}} = Ash.read(landing, actor: asker, tenant: tenant)
      end

      assert :ok = Asker.lint(Types.asker_types(), toolset, asker, tenant)

      ProbeLog.record("grant: after provisioning", %{
        offered: toolset.by_name |> Map.keys() |> Enum.sort(),
        landing_direct_read: "Forbidden",
        lint: :ok
      })
    end

    test "provisioning twice writes one grant per type", %{place: place, tenant: tenant} do
      Grants.provision_asker(tenant)
      Grants.provision_asker(tenant)

      grants = Security.list_role_privileges!(actor: system(), tenant: tenant, load: [:privilege])
      assert length(grants) == length(Types.asker_types())
      assert Enum.all?(grants, &(&1.depth == :global and &1.privilege.access_right == :read))
      _ = place
    end

    test "the asker cannot read the grant model itself", %{place: place, tenant: tenant} do
      %{asker: asker} = asker_in(place)

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.read(Fixture.Security.RolePrivilege, actor: asker, tenant: tenant)
    end
  end

  describe "refusals" do
    test "a call to a tool that was not offered is refused by the loop's approval rule", %{
      place: place
    } do
      %{toolset: toolset, context: context} = asker_in(place)
      approver = Toolset.approver(toolset)

      assert {:deny, "this tool is not offered"} =
               approver.(%{name: "source_record_read"}, %{})

      assert :ok = approver.(%{name: "tool_read"}, %{})
      assert {:error, :not_offered} = call(toolset, context, "source_record_read", %{})

      ProbeLog.record("refusal: landing tool", %{
        approver: approver.(%{name: "source_record_read"}, %{})
      })
    end

    test "arguments that are not an object, or carry stray keys, are refused, never run", %{
      place: place
    } do
      %{toolset: toolset, context: context} = asker_in(place)

      assert {:error, text} = call(toolset, context, "tool_read", %{"input" => "[]"})
      assert %{"code" => "invalid_arguments"} = Jason.decode!(text)

      assert {:error, text2} = call(toolset, context, "tool_read", %{"category" => "drill"})
      assert %{"code" => "invalid_arguments"} = Jason.decode!(text2)

      assert {:error, text3} =
               call(toolset, context, "tool_read", %{"input" => %{}, "result_type" => "median"})

      assert text3 =~ "result_type"

      ProbeLog.record("refusal: bad arguments", %{
        string_input: Jason.decode!(text),
        stray_key: Jason.decode!(text2),
        unknown_result_type: text3
      })
    end

    test "a write in the toolset is governed: the loop asks, and its callback never runs it",
         %{place: place, tenant: tenant} do
      %{asker: asker, context: context} = asker_in(place)
      [modelled | _] = Types.asker_types()
      create = Ash.Resource.Info.primary_action(modelled, :create)
      target = AshAgent.Invocation.Target.name(modelled, create.name)

      toolset = Toolset.build(%{toolset: [%{"target" => target}]}, asker, tenant)
      [{name, tool}] = Map.to_list(toolset.by_name)
      refute tool.in_loop?
      assert :ask = Toolset.approver(toolset).(%{name: name}, %{})

      [{_req, callback}] = toolset.extra_tools

      assert_raise RuntimeError, ~r/governed and cannot run inside the tool loop/, fn ->
        callback.(%{"input" => %{}}, context)
      end

      ProbeLog.record("refusal: governed write", %{tool: name, approver: :ask, loop: "raises"})
    end
  end

  describe "the effects lint" do
    test "a read with no effects declaration is dropped silently, and the lint names it", %{
      place: place,
      tenant: tenant
    } do
      %{asker: asker} = asker_in(place)
      types = Types.asker_types() ++ [Fixture.Test.Undeclared]
      toolset = Asker.toolset(asker, tenant, types)

      assert map_size(toolset.by_name) == length(Types.asker_types())

      assert {:error, [{:missing, Fixture.Test.Undeclared, :no_effects_declaration}]} =
               Asker.lint(types, toolset, asker, tenant)

      ProbeLog.record("effects lint: silent drop caught", %{
        asked_for: Enum.map(types, &inspect/1),
        offered: toolset.by_name |> Map.keys() |> Enum.sort(),
        lint: Asker.lint(types, toolset, asker, tenant)
      })
    end

    test "a type with no read action is named, not skipped", %{place: place, tenant: tenant} do
      %{asker: asker, toolset: toolset} = asker_in(place)

      assert {:error, [{:missing, Fixture.Test.NoRead, :no_read_action}]} =
               Asker.lint(Types.asker_types() ++ [Fixture.Test.NoRead], toolset, asker, tenant)
    end

    test "an empty toolset never passes", %{place: place, tenant: tenant} do
      %{asker: asker} = asker_in(place)

      assert {:error, findings} = Asker.lint(Types.asker_types(), %Toolset{}, asker, tenant)
      assert length(findings) == length(Types.asker_types())
      assert Enum.all?(findings, &match?({:missing, _type, :not_offered}, &1))
    end

    test "an offered read of a type nobody expected is a finding too", %{
      place: place,
      tenant: tenant
    } do
      %{asker: asker, toolset: toolset} = asker_in(place)
      [expected | others] = Types.asker_types()

      assert {:error, findings} = Asker.lint([expected], toolset, asker, tenant)
      assert Enum.sort(findings) == Enum.sort(for t <- others, do: {:unexpected, t})
    end
  end

  describe "reads" do
    test "filter", %{place: place, tenant: tenant} do
      %{toolset: toolset, context: context} = asker_in(place)

      assert {:ok, page} =
               call(toolset, context, "tool_read", %{
                 "input" => %{},
                 "filter" => %{"category" => %{"eq" => "drill"}},
                 "limit" => 250
               })

      expected =
        for tool <- Library.list_tools!(actor: system(), tenant: tenant),
            tool.category == "drill",
            do: tool.code

      assert expected != []
      assert Enum.sort(for r <- page["results"], do: r["code"]) == Enum.sort(expected)
      refute page["has_more"]

      assert {:ok, across} =
               call(toolset, context, "loan_read", %{
                 "input" => %{},
                 "filter" => %{"tool" => %{"category" => %{"eq" => "drill"}}},
                 "result_type" => "count"
               })

      expected_loans =
        Library.list_loans!(actor: system(), tenant: tenant, load: [:tool])
        |> Enum.count(&(&1.tool.category == "drill"))

      assert across == expected_loans

      ProbeLog.record("filter", %{
        call: %{"filter" => %{"category" => %{"eq" => "drill"}}},
        rows: length(page["results"]),
        expected: length(expected),
        across_relationship: %{got: across, expected: expected_loans}
      })
    end

    # The live check's "which tools are out on loan right now?": the loan read filters on a
    # public attribute's absence (no return date), and a tool read filters across its
    # to-many relationship, matching a tool when any of its loans matches. A path in the
    # condition form ("loans.returned_on") is refused, never read as no filter.
    test "filter on no value, and across a to-many relationship", %{place: place, tenant: tenant} do
      %{toolset: toolset, context: context} = asker_in(place)
      loans = Library.list_loans!(actor: system(), tenant: tenant)
      open = Enum.filter(loans, &is_nil(&1.returned_on))
      assert open != []

      assert {:ok, page} =
               call(toolset, context, "loan_read", %{
                 "input" => %{},
                 "filter" => %{"field" => "returned_on", "operator" => "is_nil", "value" => true},
                 "limit" => 250
               })

      assert Enum.sort(for r <- page["results"], do: r["loan_ref"]) ==
               Enum.sort(for l <- open, do: l.loan_ref)

      assert {:ok, tools} =
               call(toolset, context, "tool_read", %{
                 "input" => %{},
                 "filter" => %{"loans" => %{"returned_on" => %{"is_nil" => true}}},
                 "limit" => 250
               })

      open_tools = open |> Enum.map(& &1.tool_id) |> Enum.uniq()
      assert Enum.sort(for r <- tools["results"], do: r["id"]) == Enum.sort(open_tools)
      refute tools["has_more"]

      assert {:error, refused} =
               call(toolset, context, "tool_read", %{
                 "input" => %{},
                 "filter" => %{
                   "field" => "loans.returned_on",
                   "operator" => "is_nil",
                   "value" => true
                 },
                 "result_type" => "count"
               })

      assert refused =~ "no such field"

      ProbeLog.record("filter: open loans and the tools out on loan", %{
        open_loans: %{got: length(page["results"]), expected: length(open)},
        tools_out: %{got: length(tools["results"]), expected: length(open_tools)},
        condition_path: refused
      })
    end

    test "sort", %{place: place, tenant: tenant} do
      %{toolset: toolset, context: context} = asker_in(place)

      assert {:ok, page} =
               call(toolset, context, "tool_read", %{
                 "input" => %{},
                 "sort" => [
                   %{"field" => "replacement_value", "direction" => "desc"},
                   %{"field" => "code", "direction" => "asc"}
                 ],
                 "limit" => 5
               })

      expected =
        Library.list_tools!(actor: system(), tenant: tenant)
        |> Enum.sort_by(&{Decimal.negate(&1.replacement_value), &1.code}, fn {a, c1}, {b, c2} ->
          case Decimal.compare(a, b) do
            :lt -> true
            :gt -> false
            :eq -> c1 <= c2
          end
        end)
        |> Enum.take(5)
        |> Enum.map(& &1.code)

      assert Enum.map(page["results"], & &1["code"]) == expected
      assert page["has_more"]

      ProbeLog.record("sort", %{
        got: Enum.map(page["results"], &{&1["code"], &1["replacement_value"]}),
        expected: expected
      })
    end

    test "count", %{place: place, tenant: tenant} do
      %{toolset: toolset, context: context} = asker_in(place)

      assert {:ok, open} =
               call(toolset, context, "loan_read", %{
                 "input" => %{},
                 "filter" => %{"returned_on" => %{"is_nil" => true}},
                 "result_type" => "count"
               })

      expected =
        Library.list_loans!(actor: system(), tenant: tenant)
        |> Enum.count(&is_nil(&1.returned_on))

      assert open == expected
      assert expected > 0

      assert {:ok, all} =
               call(toolset, context, "loan_read", %{"input" => %{}, "result_type" => "count"})

      assert all == length(Library.list_loans!(actor: system(), tenant: tenant))

      ProbeLog.record("count", %{open_loans: %{got: open, expected: expected}, all_loans: all})
    end

    test "aggregate", %{place: place, tenant: tenant} do
      %{toolset: toolset, context: context} = asker_in(place)
      loans = Library.list_loans!(actor: system(), tenant: tenant)
      tools = Library.list_tools!(actor: system(), tenant: tenant)

      assert {:ok, sum} =
               call(toolset, context, "loan_read", %{
                 "input" => %{},
                 "result_type" => %{"aggregate" => "sum", "field" => "fee"}
               })

      assert Decimal.equal?(
               Decimal.new(sum),
               Enum.reduce(loans, Decimal.new(0), &Decimal.add(&1.fee, &2))
             )

      member = hd(loans).member_code

      assert {:ok, latest} =
               call(toolset, context, "loan_read", %{
                 "input" => %{},
                 "filter" => %{"member_code" => %{"eq" => member}},
                 "result_type" => %{"aggregate" => "max", "field" => "loaned_on"}
               })

      expected_latest =
        loans
        |> Enum.filter(&(&1.member_code == member))
        |> Enum.map(& &1.loaned_on)
        |> Enum.max(Date)

      assert latest == Date.to_iso8601(expected_latest)

      assert {:ok, avg} =
               call(toolset, context, "tool_read", %{
                 "input" => %{},
                 "filter" => %{"category" => %{"eq" => "saw"}},
                 "result_type" => %{"aggregate" => "avg", "field" => "replacement_value"}
               })

      saws = for t <- tools, t.category == "saw", do: t.replacement_value
      expected_avg = Decimal.div(Enum.reduce(saws, Decimal.new(0), &Decimal.add/2), length(saws))

      # The average of a decimal comes back as a JSON number, not a decimal string:
      # a comparison needs a tolerance.
      assert is_float(avg)
      assert abs(avg - Decimal.to_float(expected_avg)) < 1.0e-6

      ProbeLog.record("aggregate", %{
        sum_fee: sum,
        max_loaned_on_for_one_member: %{member: member, got: latest, expected: expected_latest},
        avg_saw_value: %{
          got: avg,
          got_json_type: "number",
          expected: Decimal.to_string(Decimal.round(expected_avg, 6))
        }
      })
    end
  end

  describe "a field that is not public" do
    test "is never in a row, and filter, sort and aggregate on it are refused", %{place: place} do
      %{toolset: toolset, context: context} = asker_in(place)
      hidden = "service_note"

      assert {:ok, page} = call(toolset, context, "tool_read", %{"input" => %{}, "limit" => 3})
      refute Enum.any?(page["results"], &Map.has_key?(&1, hidden))

      tool = Enum.find(toolset.tools, &(&1.name == "tool_read"))
      refute Jason.encode!(tool.parameter_schema) =~ hidden

      # ash_ai raises "no such field" here, but the text the model reads is a generic
      # "unexpected error": it is refused, and it does not say why.
      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          call(toolset, context, "tool_read", %{
            "input" => %{},
            "result_type" => %{"aggregate" => "max", "field" => hidden}
          })
        end)

      assert {:error, aggregate} = result
      assert aggregate =~ "unexpected error"

      assert {:error, filter} =
               call(toolset, context, "tool_read", %{
                 "input" => %{},
                 "filter" => %{hidden => %{"eq" => "x"}}
               })

      assert {:error, sort} =
               call(toolset, context, "tool_read", %{
                 "input" => %{},
                 "sort" => [%{"field" => hidden, "direction" => "asc"}]
               })

      ProbeLog.record("non-public field", %{
        in_rows: false,
        in_schema: false,
        aggregate: aggregate,
        filter: filter,
        sort: sort
      })
    end
  end

  describe "run_read/3" do
    test "re-runs a recorded read outside the loop and gets the loop's text back", %{
      place: place
    } do
      %{toolset: toolset, context: context} = asker_in(place)
      tool = Toolset.lookup(toolset, "loan_read")

      arguments = %{
        "input" => %{},
        "filter" => %{"returned_on" => %{"is_nil" => true}},
        "sort" => [%{"field" => "loan_ref", "direction" => "asc"}],
        "limit" => 20
      }

      {_req, callback} = Enum.find(toolset.extra_tools, fn {t, _} -> t.name == "loan_read" end)
      assert {:ok, in_loop} = callback.(arguments, context)

      assert Toolset.run_read(tool, %{arguments: arguments}, context) == in_loop
      assert Toolset.run_read(tool, %{arguments: Jason.encode!(arguments)}, context) == in_loop

      ProbeLog.record("run_read re-run", %{
        identical: true,
        identical_from_json_text: true,
        sha256: :crypto.hash(:sha256, in_loop) |> Base.encode16(case: :lower)
      })
    end

    test "re-run as someone without the grant is an error, never an empty answer", %{
      place: place
    } do
      %{toolset: toolset} = asker_in(place)
      tool = Toolset.lookup(toolset, "loan_read")
      stranger = Grants.stranger(place)

      text =
        Toolset.run_read(
          tool,
          %{arguments: %{"input" => %{}, "result_type" => "count"}},
          Asker.context(stranger, place.organization_id)
        )

      refute text == "0"
      assert text =~ ~r/forbidden/i

      ProbeLog.record("run_read as a stranger", %{text: String.slice(text, 0, 300)})
    end
  end
end
