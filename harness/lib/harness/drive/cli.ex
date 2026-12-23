defmodule Harness.Drive.CLI do
  @moduledoc """
  The command line over `Harness.Drive`: `run/2` takes the words after `harness` and returns
  `{exit_code, json}`. `bin/harness` calls it on the running node (an Erlang call, no network
  service); a front end can call it too.

      harness submit <task.md> (--repo <path> [--base <commit>] [--data <dir>] | --workspace <id>) [--agent <key>]
      harness status <run>
      harness events <run> [--since <cursor>]
      harness diff <run>
      harness verdict <run>
      harness accept <run> --digest <digest> [--note <text>]
      harness reject <run> --reason <text>
      harness repair <run> --note <text>
      harness cancel <run>

  Every answer is one JSON object. Success exits 0 and carries the verb's data; a refusal or an
  error exits 1 with `{"error": ...}`; a command line that is not one of these exits 2 with the usage.
  `submit` takes the task's text from the caller (`opts.task_text`), which reads the file where the
  caller is, so the runtime need not see the caller's disk. `--repo` and `--data` are paths on the
  runtime's disk; give them absolute.
  """

  alias Harness.Drive

  @usage """
  usage: harness <verb> ...
    submit <task.md> (--repo <path> [--base <commit>] [--data <dir>] | --workspace <id>) [--agent <key>]
    status <run>
    events <run> [--since <cursor>]
    diff <run>
    verdict <run>
    accept <run> --digest <digest> [--note <text>]
    reject <run> --reason <text>
    repair <run> --note <text>
    resume <run> [--note <text>]
    continue <run> --note <text>
    cancel <run>
    release <run>
    land <run> [--task-file <path>]
    pin-move <repo> <sha> [--issue <id>] [--note <text>] [--execute] [--root <path>]
  """

  @doc "Run `argv`; `opts` may carry `:task_text` (a `submit`'s task file, read by the caller)."
  @spec run([String.t()], map()) :: {0 | 1 | 2, String.t()}
  def run(argv, opts \\ %{}) do
    # Called from another node, this process would write its (and its children's) log lines to the
    # caller's terminal, ahead of the JSON. The runtime's own output stays the runtime's.
    Process.group_leader(self(), Process.whereis(:user))

    case dispatch(argv, opts) do
      {:ok, data} -> {0, encode(data)}
      {:error, reason} -> {1, encode(%{error: reason(reason)})}
      :usage -> {2, encode(%{error: "usage", usage: @usage})}
    end
  end

  defp dispatch(["submit", _file | rest], opts) do
    case {Map.get(opts, :task_text), flags(rest)} do
      {nil, _} -> {:error, "submit needs the task file's text from the caller"}
      {text, {:ok, flags}} -> submit(text, flags)
      {_, :error} -> :usage
    end
  end

  defp dispatch(["status", run], _opts), do: Drive.status(run)

  defp dispatch(["events", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         {:ok, since} <- since(flags["since"]) do
      Drive.events(run, since)
    end
  end

  defp dispatch(["diff", run], _opts), do: Drive.diff(run)
  defp dispatch(["verdict", run], _opts), do: Drive.verdict(run)
  defp dispatch(["cancel", run], _opts), do: Drive.cancel(run)
  defp dispatch(["release", run], _opts), do: Drive.release(run)

  defp dispatch(["accept", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         do: Drive.decide(run, :accept, digest: flags["digest"], note: flags["note"])
  end

  defp dispatch(["reject", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         do: Drive.decide(run, :reject, reason: flags["reason"])
  end

  defp dispatch(["repair", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         do: Drive.decide(run, :repair, note: flags["note"])
  end

  defp dispatch(["resume", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest), do: Drive.resume(run, note: flags["note"])
  end

  defp dispatch(["continue", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest), do: Drive.continue(run, note: flags["note"])
  end

  defp dispatch(["land", run | rest], opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         {:ok, text} <- task_text(flags["task-file"], opts) do
      Drive.land(run, task: text)
    end
  end

  # pin-move moves one vendored pin to a merged upstream commit: the record edit, the clone
  # move, the gate and the pull request (execute). Without --execute it plans and checks only.
  defp dispatch(["pin-move", repo, sha | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest) do
      Harness.Vendor.Pin.move(repo, sha,
        issue: flags["issue"],
        note: flags["note"],
        execute: flags["execute"] == "true",
        root: flags["root"]
      )
    end
  end

  defp dispatch(_other, _opts), do: :usage

  # A land's task text: from the caller-read file (--task-file), or what the caller passed in
  # opts like a submit's task_text.
  defp task_text(path, _opts) when is_binary(path), do: {:ok, File.read!(path)}
  defp task_text(_path, opts), do: {:ok, opts[:task_text]}

  defp submit(text, flags) do
    opts =
      for {flag, key} <- [
            {"workspace", :workspace},
            {"repo", :repo},
            {"base", :base},
            {"data", :data},
            {"agent", :agent}
          ],
          flags[flag],
          do: {key, flags[flag]}

    Drive.submit(text, opts)
  end

  # `--name value` pairs only. A word that is not one is a usage error.
  defp flags(words) do
    words
    |> Enum.chunk_every(2)
    |> Enum.reduce_while({:ok, %{}}, fn
      ["--" <> name, value], {:ok, acc} -> {:cont, {:ok, Map.put(acc, name, value)}}
      _other, _acc -> {:halt, :error}
    end)
  end

  defp flags_or_usage(words) do
    case flags(words) do
      {:ok, flags} -> {:ok, flags}
      :error -> :usage
    end
  end

  defp since(nil), do: {:ok, 0}

  defp since(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, "--since must be a non-negative integer"}
    end
  end

  defp reason([_ | _] = reasons), do: Enum.join(reasons, "; ")
  defp reason(reason) when is_binary(reason), do: reason
  defp reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason({tag, detail}) when is_atom(tag), do: "#{tag}: #{inspect_detail(detail)}"
  defp reason(other), do: inspect(other)

  defp inspect_detail(detail) when is_binary(detail), do: detail
  defp inspect_detail(detail), do: inspect(detail)

  defp encode(data), do: data |> scrub() |> Jason.encode!()

  # A patch can hold bytes that are not text; JSON cannot.
  defp scrub(data) when is_binary(data), do: String.replace_invalid(data)
  defp scrub(%DateTime{} = data), do: data
  defp scrub(%{__struct__: _} = data), do: data
  defp scrub(data) when is_map(data), do: Map.new(data, fn {k, v} -> {k, scrub(v)} end)
  defp scrub(data) when is_list(data), do: Enum.map(data, &scrub/1)
  defp scrub(data), do: data
end
