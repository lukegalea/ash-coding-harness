defmodule Harness.Verify.Property do
  @moduledoc """
  One shrinking property, checked and recorded.

  `check/4` wraps `StreamData.check_all/3`: it drives the generator with one
  recorded seed, and when the property fails it builds a
  `Harness.Verify.Counterexample` (property, seed, shrunk input, replay token),
  appends it to the evidence file when one is configured, and returns it. A
  property that fails inside a test still fails: the `probe/3` helper in the
  property support raises `ExUnit.AssertionError` with the counterexample, so
  the suite is red and the failure names itself.

  Two property shapes:

    * a predicate, `(input -> boolean)` — false fails, with `{:error, %{input: input}}`
      as the term StreamData shrinks;
    * a verdict, `(input -> {:ok, term} | {:error, %{input: input, observed: term, expected: term}})` —
      the same term shape, so the shrunk counterexample carries what was observed
      beside what was expected.

  The seed: `opts[:seed]`, else the integer in `HARNESS_PROPERTY_SEED`, else one
  drawn from the system time. Whatever seed ran is recorded on the
  counterexample, so a failure replays (`HARNESS_PROPERTY_SEED=<seed> mix test
  <file>`, `mix harness.replay <token>`). Evidence rows are opt-in: the path
  comes from `opts[:evidence_path]` or the `:harness` application env
  `:verify_evidence_path`; with neither, checking writes nothing.
  """

  alias Harness.Verify.Counterexample

  @doc """
  Checks `fun` over `generator`. Returns `:ok` when every run holds, or
  `{:error, counterexample}` for the smallest failing input — the caller decides
  what a failure does (the property support raises with it).
  """
  @spec check(
          String.t(),
          StreamData.t(),
          (term() -> boolean() | {:ok, term()} | {:error, map()}),
          keyword()
        ) ::
          :ok | {:error, Counterexample.t()}
  def check(name, generator, fun, opts \\ [])
      when is_binary(name) and is_function(fun, 1) and is_list(opts) do
    seed = seed(opts)
    max_runs = Keyword.get(opts, :max_runs, 100)
    fun = wrap(fun)

    case StreamData.check_all(generator, [initial_seed: {0, 0, seed}, max_runs: max_runs], fun) do
      {:ok, _} ->
        :ok

      {:error, error_map} ->
        counterexample = Counterexample.new(name, seed, error_map)
        record(counterexample, opts)
        {:error, counterexample}
    end
  end

  # A predicate fails with just the input; a verdict property's own
  # `{:error, meta}` passes through untouched, so whatever it carries (observed,
  # expected) rides the shrink to the counterexample.
  defp wrap(fun) do
    fn input ->
      case fun.(input) do
        false -> {:error, %{input: input}}
        true -> {:ok, nil}
        # a check that already shaped its own success
        :ok -> {:ok, :ok}
        {:ok, _} = ok -> ok
        {:error, _} = error -> error
      end
    end
  end

  # One integer, ExUnit-shaped: the macro seeds integer seeds as {0, 0, seed},
  # so a recorded seed replays identically through `check all` and through here.
  defp seed(opts) do
    case Keyword.get(opts, :seed) do
      nil ->
        case System.get_env("HARNESS_PROPERTY_SEED") do
          <<n::binary>> ->
            {seed, ""} = Integer.parse(String.trim(n))
            seed

          nil ->
            :erlang.phash2({:harness_verify, self(), System.system_time()})
        end

      seed when is_integer(seed) ->
        seed
    end
  end

  defp record(counterexample, opts) do
    path =
      Keyword.get(opts, :evidence_path) || Application.get_env(:harness, :verify_evidence_path)

    if path do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Counterexample.evidence_line(counterexample), [:append])
    end

    :ok
  end
end
