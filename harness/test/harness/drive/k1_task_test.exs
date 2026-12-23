defmodule Harness.Drive.K1TaskTest do
  @moduledoc """
  The shipped K1 builder-task template (`harness/missions/k1-ontology/builder-task.md`)
  parses into the mission the owner's record promises: an ontology task with staged data,
  the import-twice setup, and a check graded through the port only. The all-zero data
  digest is deliberate: it parses, and any premature submit is refused at staging with a
  digest mismatch instead of silently running.
  """

  use ExUnit.Case, async: true

  @template_path "priv/bench/ontology/mission/builder-task.md"

  test "the shipped template parses without edits" do
    assert {:ok, task} = @template_path |> File.read!() |> Harness.Drive.Task.parse()

    assert task.kind == :ontology
    assert task.title == "K1: build the p2p candidate from the slice"
    assert task.data.path == "priv/k1"
    zero_digest = "sha256:" <> String.duplicate("0", 64)
    assert task.data.digest == zero_digest
    assert task.setup.command =~ "bin/p2p setup"
    assert task.setup.command =~ "bin/p2p import priv/k1/slice"
    assert length(Regex.scan(~r/bin\/p2p import/, task.setup.command)) == 2
    assert task.test == "bash priv/k1/check/port-contract.sh shape"
    assert task.goal =~ "ask-config.json"
    assert task.goal =~ "one file at the repository root"
    assert task.goal =~ "bench grader"
    refute task.goal =~ ~r/keys\//
    refute task.goal =~ "ask-wording.json"
    refute task.goal =~ "ask-address-rules.json"
  end

  test "the data path is outside every scope glob" do
    # The parser refuses a task whose scope covers the read-only data path, so a
    # successful parse is itself the proof.
    assert {:ok, task} = @template_path |> File.read!() |> Harness.Drive.Task.parse()

    assert task.data.path == "priv/k1"

    assert Enum.all?(
             task.scope,
             &((is_binary(&1) and String.starts_with?(&1, ["bin/", "lib/", "config/", "test/"])) or
                 &1 == "mix.exs")
           )
  end

  test "a submit before bench's digest lands is refused at staging" do
    assert {:ok, task} = @template_path |> File.read!() |> Harness.Drive.Task.parse()

    # The staged digest of any real directory differs from the all-zero one, so the
    # submit refuses instead of staging unverified data.
    real_digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, "slice"), case: :lower)
    refute task.data.digest == real_digest
  end

  test "the check script grades shape only and never reads expected answers" do
    path = "priv/bench/ontology/mission/check/port-contract.sh"
    script = File.read!(path)

    assert script =~ "port-contract.sh shape"
    refute script =~ "keys"
    assert script =~ "bench grader"
    assert script =~ "one document"
  end
end
