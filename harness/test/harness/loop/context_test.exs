defmodule Harness.Loop.ContextTest do
  use ExUnit.Case, async: true

  alias Harness.Loop.Context

  test "rules_from caps and wraps the workspace's AGENTS.md files" do
    dir = Harness.TestTmp.dir("rules")
    File.mkdir_p!(Path.join(dir, "harness"))
    File.write!(Path.join(dir, "AGENTS.md"), "Root rule.")
    File.write!(Path.join(dir, "harness/AGENTS.md"), String.duplicate("r", 10_000))
    text = Context.rules_from(dir)
    assert text =~ "<project-rules>"
    assert text =~ "Root rule."
    assert text =~ "[project rules truncated]"
    assert String.length(text) < 6_400
    assert Context.rules_from(Path.join(dir, "nope")) == ""
  end

  test "prepare adds nothing but project rules: no steering, no fold" do
    msgs = [ReqLLM.Context.system("sys"), ReqLLM.Context.user("task")]
    # No run in the caller: no rules, so the messages are unchanged.
    assert Context.prepare(msgs, nil, nil) == msgs
  end

  test "prepare is total" do
    assert Context.prepare(:junk, nil, nil) == :junk
  end
end
