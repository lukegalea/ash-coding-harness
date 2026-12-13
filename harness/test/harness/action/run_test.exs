defmodule Harness.Action.RunTest do
  @moduledoc """
  The intent-level `run` tool: a refused declaration teaches the
  contract, the composed string re-enters the SAME shell path (ShellGuard
  still fences it — defense in depth), the mix verbs compose into the
  workspace's harness/ app, the raw `shell` fallback is unchanged, and the
  publication flag reads the app's config, never the process environment
  (the S3/draw 6 lesson).
  """

  use ExUnit.Case, async: false

  alias Harness.Action.{Catalog, Run}
  alias Harness.Intent.Record
  alias Harness.Tools.Kit

  setup do
    base = Harness.TestTmp.dir("action_run")
    root = Path.join(base, "wt")
    outside = Path.join(base, "outside")

    File.mkdir_p!(Path.join(root, "harness/lib"))
    File.mkdir_p!(Path.join(root, "notes"))
    File.mkdir_p!(outside)
    File.write!(Path.join(root, "harness/lib/x.ex"), "defmodule X do\nend\n")
    File.write!(Path.join(root, "notes/scratch.txt"), "scratch\n")
    File.write!(Path.join(outside, "secret.txt"), "the answer\n")
    File.ln_s!(outside, Path.join(root, "escape"))

    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, root: root, outside: outside}
  end

  # -- refused declarations teach the contract ---------------------------------

  test "an unknown verb is refused, naming the verbs", %{root: root} do
    {:error, {:run_contract, message}} = Run.run(root, %{"verb" => "git.rebase"})
    assert message =~ "unknown verb \"git.rebase\""
    assert message =~ "git.status"
  end

  test "a bad value is refused with the allowed values, before any execution", %{root: root} do
    {:error, {:run_contract, message}} =
      Run.run(root, %{"verb" => "git.status", "params" => %{"mode" => "porcelainish"}})

    assert message =~ "must be one of: short, porcelain"
    # Nothing ran: no shell state was written.
    refute File.exists?(Path.join(root, ".harness/shell/cwd"))
  end

  test "an unknown field is refused: the shapes are the contract", %{root: root} do
    {:error, {:run_contract, message}} =
      Run.run(root, %{"verb" => "git.push", "params" => %{"refspec" => "main", "force" => true}})

    assert message =~ "takes no \"force\""
  end

  test "the reserved lane refuses even a well-shaped push, without any mission", %{root: root} do
    {:error, {:run_contract, message}} =
      Run.run(root, %{"verb" => "git.push", "params" => %{"refspec" => "main"}})

    assert message =~ "reserved lane"
    assert message =~ "person gate"
  end

  test "the mission's write scope gates a destructive verb's paths", %{root: root} do
    scope = %{"write_paths" => ["harness/"]}

    {:error, {:run_contract, message}} =
      Run.run(root, %{"verb" => "git.clean", "params" => %{"paths" => ["notes/scratch.txt"]}},
        scope: scope
      )

    assert message =~ "outside the mission's write scope"

    # In-scope: the gate passes (the execution itself fails on the missing
    # git repo — exit 128 — which is the shell path's answer, not the gate's).
    {:ok, payload} =
      Run.run(root, %{"verb" => "git.clean", "params" => %{"paths" => ["harness/lib/x.ex"]}},
        scope: scope
      )

    assert payload[:verb] == "git.clean"
    assert is_integer(payload[:exit_status])
  end

  test "fs.rm deletes a named file inside the scope and refuses a tree or an out-of-scope path",
       %{
         root: root
       } do
    scope = %{"write_paths" => ["harness/"]}

    {:error, {:run_contract, message}} =
      Run.run(root, %{"verb" => "fs.rm", "params" => %{"paths" => ["notes/scratch.txt"]}},
        scope: scope
      )

    assert message =~ "outside the mission's write scope"
    assert File.exists?(Path.join(root, "notes/scratch.txt"))

    # No recursive flag exists: a directory is refused by plain rm and survives.
    {:ok, tree} =
      Run.run(root, %{"verb" => "fs.rm", "params" => %{"paths" => ["harness/lib"]}}, scope: scope)

    assert tree[:exit_status] != 0
    assert File.dir?(Path.join(root, "harness/lib"))

    {:ok, payload} =
      Run.run(root, %{"verb" => "fs.rm", "params" => %{"paths" => ["harness/lib/x.ex"]}},
        scope: scope
      )

    assert payload[:command] == "rm harness/lib/x.ex"
    assert payload[:exit_status] == 0
    refute File.exists?(Path.join(root, "harness/lib/x.ex"))
  end

  # -- composition and execution ------------------------------------------------

  test "the composed command executes through the same shell path", %{root: root} do
    {:ok, payload} = Run.run(root, %{"verb" => "fs.ls", "params" => %{"path" => "harness/lib"}})

    assert payload[:verb] == "fs.ls"
    assert payload[:effect_class] == "observation"
    assert payload[:command] == "ls harness/lib"
    assert payload[:cwd] == "."
    assert payload[:exit_status] == 0
    assert payload[:output] =~ "x.ex"
  end

  test "a declared alias is applied before validation and echoed in the result", %{root: root} do
    {:ok, payload} =
      Run.run(root, %{"verb" => "fs.ls", "params" => %{"paths" => ["harness/lib"]}})

    assert payload[:aliased] == [%{"from" => "paths", "to" => "path"}]
    assert payload[:command] == "ls harness/lib"
    assert payload[:output] =~ "x.ex"

    # the same call spelled canonically carries no alias echo
    {:ok, plain} = Run.run(root, %{"verb" => "fs.ls", "params" => %{"path" => "harness/lib"}})
    refute Map.has_key?(plain, :aliased)

    # the echo survives the journal's JSON and is countable from it
    assert %{"aliased" => [%{"from" => "paths", "to" => "path"}]} =
             payload |> Jason.encode!() |> Jason.decode!()
  end

  test "an alias whose value does not convert is the same teaching error as before", %{root: root} do
    {:error, {:run_contract, message}} =
      Run.run(root, %{"verb" => "fs.ls", "params" => %{"paths" => ["harness", "notes"]}})

    assert message =~ ~s(fs.ls takes no "paths")
  end

  test "the mission write scope still gates the aliased verbs' effect siblings", %{root: root} do
    # fs.rm declares no alias: `path` is refused, never read as `paths` and scope-checked
    {:error, {:run_contract, message}} =
      Run.run(root, %{"verb" => "fs.rm", "params" => %{"path" => "notes/scratch.txt"}},
        scope: %{"write_paths" => ["notes"]}
      )

    assert message =~ ~s(fs.rm takes no "path")
    assert File.exists?(Path.join(root, "notes/scratch.txt"))
  end

  test "mix verbs compose into the workspace's harness/ app", %{root: root} do
    {:ok, payload} =
      Run.run(root, %{
        "verb" => "mix.format",
        "params" => %{"paths" => ["harness/lib/x.ex"], "check" => true}
      })

    assert payload[:cwd] == "harness"
    assert payload[:command] == "mix format --check-formatted lib/x.ex"
    assert File.read!(Path.join(root, ".harness/shell/cwd")) == "harness"
    # check-formatted on a formatted file: exit 0 or 1 are both the answer.
    assert payload[:exit_status] in [0, 1]
  end

  test "a mix verb without a harness app teaches, not crashes", %{root: root} do
    File.rm_rf!(Path.join(root, "harness"))

    {:error, {:run_contract, message}} =
      Run.run(root, %{"verb" => "mix.format", "params" => %{"paths" => ["harness/lib/x.ex"]}})

    assert message =~ "harness/ app"
  end

  test "a non-zero exit that is an answer carries its meaning", %{root: root} do
    File.mkdir_p!(Path.join(root, "harness/lib"))
    File.write!(Path.join(root, "harness/lib/messy.ex"), "defmodule Messy do\ndef f,do: 1 end\n")

    {:ok, payload} =
      Run.run(root, %{
        "verb" => "mix.format",
        "params" => %{"paths" => ["harness/lib/messy.ex"], "check" => true}
      })

    # The file is genuinely unformatted; the exit means format_needed, and
    # check-formatted wrote nothing.
    assert payload[:exit_status] == 1
    assert payload[:meaning] == "format_needed"
  end

  # -- defense in depth: ShellGuard still fences the composed string -----------

  test "a declaration whose paths escape through a symlink is refused by ShellGuard", %{
    root: root
  } do
    {:error, {:not_allowed, message}} =
      Run.run(root, %{
        "verb" => "fs.grep",
        "params" => %{"pattern" => "answer", "paths" => ["escape/secret.txt"]}
      })

    assert message =~ "not allowed" or message =~ "outside"
  end

  # -- the fallback is unchanged -------------------------------------------------

  test "raw shell keeps its allow-list and its path", %{root: root} do
    assert {:ok, payload} = Kit.execute(root, "shell", %{"command" => "ls notes"})
    assert payload[:exit_status] == 0
    assert payload[:output] =~ "scratch.txt"

    assert {:error, {:not_allowed, message}} =
             Kit.execute(root, "shell", %{"command" => "rm notes/scratch.txt"})

    assert message =~ "not on the allow-list"
  end

  # -- the intent row ------------------------------------------------------------

  test "an executed run projects to an action.catalog row" do
    row = %{
      "tool" => "run",
      "run_id" => "0f0e0d0c-0000-0000-0000-0000000000a1",
      "args" =>
        Jason.encode!(%{
          "verb" => "fs.grep",
          "params" => %{"pattern" => "x", "paths" => ["harness/lib"]}
        }),
      "result" =>
        Jason.encode!(%{
          "ok" => true,
          "result" => %{
            "verb" => "fs.grep",
            "effect_class" => "observation",
            "command" => "grep x harness/lib",
            "exit_status" => 0
          }
        })
    }

    record = Record.from_tool_call(row)
    assert %Record{} = record
    assert record.decision_point == "action.catalog"
    assert record.mechanism == "fs.grep"
    assert record.kind == :observation
    assert record.subject == "grep x harness/lib"
    assert record.outcome == :ok

    # A refused declaration decided nothing deterministically: like an
    # apply_edit route rejection it is a discretion fallback (the model
    # re-decides), with the verb and params kept in the subject.
    refused = %{
      "tool" => "run",
      "run_id" => "0f0e0d0c-0000-0000-0000-0000000000a2",
      "args" => Jason.encode!(%{"verb" => "git.push", "params" => %{"refspec" => "+main"}}),
      "result" =>
        Jason.encode!(%{"ok" => false, "error" => "run_contract: git.push's refspec ..."})
    }

    record = Record.from_tool_call(refused)
    assert record.decision_point == "discretion.fallback"
    assert record.mechanism == nil
    assert record.outcome == :error

    assert record.subject ==
             Jason.encode!(%{"verb" => "git.push", "params" => %{"refspec" => "+main"}})

    # An executed-but-failed call (a decided verb whose command exited non-zero)
    # is NOT a refusal: it stays an action.catalog row.
    failed = %{
      "tool" => "run",
      "run_id" => "0f0e0d0c-0000-0000-0000-0000000000a3",
      "args" => Jason.encode!(%{"verb" => "mix.test", "params" => %{}}),
      "result" =>
        Jason.encode!(%{
          "ok" => false,
          "error" => "exit status 1",
          "result" => %{"verb" => "mix.test", "command" => "mix test"}
        })
    }

    record = Record.from_tool_call(failed)
    assert record.decision_point == "action.catalog"
    assert record.mechanism == "mix.test"
  end

  test "action.catalog counts at the tool-call points" do
    assert "action.catalog" in Record.decision_points()
    assert "action.catalog" in Record.tool_points()
  end

  test "the ratio counts a run row as a resolved tool-call decision" do
    records = [
      Record.build(%{
        decision_point: "action.catalog",
        mechanism: "fs.grep",
        kind: "observation",
        subject: "grep x harness/lib",
        outcome: "ok"
      }),
      Record.build(%{
        decision_point: "discretion.fallback",
        mechanism: nil,
        subject: "rm tmp"
      })
    ]

    result = Harness.Intent.Ratio.query(records, 2)
    assert result.overall.deterministic == 1
    assert result.overall.total == 2
    assert result.decision_points["action.catalog"].deterministic == 1
  end

  # -- hermeticity: the app's config, not the process environment ---------------

  test "the publication flag reads the application config only" do
    Application.put_env(:harness, :action_catalog, true)

    assert Catalog.published?()
    assert Catalog.published_shell_tool() == "Harness.ToolCall.kit_run"

    Application.put_env(:harness, :action_catalog, false)

    refute Catalog.published?()
    assert Catalog.published_shell_tool() == "Harness.ToolCall.kit_shell"
  after
    Application.delete_env(:harness, :action_catalog)
  end

  test "the toolset swaps run for shell only when the flag is on" do
    Application.put_env(:harness, :action_catalog, false)
    assert Harness.Action.Catalog.published_shell_tool() == "Harness.ToolCall.kit_shell"

    Application.put_env(:harness, :action_catalog, true)
    assert Harness.Action.Catalog.published_shell_tool() == "Harness.ToolCall.kit_run"
  after
    Application.delete_env(:harness, :action_catalog)
  end
end
