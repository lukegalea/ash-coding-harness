# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Vendor.PinTest do
  @moduledoc """
  The pin move's hermetic half: the record edit and the merged-commit refusal, against a local
  fixture "upstream" repository. The execute path's gate steps run real mix commands and talk to
  the forge; they are exercised by the real pin moves, not here.
  """

  use ExUnit.Case, async: false

  alias Harness.Vendor.Pin

  @pins_header "# Vendor pins

## The pin table

| repo | sha | note | elixir | url |
|---|---|---|---|---|
"

  setup do
    root =
      Harness.TestTmp.dir("vendor-pin-" <> Integer.to_string(System.unique_integer([:positive])))

    upstream = Path.join(root, "upstream")
    File.mkdir_p!(Path.join(upstream, "vendor"))

    # The fixture upstream: main carries the base commit; the "change" commit sits on a
    # feature branch until the test merges it, which is the merged-commit question.
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", upstream], stderr_to_stdout: true)

    File.write!(
      Path.join(upstream, "vendor/PINS.md"),
      pins_with("ash_agent", base_sha!(upstream))
    )

    git!(upstream, ["add", "."])

    git!(upstream, [
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-qm",
      "base"
    ])

    File.write!(Path.join(upstream, "vendor/PINS.md"), pins_with("ash_agent", "changed"))
    git!(upstream, ["checkout", "-q", "-b", "feature"])
    git!(upstream, ["add", "."])

    git!(upstream, [
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-qm",
      "change"
    ])

    feature_sha = git!(upstream, ["rev-parse", "feature"])
    base_sha = git!(upstream, ["rev-parse", "main"])

    # The harness repository root: the pin record the move edits, at the base commit.
    File.mkdir_p!(Path.join(root, "vendor"))
    File.write!(Path.join(root, "vendor/PINS.md"), pins_with("ash_agent", base_sha))

    # The vendored clone: a clone of the fixture, at the base commit.
    clone = Path.join(root, "vendor/ash_agent")
    File.mkdir_p!(Path.dirname(clone))
    {_, 0} = System.cmd("git", ["clone", "-q", upstream, clone], stderr_to_stdout: true)

    on_exit(fn -> File.rm_rf!(root) end)

    %{root: root, upstream: upstream, clone: clone, feature_sha: feature_sha, base_sha: base_sha}
  end

  describe "move/3, the plan" do
    test "an unmerged sha is refused, with the branch named",
         %{root: root, feature_sha: feature_sha, upstream: upstream} do
      assert {:error, reason} =
               Pin.move("ash_agent", feature_sha,
                 root: root,
                 upstream_url: upstream,
                 default_branch: "main"
               )

      assert reason =~ "not merged on main"
    end

    test "a merged sha plans the row and the log entry",
         %{root: root, feature_sha: feature_sha, upstream: upstream} do
      merge_feature!(upstream, feature_sha)

      assert {:ok, %{row: row, entry: entry, from: old, to: ^feature_sha}} =
               Pin.move("ash_agent", feature_sha,
                 root: root,
                 upstream_url: upstream,
                 default_branch: "main",
                 issue: "ash_agent#9",
                 note: "a change worth noting"
               )

      assert old != feature_sha
      assert row =~ "`ash_agent` | `#{feature_sha}`"
      # The row keeps its note and url columns; the move's note goes in the log entry.
      assert row =~ "the note"
      assert row =~ "example.com/ash_agent.git"
      assert entry =~ "moved `"
      assert entry =~ "a change worth noting"
      assert entry =~ "Closes ash_agent#9"
    end

    test "an unknown repo and an already-current pin are refused", %{root: root} do
      assert {:error, reason} = Pin.move("ash_nope", "abcdef0", root: root)
      assert reason =~ "no vendored repo"

      assert {:error, reason} =
               Pin.move("ash_agent", base_sha_of_root(root), root: root)

      assert reason =~ "already at"
    end

    test "execute requires the issue and the note",
         %{root: root, upstream: upstream, feature_sha: feature_sha} do
      git!(upstream, ["checkout", "-q", "main"])

      git!(upstream, [
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "merge",
        "-q",
        "--no-ff",
        "-m",
        "merge feature",
        "feature"
      ])

      assert {:error, reason} =
               Pin.move("ash_agent", feature_sha,
                 root: root,
                 upstream_url: upstream,
                 default_branch: "main",
                 execute: true
               )

      assert reason =~ ":issue"
    end
  end

  defp merge_feature!(upstream, _feature_sha) do
    git!(upstream, ["checkout", "-q", "main"])

    git!(upstream, [
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "merge",
      "-q",
      "--no-ff",
      "-m",
      "merge feature",
      "feature"
    ])
  end

  defp base_sha_of_root(root) do
    git!(Path.join(root, "vendor/ash_agent"), ["rev-parse", "HEAD~1"])
  end

  defp pins_with(repo, sha) do
    @pins_header <>
      "| `#{repo}` | `#{sha}` | the note | `~> 1.20` | https://example.com/#{repo}.git |\n"
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(out)
  end

  defp base_sha!(_upstream), do: "0000000000000000000000000000000000000000"
end
