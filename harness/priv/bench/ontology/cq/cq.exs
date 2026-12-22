# CQ sets: validate a root, write or check its lock, admit run records.
#
#   mix run --no-start priv/bench/ontology/cq/cq.exs validate ROOT...
#   mix run --no-start priv/bench/ontology/cq/cq.exs lock ROOT [--check]
#   mix run --no-start priv/bench/ontology/cq/cq.exs admit --key-root DIR --root ROOT [--root ROOT] RECORDS.jsonl
#
# Every command exits non-zero on any problem, refusal or refused record. See README.md.

Code.require_file("cq_lib.exs", __DIR__)

defmodule Harness.Bench.Cq.Cli do
  @moduledoc false

  alias Harness.Bench.Cq.{Lock, Root, RunRecord}

  def main(["validate" | dirs]) when dirs != [] do
    results =
      for dir <- dirs do
        case Root.load(dir) do
          {:ok, root} ->
            counts =
              root.templates
              |> Enum.frequencies_by(& &1.template["archetype"])
              |> Enum.sort()
              |> Enum.map_join(", ", fn {a, n} -> "#{a} #{n}" end)

            IO.puts("#{dir}: #{length(root.templates)} templates valid (#{counts})")
            :ok

          {:error, problems} ->
            Enum.each(problems, &IO.puts(:stderr, &1))
            :error
        end
      end

    if Enum.all?(results, &(&1 == :ok)), do: :ok, else: halt("validate: problems above")
  end

  def main(["lock", dir | rest]) when rest in [[], ["--check"]] do
    root = load!(dir)
    {:ok, status} = status!(root)
    IO.puts(Mix.Tasks.AshAcceptance.Lock.format(status))

    cond do
      AshAcceptance.Lock.refused(status) != [] ->
        halt("lock: refused; nothing written")

      rest == ["--check"] ->
        with {:error, problems} <- Lock.current?(root) do
          Enum.each(problems, &IO.puts(:stderr, &1))
          halt("lock: not current; run without --check")
        end

      true ->
        case Lock.write(root) do
          :ok -> IO.puts("lock: wrote #{AshAcceptance.Lock.path(dir)}")
          {:error, refused} -> halt("lock: #{Enum.join(refused, "; ")}")
        end
    end
  end

  def main(["admit" | args]) do
    {opts, files, invalid} = OptionParser.parse(args, strict: [key_root: :string, root: :keep])

    unless (invalid == [] and files != [] and opts[:key_root]) && Keyword.has_key?(opts, :root),
      do: usage()

    ctx =
      case RunRecord.context(Keyword.get_values(opts, :root), opts[:key_root]) do
        {:ok, ctx} ->
          ctx

        {:error, problems} ->
          Enum.each(problems, &IO.puts(:stderr, &1))
          halt("admit: the roots do not load or are not locked")
      end

    records =
      for file <- files,
          {line, n} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          String.trim(line) != "" do
        case Jason.decode(line) do
          {:ok, record} -> record
          {:error, _} -> {:not_json, "#{file}:#{n}"}
        end
      end

    %{admitted: admitted, refused: refused} = RunRecord.admit_all(records, ctx)

    for {record, reasons} <- refused do
      where =
        case record do
          {:not_json, at} -> at
          %{"criterion" => c, "run_id" => r} -> "#{r} #{c}"
          _ -> "a record"
        end

      IO.puts("refused  #{where}: #{Enum.join(reasons, "; ")}")
    end

    IO.puts("admit: #{length(admitted)} admitted, #{length(refused)} refused")
    if refused != [], do: halt("admit: refused records above")
  end

  def main(_), do: usage()

  defp load!(dir) do
    case Root.load(dir) do
      {:ok, root} ->
        root

      {:error, problems} ->
        Enum.each(problems, &IO.puts(:stderr, &1))
        halt("#{dir}: does not load")
    end
  end

  defp status!(root) do
    case Lock.status(root) do
      {:ok, status} ->
        {:ok, status}

      {:error, problems} ->
        Enum.each(problems, &IO.puts(:stderr, &1))
        halt("lock: the lock does not read")
    end
  end

  defp usage,
    do:
      halt(
        "usage: cq.exs validate ROOT... | lock ROOT [--check] | admit --key-root DIR --root ROOT [--root ROOT] RECORDS.jsonl"
      )

  defp halt(message) do
    IO.puts(:stderr, message)
    System.halt(1)
  end
end

Harness.Bench.Cq.Cli.main(System.argv())
