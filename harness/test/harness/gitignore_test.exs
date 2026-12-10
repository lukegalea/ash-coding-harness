defmodule Harness.GitignoreTest do
  @moduledoc """
  ExUnit's `@tag :tmp_dir` makes `tmp/<Module>/<test>` under the project directory and never removes
  it. In an agent's worktree those untracked files put the mission arm's footprint criterion out of
  scope (mission arm: every ticket ran to the cap while the agent chased files it never made).
  Tests use `Harness.TestTmp.setup_dir/1`; this keeps git ignoring that root as a backstop.
  """
  use ExUnit.Case, async: true

  @project Path.expand("../..", __DIR__)

  test "the ExUnit tmp root is ignored by git" do
    case System.cmd("git", ["check-ignore", "-q", "tmp/Some.Module/some-test/f.exs"],
           cd: @project,
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      # 128: not a git checkout (a tarball); nothing to check
      {_, 128} ->
        :ok

      {out, code} ->
        flunk("harness/tmp is not git-ignored (git check-ignore exit #{code}): #{out}")
    end
  end
end
