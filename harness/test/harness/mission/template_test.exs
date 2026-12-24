defmodule Harness.Mission.TemplateTest do
  @moduledoc """
  Mission templates (#180 stage 1): the declare-time slot contract, strict
  render, and an instance that is a normal approved mission over its own
  digest.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Mission.Template
  alias Harness.Mission.Templates
  alias Harness.Repo

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    # An instance defines a mission for the coder agent; publish a version.
    publish_coder()

    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM agent_missions", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM mission_templates", [])

    on_exit(fn ->
      Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_missions", [])
      Ecto.Adapters.SQL.query(Repo, "DELETE FROM mission_templates", [])
    end)

    :ok
  end

  @goal "Review {{pr_number}} by {{owner}} and leave one note."

  test "declare infers params from the goal text and accepts a full match" do
    {:ok, t} = declare("pr-review", @goal, params: ["pr_number", "owner"], test: "mix test")

    assert Enum.sort(t.params) == ["owner", "pr_number"]
    assert t.test == "mix test"
  end

  test "declare refuses a slot the params do not declare" do
    assert {:error, errors} = declare("bad-1", @goal, params: ["pr_number"], test: "mix test")
    # pr_number is declared; only the undeclared slot is named.
    assert Exception.message(errors) =~ "owner"
  end

  test "declare refuses params the goal text never uses" do
    assert {:error, errors} =
             declare("bad-2", @goal, params: ["pr_number", "owner", "ghost"], test: "mix test")

    assert Exception.message(errors) =~ "ghost"
  end

  test "declare upserts by title" do
    {:ok, _} = declare("dup", @goal, params: ["pr_number", "owner"], test: "mix test")
    {:ok, t} = declare("dup", @goal, params: ["pr_number", "owner"], test: "mix lint")

    assert t.test == "mix lint"
    assert length(templates()) == 1
  end

  test "render substitutes every slot and produces a parseable task" do
    {:ok, t} =
      declare("pr-review", @goal,
        params: ["pr_number", "owner"],
        test: "mix test",
        scope: ["lib/**"]
      )

    {:ok, text} = Templates.render(t, %{"pr_number" => "42", "owner" => "luke"})
    refute text =~ "{{"

    assert {:ok, task} = Harness.Drive.Task.parse(text)
    assert task.goal == "Review 42 by luke and leave one note."
    assert task.test == "mix test"
    assert task.scope == ["lib/**"]
  end

  test "render is strict in both directions" do
    {:ok, t} = declare("pr-review", @goal, params: ["pr_number", "owner"], test: "mix test")

    assert {:error, e1} = Templates.render(t, %{"pr_number" => "42"})
    assert to_string(e1) =~ "missing params: owner"

    assert {:error, e2} =
             Templates.render(t, %{"pr_number" => "42", "owner" => "x", "ghost" => "y"})

    assert to_string(e2) =~ "unknown params: ghost"

    assert {:error, "no such template nope"} = Templates.render("nope", %{})
  end

  test "a read-only template renders read_only with no scope" do
    {:ok, t} = declare("question", "Who owns {{area}}?", params: ["area"])

    {:ok, text} = Templates.render(t, %{"area" => "the mesh"})
    assert {:ok, task} = Harness.Drive.Task.parse(text)
    assert task.read_only
  end

  test "an instance is an approved mission over its own digest" do
    {:ok, t} =
      declare("pr-review", @goal,
        params: ["pr_number", "owner"],
        test: "mix test",
        scope: ["lib/**"]
      )

    assert {:ok, mission} =
             Templates.instance(t, %{"pr_number" => "7", "owner" => "luke"}, "inst-1")

    # to_item keys the catalogue entry "adhoc/" <> key; the rendered goal
    # rides the item, not the mission row — the mission digests the criteria
    # and the write scope, which is what approval covers.
    assert mission.status == :approved

    assert mission.goal_item ==
             "adhoc/template/pr-review/" <> digest(%{"owner" => "luke", "pr_number" => "7"})

    probe =
      Enum.find(mission.criteria, fn c ->
        c["wording"] =~ "test command"
      end)

    assert [%{"command" => "mix test", "type" => "probe"}] = probe["observe"]
    assert mission.write_scope["paths"] == ["lib/**"]
  end

  test "different params are a different catalogue key, the same params share one" do
    {:ok, t} =
      declare("pr-review", @goal,
        params: ["pr_number", "owner"],
        test: "mix test",
        scope: ["lib/**"]
      )

    {:ok, m1} = Templates.instance(t, %{"pr_number" => "7", "owner" => "luke"}, "inst-1")
    {:ok, m2} = Templates.instance(t, %{"pr_number" => "8", "owner" => "luke"}, "inst-2")
    {:ok, m3} = Templates.instance(t, %{"pr_number" => "7", "owner" => "luke"}, "inst-3")

    assert m1.goal_item != m2.goal_item
    assert m3.goal_item == m1.goal_item
    assert m1.status == :approved
  end

  test "the cli adds, lists, renders and instances a template" do
    goal_file = Path.join(Harness.TestTmp.dir("template-goal"), "goal.md")
    File.mkdir_p!(Path.dirname(goal_file))
    File.write!(goal_file, "Document {{feature}} for {{team}}.")

    assert {0, json} =
             Harness.Drive.CLI.run([
               "template",
               "add",
               "feature-doc",
               "--goal-file",
               goal_file,
               "--test",
               "mix test",
               "--scope",
               "docs/**,lib/**"
             ])

    assert json =~ "feature"
    assert json =~ "team"

    assert {0, json} = Harness.Drive.CLI.run(["templates", "ls"])
    assert json =~ "feature-doc"

    assert {0, json} =
             Harness.Drive.CLI.run([
               "template",
               "render",
               "feature-doc",
               "--params",
               "feature=mesh,team=core"
             ])

    assert json =~ "Document mesh for core."

    assert {1, _} =
             Harness.Drive.CLI.run([
               "template",
               "render",
               "feature-doc",
               "--params",
               "feature=mesh"
             ])

    assert {0, json} =
             Harness.Drive.CLI.run([
               "mission-from",
               "feature-doc",
               "--params",
               "feature=mesh,team=core"
             ])

    assert json =~ "mission"

    assert {1, _} =
             Harness.Drive.CLI.run([
               "mission-from",
               "missing-template",
               "--params",
               "feature=mesh,team=core"
             ])

    File.rm(goal_file)
  end

  # -- helpers ---------------------------------------------------------------

  defp declare(title, goal, opts) do
    attrs =
      %{
        title: title,
        goal_text: goal,
        params: Keyword.fetch!(opts, :params),
        test: opts[:test],
        scope: opts[:scope] || []
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    Template
    |> Ash.Changeset.for_create(:declare, attrs)
    |> Ash.create(authorize?: false)
  end

  defp templates do
    Template |> Ash.read!(authorize?: false)
  end

  defp publish_coder do
    alias Harness.Execution.{AgentVersion, Identity}
    owner = Identity.owner_actor()

    existing = AgentVersion |> Ash.Query.filter(key == "coder") |> Ash.read!(authorize?: false)

    if Enum.any?(existing, &(&1.status == :published or &1.published_at)) do
      :ok
    else
      {:ok, draft} =
        Ash.create(
          AgentVersion,
          %{
            key: "coder",
            instructions: "SYNTHETIC: template test agent.",
            model_profile: "default",
            toolset: [],
            limits: %{
              max_steps: 20,
              max_tool_calls: 20,
              deadline: 600,
              token_budget: 100_000,
              max_repairs: 2
            },
            output_type: "string"
          },
          action: :create_draft,
          actor: owner
        )

      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: owner
      )
    end
  end

  defp digest(params) do
    :crypto.hash(:sha256, :erlang.term_to_binary(Map.to_list(params) |> Enum.sort()))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end
end
