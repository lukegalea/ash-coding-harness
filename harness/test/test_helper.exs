# Tests run without the app booted; the pure modules that need OTP apps
# (the mission lock hashes via :crypto) start them explicitly.
:crypto.start() || :crypto

defmodule Harness.TestTmp do
  @moduledoc """
  A scratch directory name no other test, and no other `mix test` VM on the host, can pick.

  `System.unique_integer/1` restarts in every VM, so two suites running at once (an agent's
  `mix test`, the mission done-check, the evaluator, a gate) chose the same
  `/tmp/<prefix>_N`: one VM's `git commit` found "nothing to commit", or another VM's cleanup
  deleted a fixture mid-test (the flaky "write refuses to clobber an unread file"). The name
  carries the OS pid and random bytes as well.
  """
  @spec dir(String.t()) :: String.t()
  def dir(prefix) do
    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    Path.join(System.tmp_dir!(), "#{prefix}-#{System.pid()}-#{suffix}")
  end

  @doc """
  A fresh scratch directory outside the project tree, removed when the test ends. Use it from a
  `setup` block instead of ExUnit's `@tag :tmp_dir`: that tag makes `harness/tmp/<Module>/<test>`
  inside the project directory and leaves it there, and in an agent's worktree those untracked
  files put the mission's footprint criterion out of scope (rep 4, mission arm: every ticket ran to
  the cap while the agent chased files it never made).
  """
  @spec setup_dir(String.t()) :: String.t()
  def setup_dir(prefix) do
    dir = dir(prefix)
    File.mkdir_p!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end

# Properties every run must hold at rest, asserted after each full-run test (`Harness.RunInvariants.track/1`),
# and the scripted model new full-run tests share.
Code.require_file("support/run_invariants.exs", __DIR__)
Code.require_file("support/scripted_model.exs", __DIR__)

# Layer (b): runs driven by the real Oban engine (`Harness.EngineCase`, docs/design/test-suite/engine.md).
# Everything beyond the gate's two smoke tests carries `@tag :engine` and is excluded here:
#   mix test --only engine        (scripts/engine-tests.sh)
Code.require_file("support/engine_case.exs", __DIR__)

# The promotion slot round-trip's scripted decoder (`Harness.Promotion.Test.Decoder`).
Code.require_file("support/promotion_test.exs", __DIR__)

# The A/B bench hides harness/missions/m1-ash-bench from an agent's worktree
# (scripts/bench-lib.sh). Tests tagged :needs_bench_dir read that directory: they test the
# bench's own machinery, not the code a ticket is about. Without the directory they are
# excluded, so the suite an agent runs, the mission done-check runs and the evaluator runs
# in a hidden worktree is the same suite, and it is green before the agent acts.
bench_dir? = File.dir?(Path.expand("../missions/m1-ash-bench", __DIR__))

# Tags that are not part of the default run; each has a documented `mix test --only <tag>` and a script under
# scripts/. `:nightly` is the property layer's deep and stateful half (docs/design/test-suite/properties.md,
# `scripts/properties-nightly.sh`); `:engine` is the real-engine layer (docs/design/test-suite/engine.md,
# `scripts/engine-tests.sh`). `:chaos` starts child BEAMs and kills them (docs/design/test-suite/chaos.md): minutes,
# `scripts/chaos.sh`.
on_demand = [nightly: true, engine: true, chaos: true, live_sandbox: true]

# The closed child view needs a host that can give a child its own user+PID
# namespace (bwrap or unshare). Where the kernel refuses it, the tests that
# assert real closed-view runs cannot pass; they carry the `:closed_view` tag
# and are excluded here, so the suite stays green on such hosts. The refusal
# itself stays covered by the probe tests, which run everywhere.
# The closed-view tests run by default, including on hosts that refuse the
# view (they are a security canary and must fail there). A developer may opt
# out explicitly on such a host; CI and a required view never opt out.
#   HARNESS_SKIP_CLOSED_VIEW_TESTS=1 mix test
defmodule Harness.TestSkip do
  @moduledoc false

  @opt_in_env "HARNESS_SKIP_CLOSED_VIEW_TESTS"
  def opt_in_env, do: @opt_in_env

  def skip_closed_view? do
    opt_in? = System.get_env(@opt_in_env) in ["1", "true", "yes"]
    ci? = System.get_env("CI") not in [nil, ""]
    required? = System.get_env("HARNESS_CLOSED_CHILD_VIEW") in ["required", "1", "true"]

    available? =
      Code.ensure_loaded?(Harness.Execution.ClosedChildView) and
        Harness.Execution.ClosedChildView.available?()

    not available? and opt_in? and not ci? and not required?
  end

  @doc "How many test declarations carry the :closed_view tag in this suite."
  def closed_view_test_count do
    Path.wildcard(Path.expand("**/*_test.exs", __DIR__))
    |> Enum.map(&File.read!/1)
    |> Enum.map(&count_tagged/1)
    |> Enum.sum()
  end

  defp count_tagged(source) do
    {_mode, count} =
      source
      |> String.split("\n")
      |> Enum.reduce({nil, 0}, fn line, {mode, count} ->
        cond do
          line =~ ~r/^\s*@describetag :closed_view/ ->
            {:describe, count}

          line =~ ~r/^\s*@tag :closed_view/ ->
            {:one, count}

          mode == :describe and line =~ ~r/^  end\s*$/ ->
            {nil, count}

          mode in [:describe, :one] and line =~ ~r/^\s*test\s+"/ ->
            {if(mode == :one, do: nil, else: :describe), count + 1}

          true ->
            {mode, count}
        end
      end)

    count
  end
end

closed_view_tags =
  if Harness.TestSkip.skip_closed_view?() do
    IO.puts(
      "[test_helper] skipping #{Harness.TestSkip.closed_view_test_count()} :closed_view tests " <>
        "(developer opt-in #{Harness.TestSkip.opt_in_env()})"
    )

    [closed_view: true]
  else
    []
  end

ExUnit.start(
  exclude: on_demand ++ if(bench_dir?, do: [], else: [needs_bench_dir: true]) ++ closed_view_tags
)
