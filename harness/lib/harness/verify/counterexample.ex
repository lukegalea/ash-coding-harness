defmodule Harness.Verify.Counterexample do
  @moduledoc """
  A failing property's counterexample, kept as evidence: which property failed,
  the seed that drove it, the shrunk input, and a replay token.

  `Harness.Verify.Property.check/4` builds one when a property fails and raises
  with it, so the test still fails and the failure names itself. The replay
  token decodes to `{property, seed}`; with the seed exported
  (`HARNESS_PROPERTY_SEED=<seed>`), the same property reruns the same cases, and
  `mix harness.replay <token>` prints the recorded counterexample from the
  evidence file.
  """

  @derive Jason.Encoder
  defstruct [:property, :seed, :shrunk, :shrink_steps, :replay, :observed, :expected]

  @type t :: %__MODULE__{
          property: String.t(),
          seed: integer(),
          shrunk: term(),
          shrink_steps: non_neg_integer() | nil,
          replay: String.t() | nil,
          observed: term() | nil,
          expected: term() | nil
        }

  @doc """
  Builds the counterexample of `property` run at integer `seed` from
  `StreamData.check_all/3`'s error map: `:shrunk_failure` (the `{:error, meta}`
  term the property returned at the smallest failing input), `:nodes_visited`.
  `meta` carries the `:input` and may carry `:observed` and `:expected`.
  """
  @spec new(String.t(), integer(), map()) :: t()
  def new(property, seed, error_map) when is_binary(property) and is_integer(seed) do
    shrunk = get_in(error_map, [:shrunk_failure, :input])
    meta = error_map[:shrunk_failure] || %{}

    %__MODULE__{
      property: property,
      seed: seed,
      shrunk: shrunk,
      shrink_steps: error_map[:nodes_visited],
      replay: replay_token(property, seed),
      observed: meta[:observed],
      expected: meta[:expected]
    }
  end

  @doc """
  The replay token of a property run: the property and its seed, term-encoded
  and URL-safe, no padding. Decodes with `from_token/1`.
  """
  @spec replay_token(String.t(), integer()) :: String.t()
  def replay_token(property, seed) when is_binary(property) and is_integer(seed),
    do: Base.url_encode64(:erlang.term_to_binary({property, seed}), padding: false)

  @doc """
  The `{property, seed}` a token names. Raises `ArgumentError` for anything that
  is not a token this module wrote: decoding and term decoding fail closed, and
  a token never evaluates arbitrary terms (`binary_to_term/2` with `:safe`).
  """
  @spec from_token(String.t()) :: {String.t(), integer()}
  def from_token(token) when is_binary(token) do
    decoded =
      case Base.url_decode64(token, padding: false) do
        {:ok, bytes} ->
          try do
            :erlang.binary_to_term(bytes, [:safe])
          rescue
            _ -> :not_a_token
          end

        :error ->
          :not_a_token
      end

    case decoded do
      {property, seed} when is_binary(property) and is_integer(seed) -> {property, seed}
      _ -> raise ArgumentError, "not a Harness.Verify replay token"
    end
  end

  @doc """
  The counterexample as one JSON line for the evidence file, or `nil` when no
  file is set. The line carries the struct and the token, so `mix harness.replay`
  can find it again.
  """
  @spec evidence_line(t()) :: String.t()
  def evidence_line(%__MODULE__{} = counterexample),
    do: Jason.encode!(counterexample) <> "\n"
end
