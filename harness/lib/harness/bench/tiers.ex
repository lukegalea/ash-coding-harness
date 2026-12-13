defmodule Harness.Bench.Tiers do
  @moduledoc """
  The difficulty tier of each bench ticket: `easy` (the regression set: a weak model
  solves it every time), `discriminating` (a weak model solves it some of the time, or the weak
  and the strong model disagree) and `hard` (neither solves it, or only the strong one does).

  The tiers live in `missions/m1-ash-bench/tiers.tsv` (`ticket`, `tier`, `basis`; `#` lines are
  comments), beside the tickets and not in `priv/`: the bench is hidden from the agent's worktree
  (`scripts/bench-lib.sh`), and a list of ticket names with their difficulty and the models'
  results must be hidden with it. A tier is a property of one model's results, not of the ticket
  file. `Harness.Bench.Pool.format/2` prints them, and the bench driver can read the same file
  to fire only the discriminating and hard tickets.
  """

  @tiers ~w(easy discriminating hard)

  @doc "The tier names, easiest first."
  @spec names() :: [String.t()]
  def names, do: @tiers

  @doc "The default file: `tiers.tsv` of the m1 bench set."
  @spec default_path() :: Path.t()
  def default_path, do: Path.join(Harness.Mission.Catalogue.root(), "m1-ash-bench/tiers.tsv")

  @doc "The tiers of `path`, by ticket: `%{ticket => %{tier: tier, basis: text}}`."
  @spec read(Path.t()) :: %{optional(String.t()) => %{tier: String.t(), basis: String.t()}}
  def read(path \\ default_path()), do: path |> File.read!() |> parse()

  @doc "Parses tier text. Raises on an unknown tier name or a repeated ticket."
  @spec parse(String.t()) :: %{optional(String.t()) => %{tier: String.t(), basis: String.t()}}
  def parse(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reject(&(String.starts_with?(&1, "#") or String.starts_with?(&1, "ticket\t")))
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, "\t", parts: 3) do
        [ticket, tier, basis] when tier in @tiers ->
          if Map.has_key?(acc, ticket),
            do: raise(ArgumentError, "tiers: #{ticket} is listed twice")

          Map.put(acc, ticket, %{tier: tier, basis: basis})

        [ticket, tier | _] ->
          raise ArgumentError,
                "tiers: #{ticket} has tier #{inspect(tier)}; expected one of #{Enum.join(@tiers, ", ")}"

        _ ->
          raise ArgumentError, "tiers: not `ticket<TAB>tier<TAB>basis`: #{inspect(line)}"
      end
    end)
  end

  @doc "The tickets in the given tiers, sorted."
  @spec tickets(map(), [String.t()]) :: [String.t()]
  def tickets(tiers, wanted) do
    for({t, %{tier: tier}} <- tiers, tier in wanted, do: t) |> Enum.sort()
  end
end
