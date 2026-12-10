defmodule Harness.Mission.CatalogueClassificationTest do
  @moduledoc """
  Which tickets are code and which are questions. A ticket is a question when its id starts
  with `l` or `t` and a digit; every other id is a code ticket, so the replay tickets (`h1`...)
  get a suite and a code footprint, not "No file changed". (The old rule matched only
  `^[rf]\\d`: a correct fix to an `h` ticket failed `AC-read-only`, a criterion no honest run
  can meet, and agents that read how the check worked hid their change from git to pass it.)
  No database. `async: false`: it points the catalogue at a scratch root.
  """
  use ExUnit.Case, async: false

  alias AshAcceptance.AgentRun.Criterion
  alias Harness.Mission.Catalogue

  test "only l and t ids are questions; f, r, h and any other prefix are code tickets" do
    for id <- ~w(l1-daemon-port-range t2-mcp-base-url l10-x) do
      assert Catalogue.question?(id), id
      refute Catalogue.code?(id), id
    end

    for id <- ~w(f1-note-priority r2-objections h3-suite-classifier f10-x h12-y x1-new) do
      assert Catalogue.code?(id), id
      refute Catalogue.question?(id), id
    end
  end

  describe "items built from tickets" do
    setup do
      dir = Harness.TestTmp.setup_dir("catalogue-class")
      set = Path.join(dir, "m1-ash-bench")
      File.mkdir_p!(Path.join(set, "tickets"))
      File.mkdir_p!(Path.join(set, "checks"))
      File.write!(Path.join(set, "checks/h9.exs"), "")

      File.write!(Path.join(set, "tickets/h9-fake-replay.md"), """
      # H9: a replay ticket

      prompt:
        Something regressed.

      check: checks/h9.exs
      """)

      File.write!(Path.join(set, "tickets/l9-fake-question.md"), """
      # L9: a question

      prompt:
        Where is it?

      expect:
        - "somewhere"
      """)

      previous = Application.get_env(:harness, :catalogue_root)
      Application.put_env(:harness, :catalogue_root, dir)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:harness, :catalogue_root, previous),
          else: Application.delete_env(:harness, :catalogue_root)
      end)

      :ok
    end

    defp ids(item),
      do: item.criteria |> Enum.map(&String.replace(&1["id"], ~r{^.*/}, "")) |> Enum.sort()

    test "an h ticket is a code ticket: check, suite and a code footprint, never read-only" do
      {:ok, item} = Catalogue.item("m1-ash-bench/h9-fake-replay")

      assert ids(item) == ["AC-check", "AC-scope", "AC-suite"]
      refute "AC-read-only" in ids(item)
      assert "harness/lib/**" in item.write_scope["paths"]
      assert Enum.any?(item.checks, &(&1["id"] == "suite"))
      assert Enum.any?(item.checks, &(&1["id"] == "ticket-check"))
    end

    test "the code footprint includes config: a fix to a test-environment setting is in scope" do
      {:ok, item} = Catalogue.item("m1-ash-bench/h9-fake-replay")

      scope = Enum.find(item.criteria, &String.ends_with?(&1["id"], "AC-scope"))
      [observation] = Criterion.normalize(scope)["observe"]

      assert "harness/config/**" in observation["within"]
      assert "harness/config/**" in item.write_scope["paths"]
    end

    test "a question stays read-only, with no suite and no write scope" do
      {:ok, item} = Catalogue.item("m1-ash-bench/l9-fake-question")

      assert ids(item) == ["AC-answer", "AC-read-only"]
      assert item.write_scope["paths"] == []
      assert item.checks == []
    end
  end
end
