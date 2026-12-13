defmodule Harness.Contracts.PinsTest do
  @moduledoc """
  A vendor bump is a deliberate act, not a silent edit of `mix.lock` (docs/design/test-suite/contracts.md).

  Each contract module (`Harness.Contracts.*Test`) opens with `pins/0`: the versions or commit it was
  written against. This test compares them with what the repository records today:

    * hex packages (`ash`, `ash_oban`, `oban`, `req_llm`): the version in `mix.lock`, and the version
      of the code that is actually compiled (a half-updated checkout fails here, not three layers down);
    * vendored checkouts (`ash_agent`): the SHA in the `vendor/PINS.md` table.

  When a pin moves, this test is red until the contract tests have been re-read against the new
  release: open the dependency's changelog, run `mix test --only contract`, fix what moved, and only then
  update the pin in the contract module named in the failure. It also fails when a dependency the
  harness's correctness stands on has no contract module at all.

  The vendor checkout's own git HEAD is deliberately not compared: the gate script puts every vendor at
  the PINS.md SHA by construction (the check would be a tautology there), and bench and agent worktrees
  borrow whatever clone the host has (it would turn a green suite red where the suite is used).
  """
  # Not async: it reads the other contract modules, which must all be loaded (ExUnit runs async modules while
  # later test files are still being loaded).
  use ExUnit.Case, async: false

  @moduletag :contract

  @root Path.expand("../..", __DIR__)

  @contracts [
    Harness.Contracts.AshAgentTest,
    Harness.Contracts.AshObanTest,
    Harness.Contracts.ObanEngineTest,
    Harness.Contracts.ReqLLMTest,
    Harness.Contracts.AshCastTest
  ]

  # The dependencies whose behaviour the harness's correctness rests on: each must be pinned by a contract.
  @required ~w(ash ash_agent ash_oban oban req_llm)a

  defp declared do
    for module <- @contracts,
        {dep, pin} <- pins_of(module),
        do: {dep, pin, module}
  end

  # The contract modules are test modules: they exist once their files are loaded, so this file cannot
  # run alone (`mix test test/contracts` or `--only contract` loads them all).
  defp pins_of(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        module.pins()

      _ ->
        flunk(
          "#{inspect(module)} is not loaded: run `mix test test/contracts` (or `--only contract`), not this file alone"
        )
    end
  end

  defp lock do
    {lock, _binding} = Code.eval_file(Path.join(@root, "mix.lock"))
    lock
  end

  defp pins_md do
    rows =
      Path.join(@root, "../vendor/PINS.md")
      |> File.read!()
      |> then(&Regex.scan(~r/^\| `([a-z_]+)` \| `([0-9a-f]{7,40})` \|/m, &1))

    Map.new(rows, fn [_, repo, sha] -> {String.to_atom(repo), sha} end)
  end

  defp remedy(module),
    do:
      "Read the dependency's changelog, re-run `mix test --only contract`, fix what moved, then update " <>
        "`pins/0` in #{inspect(module)}."

  test "every contract module exists and declares at least one pin" do
    for module <- @contracts do
      assert pins_of(module) != [], "#{inspect(module)} pins nothing"
    end
  end

  test "each dependency the harness stands on is pinned by some contract" do
    pinned = declared() |> Enum.map(&elem(&1, 0)) |> MapSet.new()
    missing = Enum.reject(@required, &MapSet.member?(pinned, &1))
    assert missing == [], "no contract module pins #{inspect(missing)}"
  end

  test "hex pins equal the version in mix.lock" do
    lock = lock()

    for {dep, pin, module} <- declared(), Map.has_key?(lock, dep) do
      {:hex, ^dep, locked, _hash, _managers, _deps, _repo, _outer} = Map.fetch!(lock, dep)

      assert pin == locked,
             "mix.lock has #{dep} #{locked}, #{inspect(module)} was written against #{pin}. " <>
               remedy(module)
    end
  end

  test "the compiled code is the locked version (no half-updated checkout)" do
    lock = lock()

    for {dep, _pin, _module} <- declared(), Map.has_key?(lock, dep) do
      {:hex, ^dep, locked, _hash, _managers, _deps, _repo, _outer} = Map.fetch!(lock, dep)

      assert to_string(Application.spec(dep, :vsn)) == locked,
             "#{dep} is compiled at a version other than mix.lock's #{locked}: run `mix deps.get && mix compile`"
    end
  end

  test "vendored pins equal the SHA recorded in vendor/PINS.md" do
    lock = lock()
    md = pins_md()
    assert map_size(md) >= 3, "vendor/PINS.md: the table was not parsed (#{inspect(md)})"

    for {dep, pin, module} <- declared(), not Map.has_key?(lock, dep) do
      recorded = Map.get(md, dep)
      assert recorded, "#{dep} is neither in mix.lock nor in vendor/PINS.md"

      assert String.starts_with?(recorded, pin) or String.starts_with?(pin, recorded),
             "vendor/PINS.md pins #{dep} at #{recorded}, #{inspect(module)} was written against #{pin}. " <>
               remedy(module)
    end
  end

  test "every pin is a plain version or a full SHA" do
    # Anything else is a typo that compares equal to nothing.
    for {dep, pin, module} <- declared() do
      assert pin =~ ~r/^(\d+\.\d+\.\d+|[0-9a-f]{40})$/,
             "#{inspect(module)} pins #{dep} at #{inspect(pin)}"
    end
  end
end
