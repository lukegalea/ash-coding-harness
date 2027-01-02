defmodule Harness.DriveCLITest do
  @moduledoc "The command line's words, exit codes and JSON; the verbs themselves are `Harness.DriveTest`'s."
  use ExUnit.Case, async: true

  alias Harness.Drive.CLI

  test "an unknown run is an error object and exit 1, for every verb that reads a run" do
    id = Ecto.UUID.generate()

    for argv <- [["status", id], ["events", id], ["diff", id], ["verdict", id], ["cancel", id]] do
      assert {1, json} = CLI.run(argv)
      assert %{"error" => "not_found"} = Jason.decode!(json)
    end
  end

  test "decisions name what they need" do
    id = Ecto.UUID.generate()
    assert {1, json} = CLI.run(["reject", id, "--reason", "no"])
    assert %{"error" => "not_found"} = Jason.decode!(json)
  end

  test "a command line that is not a verb, or has a stray word, is usage and exit 2" do
    for argv <- [
          [],
          ["frobnicate"],
          ["status"],
          ["events", "x", "--since"],
          ["accept", "x", "stray"]
        ] do
      assert {2, json} = CLI.run(argv)
      assert %{"error" => "usage", "usage" => usage} = Jason.decode!(json)
      assert usage =~ "submit <task.md>"
    end
  end

  test "events takes a non-negative integer cursor" do
    assert {1, json} = CLI.run(["events", Ecto.UUID.generate(), "--since", "-1"])
    assert Jason.decode!(json)["error"] =~ "--since"
  end

  test "submit needs the caller's text, and reports a refused task's reasons together" do
    assert {1, json} = CLI.run(["submit", "t.md", "--workspace", "w"])
    assert Jason.decode!(json)["error"] =~ "text"

    assert {1, json} =
             CLI.run(["submit", "t.md", "--workspace", "w"], %{
               task_text: "---\ntitle: x\n---\nDo.\n"
             })

    error = Jason.decode!(json)["error"]
    assert error =~ "test command"
    assert error =~ "scope"
  end

  test "submit passes --data on, and a task that declares none refuses it before any checkout" do
    text = "---\ntest: true\nscope:\n  - lib/**\n---\nDo.\n"

    assert {1, json} =
             CLI.run(
               ["submit", "t.md", "--repo", "/nonexistent", "--data", "/nonexistent-data"],
               %{
                 task_text: text
               }
             )

    assert Jason.decode!(json)["error"] =~ "declares no data"
  end

  test "submit refuses a task whose data has no digest, naming it" do
    text = "---\nkind: ontology\ntest: true\nscope:\n  - lib/**\ndata: data\n---\nDo.\n"
    assert {1, json} = CLI.run(["submit", "t.md", "--repo", "/nonexistent"], %{task_text: text})
    assert Jason.decode!(json)["error"] =~ "digest"
  end

  test "an id that is not a run id is not_found, not a runtime fault" do
    assert {1, json} = CLI.run(["status", "not-a-uuid"])
    assert %{"error" => "not_found"} = Jason.decode!(json)
  end

  test "runs takes its flags; a bad status or limit is an error, not usage" do
    assert {2, json} = CLI.run(["runs", "--status"])
    assert %{"error" => "usage"} = Jason.decode!(json)

    assert {1, json} = CLI.run(["runs", "--status", "bogus"])
    assert Jason.decode!(json)["error"] =~ "--status"

    assert {1, json} = CLI.run(["runs", "--limit", "0"])
    assert Jason.decode!(json)["error"] =~ "--limit"
  end

  test "routine verbs name a routine that does not exist as not_found" do
    for argv <- [
          ["routine", "approve", "no-such"],
          ["routine", "hold", "no-such", "--reason", "r"],
          ["routine", "stop", "no-such", "--reason", "r"],
          ["routine", "cycles", "no-such"],
          ["routine", "edit", "no-such"]
        ] do
      assert {1, json} = CLI.run(argv)
      assert Jason.decode!(json)["error"] =~ "no such routine"
    end
  end

  test "routine add without --template is an error naming the flag" do
    assert {1, json} = CLI.run(["routine", "add", "x"])
    assert Jason.decode!(json)["error"] =~ "--template"
  end

  test "work verbs name an item that does not exist as not_found" do
    for argv <- [
          ["work", "show", Ecto.UUID.generate()],
          ["work", "claim", "not-an-id"],
          ["work", "update", Ecto.UUID.generate(), "--state", "done"],
          ["work", "link", "x", "--system", "s", "--project", "p", "--id", "i"]
        ] do
      assert {1, json} = CLI.run(argv)
      assert Jason.decode!(json)["error"] == "not_found", "#{inspect(argv)}"
    end
  end

  test "unknown or unused flags are errors, not ignored" do
    assert {1, json} =
             CLI.run(["submit", "t.md", "--model", "x"], %{
               task_text: "---\ntitle: x\ntest: true\nscope:\n  - lib/**\n---\nDo.\n"
             })

    assert Jason.decode!(json)["error"] =~ "--model"

    assert {1, json} =
             CLI.run(["work", "update", Ecto.UUID.generate(), "--note", "x"])

    assert Jason.decode!(json)["error"] =~ "--note"

    assert {1, json} = CLI.run(["runs", "--note", "x"])
    assert Jason.decode!(json)["error"] =~ "--note"
  end

  test "work verbs say what they need" do
    id = Ecto.UUID.generate()

    assert {1, json} = CLI.run(["work", "update", id])
    assert Jason.decode!(json)["error"] =~ "--state"

    assert {1, json} = CLI.run(["work", "link", id, "--system", "s"])
    assert Jason.decode!(json)["error"] == "work link needs --project, --id"

    assert {1, json} = CLI.run(["backlog", "--state", "flying"])
    assert Jason.decode!(json)["error"] =~ "canonical states"

    assert {1, json} = CLI.run(["backlog", "--limit", "0"])
    assert Jason.decode!(json)["error"] =~ "--limit"
  end
end
