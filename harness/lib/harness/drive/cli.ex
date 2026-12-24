defmodule Harness.Drive.CLI do
  @moduledoc """
  The command line over `Harness.Drive`: `run/2` takes the words after `harness` and returns
  `{exit_code, json}`. `bin/harness` calls it on the running node (an Erlang call, no network
  service); a front end can call it too.

      harness submit <task.md> (--repo <path> [--base <commit>] [--data <dir>] | --workspace <id>) [--agent <key>]
      harness status <run>
      harness runs [--status <s>[,<s>..]] [--limit <n>] [--before <iso8601>]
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
    runs [--status <s>[,<s>..]] [--limit <n>] [--before <iso8601>]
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
    peers add <name> --card <url> [--workspace <w>] [--lane <lane>]
    peers ls
    peers hello [--name <n>] [--lane <lane>] [--secret <s>]
    send <peer> --subject <s> --body <b> [--thread <id>]
    inbox [--all true]
    read <id>
    mem set <key> <value...>
    mem get <key>
    templates ls
    template add <title> --goal-file <path> [--test <cmd>] [--scope <a,b>] [--tool-calls <n>] [--prompt-tokens <n>] [--output-tokens <n>] [--deadline <s>]
    template render <title> [--params <k=v,k=v>]
    mission-from <title> [--params <k=v,k=v>]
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

  defp dispatch(["runs" | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         {:ok, status} <- runs_status(flags),
         :ok <- validate_positive(flags["limit"]) do
      Drive.list_runs(
        status: status,
        limit: limit_of(flags),
        before: flags["before"]
      )
    end
  end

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

  # The mesh verbs: the peer registry, the hello round, send/inbox/read and the shared
  # memory. Everything is one JSON answer like every other verb.
  defp dispatch(["peers", "add", name | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         {:ok, card} <- require_flag(flags, "card") do
      Harness.Mesh.Peer
      |> Ash.Changeset.for_create(:register, %{
        name: name,
        card_url: card,
        workspace: flags["workspace"],
        lane: flags["lane"]
      })
      |> Ash.create(authorize?: false)
      |> case do
        {:ok, peer} -> {:ok, %{name: peer.name, card: peer.card_url}}
        e -> e
      end
    end
  end

  defp dispatch(["peers", "ls"], _opts) do
    peers = Harness.Mesh.Peer |> Ash.read!(authorize?: false)

    {:ok,
     for p <- peers do
       %{
         name: p.name,
         card: p.card_url,
         workspace: p.workspace,
         lane: p.lane,
         last_seen: iso_or_nil(p.last_seen_at)
       }
     end}
  end

  defp dispatch(["peers", "hello" | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest) do
      {:ok,
       Harness.Mesh.hello(
         name: flags["name"],
         lane: flags["lane"],
         secret: flags["secret"]
       )
       |> Enum.map(fn {peer, outcome} -> %{peer: peer, outcome: outcome} end)}
    end
  end

  defp dispatch(["send", peer | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         {:ok, subject} <- require_flag(flags, "subject"),
         {:ok, body} <- require_flag(flags, "body") do
      Harness.Mesh.send(peer, subject, body, thread_id: flags["thread"])
    end
  end

  defp dispatch(["inbox" | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest) do
      unread = flags["all"] != "true"

      {:ok,
       for m <- Harness.Mesh.inbox(unread) do
         %{id: m.id, from: m.peer, subject: m.subject, at: iso_or_nil(m.inserted_at)}
       end}
    end
  end

  defp dispatch(["read", id], _opts) do
    case Harness.Mesh.read_message(id) do
      {:ok, m} ->
        {:ok, %{id: m.id, from: m.peer, subject: m.subject, text: m.body, thread: m.thread_id}}

      e ->
        e
    end
  end

  defp dispatch(["mem", "set", key | value_words], _opts) do
    case value_words do
      [] -> {:error, "mem set needs a value"}
      words -> {:ok, Harness.Mesh.mem_set(key, Enum.join(words, " "))}
    end
  end

  defp dispatch(["mem", "get", key], _opts) do
    case Harness.Mesh.mem_get(key) do
      {:ok, value} -> {:ok, %{key: key, value: value}}
      e -> e
    end
  end

  # The template verbs (#180 stage 1): a parameterised task file. `render`
  # prints the task text; `mission-from` defines and approves the instance.
  defp dispatch(["templates", "ls"], _opts) do
    rows = Harness.Mission.Template |> Ash.read!(authorize?: false)

    {:ok,
     for t <- rows do
       %{title: t.title, params: t.params, test: t.test, scope: t.scope, envelope: t.envelope}
     end}
  end

  defp dispatch(["template", "add", title | rest], opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         {:ok, goal_path} <- require_flag(flags, "goal-file") do
      goal_text = Map.get(opts, :task_text) || File.read!(goal_path)

      attrs =
        %{
          title: title,
          goal_text: goal_text,
          params: Harness.Mission.Template.slots(goal_text),
          test: flags["test"],
          scope: split_list(flags["scope"]),
          envelope: template_envelope(flags)
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      Harness.Mission.Template
      |> Ash.Changeset.for_create(:declare, attrs)
      |> Ash.create(authorize?: false)
      |> case do
        {:ok, t} -> {:ok, %{title: t.title, params: t.params}}
        e -> e
      end
    end
  end

  defp dispatch(["template", "render", title | rest], opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         {:ok, text} <-
           Harness.Mission.Templates.render(title, params_map(flags, opts)) do
      {:ok, %{task_text: text}}
    end
  end

  defp dispatch(["mission-from", title | rest], opts) do
    with {:ok, flags} <- flags_or_usage(rest),
         {:ok, mission} <-
           Harness.Mission.Templates.instance(
             title,
             params_map(flags, opts),
             "cli/" <> Integer.to_string(System.unique_integer([:positive]))
           ) do
      {:ok, %{mission: mission.id, goal_item: mission.goal_item, agent: mission.agent_key}}
    end
  end

  defp dispatch(_other, _opts), do: :usage

  # `--params k=v,k=v` (comma-separated pairs; values carry no commas — stage 1).
  defp params_map(flags, opts) do
    case flags["params"] || opts[:params] do
      nil ->
        %{}

      raw when is_map(raw) ->
        raw

      raw ->
        raw
        |> String.split(",", trim: true)
        |> Map.new(fn pair ->
          [k, v] = String.split(pair, "=", parts: 2)
          {k, v}
        end)
    end
  end

  defp template_envelope(flags) do
    %{}
    |> maybe_env("max_tool_calls", flags["tool-calls"])
    |> maybe_env("max_prompt_tokens", flags["prompt-tokens"])
    |> maybe_env("max_output_tokens", flags["output-tokens"])
    |> maybe_env("deadline", flags["deadline"])
  end

  defp maybe_env(map, _key, nil), do: map

  defp maybe_env(map, key, value) do
    case Integer.parse(value) do
      {n, ""} -> Map.put(map, key, n)
      _ -> map
    end
  end

  defp split_list(nil), do: []
  defp split_list(raw), do: raw |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

  defp require_flag(flags, name) do
    case flags[name] do
      nil -> {:error, "--#{name} is required"}
      v -> {:ok, v}
    end
  end

  defp iso_or_nil(nil), do: nil
  defp iso_or_nil(dt), do: DateTime.to_iso8601(dt)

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

  @runs_statuses ~w(queued running waiting completed failed)

  defp runs_status(nil), do: {:ok, nil}
  defp runs_status(""), do: {:ok, nil}

  defp runs_status(value) do
    values = String.split(value, ",", trim: true)
    known = Enum.all?(values, &(&1 in @runs_statuses))

    if known,
      do: {:ok, Enum.map(values, &String.to_atom/1)},
      else:
        {:error,
         "--status must be one or comma-separated of: #{@runs_statuses |> Enum.join(", ")}"}
  end

  defp limit_of(flags) do
    case Integer.parse(flags["limit"] || "") do
      {n, ""} when n > 0 -> n
      _ -> 50
    end
  end

  defp validate_positive(nil), do: :ok

  defp validate_positive(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> :ok
      _ -> {:error, "--limit must be a positive integer"}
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
