defmodule Fixture.Port.Command do
  @moduledoc """
  What `mix fixture.port.ask` does, as a function the tests call: the `ask` verb of the
  procure-to-pay port (`AshAsker.Port.Ask`), run through the ontology-only asker.

      mix fixture.port.ask --wording FILE --slice SLICE_ID --tenant ID [--timeout 150] [--max-cost-usd 1.00] CQ_ID PARAMS_JSON

  The parameters are the last argument, as the port contract has it. `--wording` is the
  candidate's table (a JSON object, cq-id to a template with `{slot}` holes); `--tenant`
  holds the landed and projected slice and `--slice` is its id, the base of every address
  the answer cites.

  `run/2` returns `{exit_code, stdout}`: the exit code of the contract and the one JSON
  document to print. Nothing else is printed to stdout.

  **The time limit.** A port call over 180 seconds is `unknown`. The asker stops itself
  at `--timeout` (default 150) seconds: before each step it checks the clock and stops
  the run, and a step that does not return by the limit plus a short grace is cut off.
  Either way the output is a null answer with the gap `failed`, exit 0, never a guess.

  **The guard.** A live run needs the owner's approval for the cloud model and its key
  (`AshAsker.Spend.guard/0`). Without them nothing is called and the exit is 1.

  `opts`: `:runner`, `fn text, deadline_ms -> {:ok, record_map} | {:error, message}` (the
  live asker by default), and `:wording`, the table itself (read from `--wording` by
  default), and `:grace_ms`, how long past the limit a step may take to return.
  """

  alias Fixture.Ask
  alias AshAsker.Spend
  alias Fixture.Ask.Overlay
  alias AshAsker.Port.Ask, as: Port

  @switches [
    wording: :string,
    slice: :string,
    tenant: :string,
    timeout: :integer,
    max_cost_usd: :float
  ]
  @default_timeout 150
  @grace_ms 8_000

  @spec run([String.t()], keyword()) :: {0..4, String.t()}
  def run(argv, opts \\ []) do
    with {:ok, args, rest} <- parse(argv),
         {:ok, {cq_id, params}} <- Port.request(rest),
         {:ok, wording} <- wording(args, opts),
         {:ok, text} <- Port.realise(wording, cq_id, params) do
      runner = Keyword.get(opts, :runner, &live(args, &1, &2))
      deadline = args.timeout * 1000

      case await(runner, cq_id, text, deadline, Keyword.get(opts, :grace_ms, @grace_ms)) do
        {:ok, record} -> {0, Jason.encode!(Port.output(record))}
        {:error, message} -> Port.error(:internal, message)
      end
    else
      {:error, {code, message}} -> Port.error(code, message)
    end
  end

  defp parse(argv) do
    case OptionParser.parse(argv, strict: @switches) do
      {flags, rest, []} ->
        {:ok, defaults(Map.new(flags)), rest}

      {_flags, _rest, invalid} ->
        {:error, {:invalid_params, "unknown options #{inspect(Enum.map(invalid, &elem(&1, 0)))}"}}
    end
  end

  defp defaults(args) do
    args
    |> Map.put_new(:timeout, @default_timeout)
    |> Map.put_new(:max_cost_usd, 1.0)
  end

  defp wording(args, opts) do
    case Keyword.fetch(opts, :wording) do
      {:ok, table} -> {:ok, table}
      :error -> read_wording(args)
    end
  end

  defp read_wording(%{wording: path}) do
    with {:ok, text} <- File.read(path),
         {:ok, %{} = table} <- Jason.decode(text) do
      {:ok, table}
    else
      _ -> {:error, {:internal, "the wording table #{path} is unreadable"}}
    end
  end

  defp read_wording(_args), do: {:error, {:invalid_params, "--wording FILE is required"}}

  # The runner runs in a task so a step that never returns is still cut off.
  defp await(runner, cq_id, text, deadline_ms, grace_ms) do
    task = Task.async(fn -> runner.(%{"id" => cq_id, "text" => text}, deadline_ms) end)

    case Task.yield(task, deadline_ms + grace_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, "the asker stopped: #{inspect(reason)}"}
      nil -> {:ok, %{"answer" => nil}}
    end
  end

  # --- the live asker ---------------------------------------------------------

  defp live(args, question, deadline_ms) do
    estimate = Spend.estimate(1, Ask.limits()["token_budget"])

    with :ok <- need(args, :tenant, "--tenant ID is required"),
         :ok <- need(args, :slice, "--slice SLICE_ID is required"),
         :ok <- within_cap(estimate, args.max_cost_usd),
         :ok <- Spend.guard(),
         {:ok, _apps} <- Application.ensure_all_started(:fixture),
         {:ok, place} <- place(args.tenant),
         {:ok, setup} <- Ask.prepare(place, Overlay.regenerate(), slice: args.slice) do
      stop_at = System.monotonic_time(:millisecond) + deadline_ms

      {record, _run} =
        Ask.ask(setup, question, before_step: &before_step(&1, stop_at, args.max_cost_usd))

      {:ok, AshAcceptance.AgentRun.to_json(record)}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "the asker cannot be built: #{inspect(reason)}"}
    end
  end

  defp need(args, key, message), do: if(Map.has_key?(args, key), do: :ok, else: {:error, message})

  defp before_step(run, stop_at, cap) do
    used = Ask.usage(run)

    cond do
      System.monotonic_time(:millisecond) >= stop_at -> {:stop, :deadline}
      Spend.usd(used.input, used.output) >= cap -> {:stop, :cap}
      true -> :ok
    end
  end

  defp within_cap(estimate, cap) do
    if estimate.usd <= cap,
      do: :ok,
      else:
        {:error,
         "refused: a call could cost up to $#{Spend.format(estimate.usd)}, over the cap of $#{Spend.format(cap)}; nothing was called"}
  end

  defp place(tenant) do
    case Fixture.Grants.root_unit(tenant) do
      nil -> {:error, "tenant #{tenant} has no root business unit"}
      unit -> {:ok, %{organization_id: tenant, business_unit_id: unit.id}}
    end
  end
end
