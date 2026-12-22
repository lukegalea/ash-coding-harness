Code.require_file("../../../../priv/bench/ontology/cq/cq_lib.exs", __DIR__)

defmodule Harness.Bench.CqSetTest do
  @moduledoc """
  The CQ template record, its acceptance lock and the run-record admission
  (`priv/bench/ontology/cq`). Every refusal is tested before the path that
  passes: a malformed, missing, edited or unknown input must never read as
  valid, current or admitted.
  """

  use ExUnit.Case, async: true

  alias Harness.Bench.Cq
  alias Harness.Bench.Cq.{Lock, Root, RunRecord, Template}

  @smoke Path.join(Cq.dir(), "smoke")

  defp smoke_templates do
    @smoke
    |> Path.join("dev.jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp template(id \\ "open-notices-as-of"),
    do: Enum.find(smoke_templates(), &(&1["id"] == id))

  # A copy of the smoke root (templates and lock) to edit.
  defp copy_smoke do
    dir = Harness.TestTmp.setup_dir("cq-root")
    File.cp_r!(@smoke, dir)
    dir
  end

  defp write_templates(dir, templates, split \\ "dev") do
    File.write!(
      Path.join(dir, "#{split}.jsonl"),
      Enum.map_join(templates, "", &(Jason.encode!(&1) <> "\n"))
    )
  end

  defp edit(dir, id, fun) do
    write_templates(
      dir,
      Enum.map(smoke_templates(), fn t -> if t["id"] == id, do: fun.(t), else: t end)
    )
  end

  defp sealed_root(templates) do
    dir = Harness.TestTmp.setup_dir("cq-sealed")

    File.write!(
      Path.join(dir, "root.json"),
      ~s({"format": 1, "task": "smoke", "item": "cq/smoke", "visibility": "sealed"})
    )

    write_templates(dir, templates, "held_out")
    dir
  end

  describe "a template record refused" do
    test "a field the schema does not know" do
      assert [_ | _] = Template.problems(Map.put(template(), "answer", 3))
    end

    test "each required field missing" do
      for field <- ~w(id version split text slots archetype answer_type normalise tolerance
                      rule min_evidence presuppositions expected_gap) do
        assert [_ | _] = Template.problems(Map.delete(template(), field)), field
      end
    end

    test "a version below one, an unknown split and an unknown answer type" do
      assert [_ | _] = Template.problems(%{template() | "version" => 0})
      assert [_ | _] = Template.problems(%{template() | "split" => "test"})
      assert [_ | _] = Template.problems(%{template() | "answer_type" => "number"})
    end

    test "a gap CQ with no expected gap, and an expected gap on an answerable CQ" do
      gap = template("first-shelf-of-item")
      assert [_ | _] = Template.problems(%{gap | "expected_gap" => nil})
      assert [_ | _] = Template.problems(%{template() | "expected_gap" => "not_recorded"})
      assert [_ | _] = Template.problems(%{gap | "expected_gap" => "lost"})
    end

    test "a gap CQ that asks for evidence, and an answer that cites no stream" do
      gap = template("first-shelf-of-item")

      assert [_ | _] =
               Template.problems(%{
                 gap
                 | "min_evidence" => %{"basis" => "rows", "streams" => ["items"]}
               })

      assert [_ | _] =
               Template.problems(%{
                 template()
                 | "min_evidence" => %{"basis" => "rows", "streams" => []}
               })
    end

    test "a duration with no tolerance, and a count with one" do
      duration = %{template() | "answer_type" => "duration", "tolerance" => nil}
      assert [_ | _] = Template.problems(duration)
      assert [_ | _] = Template.problems(%{template() | "tolerance" => %{"abs" => 1}})
      assert [_ | _] = Template.problems(%{duration | "tolerance" => %{"unit" => "hours"}})
    end

    test "a placeholder with no slot, a slot the text never names, and a stray brace" do
      assert ["/text: {member} names no declared slot"] =
               Template.problems(%{
                 template()
                 | "text" => "How many notices did {member} get at {instant}?"
               })

      assert ["/slots: instant is declared but the text never names it"] =
               Template.problems(%{template() | "text" => "How many notices are open now?"})

      assert ["/text: a brace that is not a {slot} placeholder"] =
               Template.problems(%{
                 template()
                 | "text" => "How many notices were open at {instant} {Item}?"
               })
    end

    test "something that is not an object" do
      assert [_ | _] = Template.problems("open-notices-as-of")
      assert [_ | _] = Template.problems(nil)
    end
  end

  describe "a root refused" do
    test "with no root.json" do
      dir = Harness.TestTmp.setup_dir("cq-bare")
      write_templates(dir, smoke_templates())
      assert {:error, [msg]} = Root.load(dir)
      assert msg =~ "root.json"
    end

    test "a public root holding held-out or canary templates, or a misnamed split file" do
      for name <- ~w(held_out canary heldout) do
        dir = copy_smoke()
        write_templates(dir, [template()], name)
        assert {:error, problems} = Root.load(dir)
        assert Enum.any?(problems, &(&1 =~ "#{name}.jsonl is refused")), name
      end
    end

    test "a sealed root holding dev templates" do
      dir = sealed_root([%{template() | "split" => "held_out"}])
      write_templates(dir, [template()], "dev")
      assert {:error, problems} = Root.load(dir)
      assert Enum.any?(problems, &(&1 =~ "dev.jsonl is refused"))
    end

    test "a record in another split's file" do
      dir = sealed_root([template()])
      assert {:error, [msg]} = Root.load(dir)
      assert msg =~ "/split: dev in held_out.jsonl"
    end

    test "a line that is not JSON, named by file and line" do
      dir = copy_smoke()
      File.write!(Path.join(dir, "dev.jsonl"), Jason.encode!(template()) <> "\n{not json\n")
      assert {:error, [msg]} = Root.load(dir)
      assert msg =~ "dev.jsonl:2: not JSON"
    end

    test "an id declared twice" do
      dir = copy_smoke()
      write_templates(dir, [template(), template()])
      assert {:error, [msg]} = Root.load(dir)
      assert msg =~ "open-notices-as-of is declared more than once"
    end

    test "a root.json with an unknown visibility or key" do
      dir = copy_smoke()

      File.write!(
        Path.join(dir, "root.json"),
        ~s({"format": 1, "task": "smoke", "item": "cq/smoke", "visibility": "open", "x": 1})
      )

      assert {:error, problems} = Root.load(dir)
      assert Enum.any?(problems, &(&1 =~ "visibility must be public or sealed"))
      assert Enum.any?(problems, &(&1 =~ "unknown key x"))
    end
  end

  describe "the smoke CQs" do
    test "validate against the schema, one per archetype, every answer type they need" do
      assert {:ok, root} = Root.load(@smoke)
      assert length(root.templates) == 10
      assert root.visibility == "public"

      assert root.templates |> Enum.map(& &1.template["archetype"]) |> Enum.uniq() |> length() ==
               10

      assert root.templates
             |> Enum.map(& &1.template["answer_type"])
             |> Enum.uniq()
             |> Enum.sort() ==
               ~w(count gap label set table)

      assert [%{template: %{"expected_gap" => "not_recorded"}}] =
               Enum.filter(root.templates, &(&1.template["answer_type"] == "gap"))
    end

    test "are locked: the committed lock records exactly them" do
      {:ok, root} = Root.load(@smoke)
      assert :ok = Lock.current?(root)
    end
  end

  describe "the lock refuses" do
    test "an edited template at the same version: text, rule or tolerance" do
      for {field, value} <- [
            {"text", "How many notices were still open at {instant}?"},
            {"rule", "A notice is open when it was sent and never resolved."},
            {"normalise", %{"timezone" => "Europe/Paris"}}
          ] do
        dir = copy_smoke()
        edit(dir, "open-notices-as-of", &Map.put(&1, field, value))
        {:ok, root} = Root.load(dir)

        assert {:error, [msg]} = Lock.current?(root), field
        assert msg =~ "cq/smoke/open-notices-as-of: changed at version 1"
        assert {:error, [_]} = Lock.write(root)

        assert File.read!(AshAcceptance.Lock.path(dir)) ==
                 File.read!(AshAcceptance.Lock.path(@smoke))
      end
    end

    test "a deleted template that is not retired" do
      dir = copy_smoke()
      write_templates(dir, Enum.reject(smoke_templates(), &(&1["id"] == "open-notices-as-of")))
      {:ok, root} = Root.load(dir)
      assert {:error, [msg]} = Lock.current?(root)
      assert msg =~ "deleted while locked active"
    end

    test "a version below the locked one" do
      dir = copy_smoke()
      edit(dir, "open-notices-as-of", &%{&1 | "version" => 2})
      {:ok, root} = Root.load(dir)
      assert :ok = Lock.write(root)
      edit(dir, "open-notices-as-of", &%{&1 | "version" => 1})
      {:ok, root} = Root.load(dir)
      assert {:error, [msg]} = Lock.current?(root)
      assert msg =~ "below the locked version 2"
    end

    test "a retired id declared again" do
      dir = copy_smoke()
      edit(dir, "open-notices-as-of", &Map.put(&1, "retired", "The key was disputed."))
      {:ok, root} = Root.load(dir)
      assert :ok = Lock.write(root)

      write_templates(dir, Enum.reject(smoke_templates(), &(&1["id"] == "open-notices-as-of")))
      {:ok, root} = Root.load(dir)
      assert :ok = Lock.current?(root)

      write_templates(dir, smoke_templates())
      {:ok, root} = Root.load(dir)
      assert {:error, [msg]} = Lock.current?(root)
      assert msg =~ "a retired id is never reused"
    end

    test "a new template until the lock is written" do
      dir = copy_smoke()

      new = %{
        template()
        | "id" => "open-notices-now",
          "text" => "How many notices are open at {instant}?"
      }

      write_templates(dir, smoke_templates() ++ [new])
      {:ok, root} = Root.load(dir)
      assert {:error, [msg]} = Lock.current?(root)
      assert msg =~ "does not record cq/smoke/open-notices-now"
      assert :ok = Lock.write(root)
      assert :ok = Lock.current?(root)
    end
  end

  describe "the lock accepts" do
    test "an edit with its version bumped, and retiring with no new version" do
      dir = copy_smoke()

      edit(
        dir,
        "open-notices-as-of",
        &%{&1 | "version" => 2, "rule" => "Sent at or before, not yet resolved."}
      )

      {:ok, root} = Root.load(dir)
      assert {:ok, %{bumped: ["cq/smoke/open-notices-as-of"]}} = Lock.status(root)
      assert :ok = Lock.write(root)

      edit(dir, "loans-with-repeat-notices", &Map.put(&1, "retired", "Superseded."))
      {:ok, root} = Root.load(dir)

      assert {:ok, %{retiring: ["cq/smoke/loans-with-repeat-notices"], changed: []}} =
               Lock.status(root)
    end
  end

  describe "two roots joined for one task" do
    test "refuse an id declared in both" do
      {:ok, public} = Root.load(@smoke)
      {:ok, sealed} = Root.load(sealed_root([%{template() | "split" => "held_out"}]))
      assert {:error, [msg]} = Root.merge([public, sealed])
      assert msg =~ "cq/smoke/open-notices-as-of is declared in"
    end

    test "refuse roots of different tasks, and no root at all" do
      {:ok, public} = Root.load(@smoke)
      other = %{public | task: "other", dir: "x", templates: []}
      assert {:error, [msg]} = Root.merge([public, other])
      assert msg =~ "task other (item cq/smoke) is not smoke"
      assert {:error, ["no acceptance root to grade from"]} = Root.merge([])
    end

    test "join a sealed held-out template to the public dev ones" do
      held = %{template() | "id" => "open-notices-held", "split" => "held_out"}
      {:ok, public} = Root.load(@smoke)
      {:ok, sealed} = Root.load(sealed_root([held]))
      assert {:ok, merged} = Root.merge([public, sealed])
      assert map_size(merged.templates) == 11
      assert merged.templates["cq/smoke/open-notices-held"].template["split"] == "held_out"
    end
  end

  describe "the report's admission" do
    setup do
      keys = Harness.TestTmp.setup_dir("cq-keys")
      File.mkdir_p!(Path.join(keys, "seed-1"))
      File.write!(Path.join(keys, "seed-1/open-notices-as-of.json"), ~s({"value": 4}))
      {:ok, ctx} = RunRecord.context([@smoke], keys)
      entry = ctx.templates["cq/smoke/open-notices-as-of"]

      {:ok, record} =
        RunRecord.build(
          ctx,
          entry,
          "run-1",
          %{seed: 1, slots: %{"instant" => "2026-03-01T12:00:00Z"}},
          "seed-1/open-notices-as-of.json",
          "oracle-1"
        )

      %{ctx: ctx, keys: keys, record: record}
    end

    test "refuses a record whose key file changed since the draw", %{
      ctx: ctx,
      keys: keys,
      record: r
    } do
      File.write!(Path.join(keys, "seed-1/open-notices-as-of.json"), ~s({"value": 5}))
      assert {:refused, [msg]} = RunRecord.admit(r, ctx)
      assert msg =~ "key file seed-1/open-notices-as-of.json changed since the draw"
    end

    test "refuses a record whose key file is gone", %{ctx: ctx, keys: keys, record: r} do
      File.rm!(Path.join(keys, "seed-1/open-notices-as-of.json"))
      assert {:refused, [msg]} = RunRecord.admit(r, ctx)
      assert msg =~ "no such file"
    end

    test "refuses a key path outside the key root", %{ctx: ctx, record: r} do
      for file <- ["../seed-1/open-notices-as-of.json", "/etc/hostname"] do
        assert {:refused, [msg]} = RunRecord.admit(put_in(r, ["key", "file"], file), ctx)
        assert msg =~ "key root"
      end
    end

    test "refuses a record with no key hash, a malformed one, or no oracle version", %{
      ctx: ctx,
      record: r
    } do
      assert {:refused, _} = RunRecord.admit(%{r | "key" => Map.delete(r["key"], "sha256")}, ctx)
      assert {:refused, _} = RunRecord.admit(put_in(r, ["key", "sha256"], "abc"), ctx)
      assert {:refused, _} = RunRecord.admit(Map.delete(r, "oracle"), ctx)
      assert {:refused, _} = RunRecord.admit(%{r | "oracle" => %{"version" => ""}}, ctx)
    end

    test "refuses a record whose template changed since the draw", %{ctx: ctx, record: r} do
      assert {:refused, [msg]} =
               RunRecord.admit(put_in(r, ["template", "hash"], String.duplicate("0", 64)), ctx)

      assert msg =~ "the template changed since the draw"
      assert {:refused, [msg]} = RunRecord.admit(put_in(r, ["template", "version"], 2), ctx)
      assert msg =~ "drawn at version 2"
    end

    test "refuses a draw whose realised text or slots do not match", %{ctx: ctx, record: r} do
      assert {:refused, [msg]} =
               RunRecord.admit(
                 put_in(r, ["draw", "slots", "instant"], "2026-03-02T12:00:00Z"),
                 ctx
               )

      assert msg =~ "does not hash to the recorded text_sha256"

      assert {:refused, [msg]} = RunRecord.admit(put_in(r, ["draw", "slots"], %{}), ctx)
      assert msg =~ "slot instant was not drawn"
    end

    test "refuses an unknown criterion, another task's record and a non-object", %{
      ctx: ctx,
      record: r
    } do
      assert {:refused, [msg]} = RunRecord.admit(%{r | "criterion" => "cq/smoke/nope"}, ctx)
      assert msg =~ "no template of task smoke declares it"
      assert {:refused, [_]} = RunRecord.admit(%{r | "task" => "other"}, ctx)
      assert {:refused, [_]} = RunRecord.admit(%{r | "split" => "held_out"}, ctx)
      assert {:refused, [_]} = RunRecord.admit([r], ctx)
    end

    test "refuses a record of a retired template", %{keys: keys, record: r} do
      dir = copy_smoke()
      edit(dir, "open-notices-as-of", &Map.put(&1, "retired", "The key was disputed."))
      {:ok, root} = Root.load(dir)
      :ok = Lock.write(root)
      {:ok, ctx} = RunRecord.context([dir], keys)
      assert {:refused, [msg]} = RunRecord.admit(r, ctx)
      assert msg =~ "retired (The key was disputed.)"
    end

    test "no context over a root whose lock is not current", %{keys: keys} do
      dir = copy_smoke()
      edit(dir, "open-notices-as-of", &Map.put(&1, "rule", "Edited without a new version."))
      assert {:error, [msg]} = RunRecord.context([dir], keys)
      assert msg =~ "changed at version 1"
    end

    test "admit_all keeps every refused record beside the admitted ones", %{
      ctx: ctx,
      keys: keys,
      record: r
    } do
      tampered = put_in(r, ["template", "hash"], String.duplicate("0", 64))
      File.write!(Path.join(keys, "seed-1/open-notices-as-of.json"), ~s({"value": 4}))

      assert %{admitted: [^r], refused: [{^tampered, [_]}, {:not_json, [_]}]} =
               RunRecord.admit_all([r, tampered, :not_json], ctx)
    end

    test "admits a record whose every pin holds", %{ctx: ctx, record: r} do
      assert {:ok, ^r} = RunRecord.admit(r, ctx)
      assert r["key"]["sha256"] == Cq.sha256(~s({"value": 4}))

      assert r["draw"]["text_sha256"] ==
               Cq.sha256("How many notices were open at 2026-03-01T12:00:00Z?")
    end
  end
end
