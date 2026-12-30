defmodule Mix.Tasks.Harness.Replay do
  @moduledoc """
  Prints the counterexample a replay token names, from the property evidence
  file.

      mix harness.replay <token>

  Decodes the token to `{property, seed}`, finds the counterexample line the
  failing run appended (the evidence file: `--evidence PATH`, else the
  `:harness` application env `:verify_evidence_path`, else
  `HARNESS_VERIFY_EVIDENCE`), and prints it as JSON with the command that
  reruns the property at the recorded seed. Exits 1 when the token decodes but
  no counterexample answers to it — the failure is no longer recorded — and
  exits 2 on a token that was never one of this module's.
  """

  use Mix.Task

  alias Harness.Verify.Counterexample

  @shortdoc "print the counterexample a replay token names"

  @impl Mix.Task
  def run(args) do
    {opts, argv, _invalid} = OptionParser.parse(args, strict: [evidence: :string])

    case argv do
      [token] ->
        path = evidence_path(opts)

        case path && find(path, token) do
          {:ok, counterexample} ->
            {_property, seed} = Counterexample.from_token(token)

            counterexample
            |> Map.put(:rerun, "HARNESS_PROPERTY_SEED=#{seed} mix test <the property file>")
            |> Jason.encode!(pretty: true)
            |> Mix.shell().info()

          nil ->
            Mix.shell().error(
              "no counterexample recorded for this token (evidence file: #{path || "none configured"}); " <>
                "the failure is no longer in the record"
            )

            exit({:shutdown, 1})

          {:error, message} ->
            Mix.shell().error(message)
            exit({:shutdown, 2})
        end

      _ ->
        Mix.shell().error("usage: mix harness.replay <token> [--evidence PATH]")
        exit({:shutdown, 2})
    end
  end

  defp evidence_path(opts) do
    opts[:evidence] || Application.get_env(:harness, :verify_evidence_path) ||
      System.get_env("HARNESS_VERIFY_EVIDENCE")
  end

  defp find(path, token) do
    {property, seed} = Counterexample.from_token(token)
    expected = Counterexample.replay_token(property, seed)

    path
    |> File.stream!()
    |> Enum.find_value(fn line ->
      case Jason.decode(line) do
        {:ok, %{"replay" => ^expected} = row} -> {:ok, row}
        _ -> nil
      end
    end)
  rescue
    File.Error -> {:error, "evidence file #{path} is missing"}
    e in ArgumentError -> {:error, Exception.message(e)}
  end
end
