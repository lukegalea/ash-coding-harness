defmodule Harness.Drive.CLI do
  @moduledoc """
  The command line over `Harness.Drive`: `run/2` takes the words after `harness` and returns
  `{exit_code, json}`. `bin/harness` calls it on the running node (an Erlang call, no network
  service); a front end can call it too.

      harness submit <task.md> (--repo <path> [--base <commit>] [--data <dir>] | --workspace <id>) [--agent <key>]
      harness status <run>
      harness requests
      harness runs [--status <s>[,<s>..]] [--limit <n>] [--before <iso8601>]
      harness backlog [--state <s>[,<s>..]] [--limit <n>]
      harness work show <item>
      harness work claim <item> [--run <run>]
      harness work update <item> [--state <s>] [--owner <o>] [--title <t>] [--description <d>]
      harness work link <item> --system <s> --project <p> --id <x> [--key <k>] [--url <u>]
      harness work import github <owner/repo> [--apply]
      harness work import plane [--apply]
      harness train <owner/repo>
      harness events <run> [--since <cursor>]
      harness diff <run>
      harness verdict <run>
      harness accept <run> --digest <digest> [--note <text>]
      harness reject <run> --reason <text>
      harness repair <run> --note <text>
      harness cancel <run>
      harness close <run> --reason <text>

  Every answer is one JSON object. Success exits 0 and carries the verb's data; a refusal or an
  error exits 1 with `{"error": ...}`; a command line that is not one of these exits 2 with the usage.
  `submit` takes the task's text from the caller (`opts.task_text`), which reads the file where the
  caller is, so the runtime need not see the caller's disk. `--repo` and `--data` are paths on the
  runtime's disk; give them absolute.
  """

  require Ash.Query

  alias Harness.Drive

  @usage """
  usage: harness <verb> ...
    submit <task.md> (--repo <path> [--base <commit>] [--data <dir>] | --workspace <id>) [--agent <key>]
    status <run>
    requests
    runs [--status <s>[,<s>..]] [--limit <n>] [--before <iso8601>]
    backlog [--state <s>[,<s>..]] [--limit <n>]
    work show <item>
    work claim <item> [--run <run>]
    work update <item> [--state <s>] [--owner <o>] [--title <t>] [--description <d>]
    work link <item> --system <s> --project <p> --id <x> [--key <k>] [--url <u>]
    work import github <owner/repo> [--apply]
    work import plane [--apply]
    train <owner/repo>
    routines
    routine add <title> --template <t> [--params <json>] [--cadence-seconds <n>] [--max-per-day <n>] [--max-failures <n>]
    routine edit <title> [--template <t>] [--params <json>] [--cadence-seconds <n>] [--max-per-day <n>] [--max-failures <n>]
    routine approve <title>
    routine hold <title> [--reason <text>]
    routine stop <title> [--reason <text>]
    routine cycles <title>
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
    case {Map.get(opts, :task_text), flags(rest, ~w(workspace repo base data agent))} do
      {nil, _} -> {:error, "submit needs the task file's text from the caller"}
      {text, {:ok, flags}} -> submit(text, flags)
      {_, :error} -> :usage
      {_, {:error, {:unknown, name}}} -> {:error, "unknown flag --#{name} for submit"}
    end
  end

  defp dispatch(["status", run], _opts) do
    with {:ok, status} <- Drive.status(run), do: {:ok, sanitize(status)}
  end

  defp dispatch(["requests"], _opts) do
    with {:ok, requests} <- Drive.open_requests(), do: {:ok, sanitize(requests)}
  end

  defp dispatch(["runs" | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(status limit before), "runs"),
         {:ok, status} <- runs_status(flags["status"]),
         :ok <- validate_positive(flags["limit"]) do
      with {:ok, rows} <-
             Drive.list_runs(
               status: status,
               limit: limit_of(flags),
               before: flags["before"]
             ) do
        {:ok, sanitize(rows)}
      end
    end
  end

  defp dispatch(["backlog" | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(state limit), "backlog"),
         {:ok, states} <- work_states(flags["state"]),
         :ok <- validate_positive(flags["limit"]) do
      {:ok, Harness.Work.backlog_next(states: states, limit: limit_of(flags))}
    end
  end

  defp dispatch(["work", "show", id], _opts), do: Harness.Work.show(id)

  defp dispatch(["work", "claim", id | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(run), "work claim"),
         do: Harness.Work.claim(id, flags["run"])
  end

  defp dispatch(["work", "update", id | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(state owner title description), "work update"),
         {:ok, attributes} <- work_attributes(flags),
         do: Harness.Work.update(id, attributes)
  end

  defp dispatch(["work", "link", id | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(system project id key url), "work link"),
         :ok <- need(flags, ~w(system project id), "work link") do
      Harness.Work.link(id, flags["system"], flags["project"], flags["id"],
        external_key: flags["key"],
        url: flags["url"]
      )
    end
  end

  defp dispatch(["work", "import", "github", repo | rest], _opts) do
    case import_flags(rest) do
      {:ok, apply?} -> Harness.Work.Import.github(repo, apply: apply?)
      :error -> :usage
    end
  end

  defp dispatch(["work", "import", "plane" | rest], _opts) do
    case import_flags(rest) do
      {:ok, apply?} -> Harness.Work.Import.Plane.plane(apply: apply?)
      :error -> :usage
    end
  end

  defp dispatch(["train", repo], _opts), do: Harness.Work.Train.plan(repo)

  defp dispatch(["routines"], _opts) do
    rows = Harness.Mission.Routine |> Ash.read!(authorize?: false)

    {:ok,
     Enum.map(rows, fn r ->
       %{
         title: r.title,
         template: r.template_title,
         status: r.status,
         version: r.version,
         cadence_seconds: r.cadence_seconds,
         max_per_day: r.max_cycles_per_day,
         max_failures: r.max_consecutive_failures,
         last_cycle_at: r.last_cycle_at,
         stopped_reason: r.stopped_reason
       }
     end)}
  end

  defp dispatch(["routine", "add", title | rest], _opts) do
    with {:ok, flags} <-
           flags_or_usage(
             rest,
             ~w(template params cadence-seconds max-per-day max-failures),
             "routine add"
           ),
         {:ok, template} <- require_flag(flags, "template") do
      params = maybe_params(flags["params"])

      Harness.Mission.Routine.declare(%{
        title: title,
        template_title: template,
        selector_params: params,
        cadence_seconds: int_flag(flags["cadence-seconds"], 86_400),
        max_cycles_per_day: int_flag(flags["max-per-day"], 4),
        max_consecutive_failures: int_flag(flags["max-failures"], 2)
      })
      |> case do
        {:ok, r} -> {:ok, %{title: r.title, status: r.status, version: r.version}}
        other -> other
      end
    end
  end

  defp dispatch(["routine", "edit", title | rest], _opts) do
    with {:ok, r} <- fetch_routine(title),
         {:ok, flags} <-
           flags_or_usage(
             rest,
             ~w(template params cadence-seconds max-per-day max-failures),
             "routine edit"
           ) do
      attrs =
        [
          {:template_title, flags["template"]},
          {:cadence_seconds, int_flag(flags["cadence-seconds"], nil)},
          {:max_cycles_per_day, int_flag(flags["max-per-day"], nil)},
          {:max_consecutive_failures, int_flag(flags["max-failures"], nil)}
        ]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()
        |> then(
          &if flags["params"],
            do: Map.put(&1, :selector_params, maybe_params(flags["params"])),
            else: &1
        )

      Harness.Mission.Routine.edit(r, attrs)
      |> case do
        {:ok, r} -> {:ok, %{title: r.title, status: r.status, version: r.version}}
        other -> other
      end
    end
  end

  defp dispatch(["routine", "approve", title], _opts) do
    with {:ok, r} <- fetch_routine(title) do
      Harness.Mission.Routine.approve(r)
      |> case do
        {:ok, r} -> {:ok, %{title: r.title, status: r.status, version: r.version}}
        other -> other
      end
    end
  end

  defp dispatch(["routine", "hold", title | rest], _opts) do
    with {:ok, r} <- fetch_routine(title),
         {:ok, flags} <- flags_or_usage(rest, ~w(reason), "routine hold") do
      Harness.Mission.Routine.hold(r, %{stopped_reason: flags["reason"]})
      |> case do
        {:ok, r} -> {:ok, %{title: r.title, status: r.status, reason: r.stopped_reason}}
        other -> other
      end
    end
  end

  defp dispatch(["routine", "stop", title | rest], _opts) do
    with {:ok, r} <- fetch_routine(title),
         {:ok, flags} <- flags_or_usage(rest, ~w(reason), "routine stop") do
      Harness.Mission.Routine.stop(r, %{stopped_reason: flags["reason"]})
      |> case do
        {:ok, r} -> {:ok, %{title: r.title, status: r.status, reason: r.stopped_reason}}
        other -> other
      end
    end
  end

  defp dispatch(["routine", "cycles", title], _opts) do
    with {:ok, r} <- fetch_routine(title) do
      rows =
        Harness.Mission.Cycle
        |> Ash.Query.filter(routine_id == ^r.id)
        |> Ash.read!(authorize?: false)
        |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})

      {:ok,
       Enum.map(rows, fn c ->
         %{
           cycle_id: c.id,
           mission_id: c.mission_id,
           version: c.version,
           outcome: c.outcome,
           started: c.inserted_at,
           note: c.note
         }
       end)}
    end
  end

  defp dispatch(["events", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(since), "events"),
         {:ok, since} <- since(flags["since"]) do
      Drive.events(run, since)
    end
  end

  defp dispatch(["diff", run], _opts), do: Drive.diff(run)
  defp dispatch(["verdict", run], _opts), do: Drive.verdict(run)
  defp dispatch(["cancel", run], _opts), do: Drive.cancel(run)

  defp dispatch(["close", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(reason), "close"),
         do: Drive.close(run, reason: flags["reason"])
  end

  defp dispatch(["release", run], _opts), do: Drive.release(run)

  defp dispatch(["accept", run | rest], opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(digest note), "accept") do
      Drive.decide(run, :accept,
        digest: flags["digest"],
        note: flags["note"],
        actor: Map.get(opts, :actor, Harness.Execution.Identity.owner_actor())
      )
    end
  end

  defp dispatch(["reject", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(reason), "reject"),
         do: Drive.decide(run, :reject, reason: flags["reason"])
  end

  defp dispatch(["repair", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(note), "repair"),
         do: Drive.decide(run, :repair, note: flags["note"])
  end

  defp dispatch(["resume", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(note), "resume"),
         do: Drive.resume(run, note: flags["note"])
  end

  defp dispatch(["continue", run | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(note), "continue"),
         do: Drive.continue(run, note: flags["note"])
  end

  defp dispatch(["land", run | rest], opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(task-file), "land"),
         {:ok, text} <- task_text(flags["task-file"], opts) do
      Drive.land(run, task: text)
    end
  end

  # pin-move moves one vendored pin to a merged upstream commit: the record edit, the clone
  # move, the gate and the pull request (execute). Without --execute it plans and checks only.
  defp dispatch(["pin-move", repo, sha | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(issue note execute root), "pin-move") do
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
    with {:ok, flags} <- flags_or_usage(rest, ~w(card workspace lane), "peers add"),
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
    with {:ok, flags} <- flags_or_usage(rest, ~w(name lane secret), "peers hello") do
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
    with {:ok, flags} <- flags_or_usage(rest, ~w(subject body thread), "send"),
         {:ok, subject} <- require_flag(flags, "subject"),
         {:ok, body} <- require_flag(flags, "body") do
      Harness.Mesh.send(peer, subject, body, thread_id: flags["thread"])
    end
  end

  defp dispatch(["inbox" | rest], _opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(all), "inbox") do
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
    with {:ok, flags} <-
           flags_or_usage(
             rest,
             ~w(goal-file test scope tool-calls prompt-tokens output-tokens deadline),
             "template add"
           ),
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
    with {:ok, flags} <- flags_or_usage(rest, ~w(params), "template render"),
         {:ok, text} <-
           Harness.Mission.Templates.render(title, params_map(flags, opts)) do
      {:ok, %{task_text: text}}
    end
  end

  defp dispatch(["mission-from", title | rest], opts) do
    with {:ok, flags} <- flags_or_usage(rest, ~w(params), "mission-from"),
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

  # `--name value` pairs only. A word that is not one is a usage error; a name the verb does
  # not use is an error naming the flag, never silently dropped.
  defp flags(words, allowed) do
    words
    |> Enum.chunk_every(2)
    |> Enum.reduce_while({:ok, %{}}, fn
      ["--" <> name, value], {:ok, acc} ->
        if name in allowed do
          {:cont, {:ok, Map.put(acc, name, value)}}
        else
          {:halt, {:error, {:unknown, name}}}
        end

      _other, _acc ->
        {:halt, :error}
    end)
  end

  defp flags_or_usage(words, allowed, verb) do
    case flags(words, allowed) do
      {:ok, flags} -> {:ok, flags}
      :error -> :usage
      {:error, {:unknown, name}} -> {:error, "unknown flag --#{name} for #{verb}"}
    end
  end

  defp import_flags([]), do: {:ok, false}
  defp import_flags(["--apply"]), do: {:ok, true}

  defp import_flags(["--apply", value]) when value in ["true", "false"],
    do: {:ok, value == "true"}

  defp import_flags(["--apply=" <> value]) when value in ["true", "false"],
    do: {:ok, value == "true"}

  defp import_flags(_), do: :error

  defp since(nil), do: {:ok, 0}

  defp since(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, "--since must be a non-negative integer"}
    end
  end

  @runs_statuses ~w(queued running waiting completed failed)

  defp fetch_routine(title) do
    Harness.Mission.Routine
    |> Ash.Query.filter(title == ^title)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [r]} -> {:ok, r}
      {:ok, []} -> {:error, "no such routine: #{title}"}
      {:ok, _} -> {:error, "duplicate routine: #{title}"}
      {:error, e} -> {:error, reason(e)}
    end
  end

  defp maybe_params(nil), do: %{}

  defp maybe_params(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, m} when is_map(m) -> m
      _ -> raise ArgumentError, "--params must be a JSON object"
    end
  end

  defp int_flag(nil, default) when is_integer(default), do: default

  defp int_flag(nil, _default), do: nil

  defp int_flag(value, _default) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> raise ArgumentError, "expected an integer, got: #{value}"
    end
  end

  defp need(flags, names, verb) do
    missing = Enum.reject(names, &(flags[&1] not in [nil, ""]))

    if missing == [],
      do: :ok,
      else: {:error, "#{verb} needs --#{Enum.join(missing, ", --")}"}
  end

  @work_state_names Enum.map(Harness.Work.States.all(), &Atom.to_string/1)

  defp work_states(nil), do: {:ok, [:open]}

  defp work_states(value) when is_binary(value) do
    names = String.split(value, ",", trim: true)

    if Enum.all?(names, &(&1 in @work_state_names)),
      do: {:ok, Enum.map(names, &String.to_existing_atom/1)},
      else: {:error, "--state must name canonical states: #{Enum.join(@work_state_names, ", ")}"}
  end

  @work_attributes ~w(state owner title description)

  defp work_attributes(flags) do
    attributes =
      flags
      |> Map.take(@work_attributes)
      |> Map.new(fn {k, v} -> {k, to_string(v)} end)

    if attributes == %{},
      do: {:error, "nothing to update: give --state, --owner, --title or --description"},
      else: {:ok, attributes}
  end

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

  # Model-written text (stop details, capability/scope requests) is untrusted: strip
  # control characters wherever the CLI shows it. Only the verbs that show such text
  # pass through sanitize/1; diff patches keep their newlines.
  defp sanitize(data) when is_binary(data) do
    cleaned =
      data
      |> String.replace_invalid()
      |> String.replace(~r/[\x00-\x08\x0B-\x1F\x7F-\x9F]/u, "")

    Enum.reduce(0x202A..0x2069, cleaned, fn codepoint, acc ->
      if codepoint in 0x202A..0x202E or codepoint in 0x2066..0x2069 do
        String.replace(acc, <<codepoint::utf8>>, "")
      else
        acc
      end
    end)
  end

  defp sanitize(%DateTime{} = data), do: data
  defp sanitize(%{__struct__: _} = data), do: data
  defp sanitize(data) when is_map(data), do: Map.new(data, fn {k, v} -> {k, sanitize(v)} end)
  defp sanitize(data) when is_list(data), do: Enum.map(data, &sanitize/1)
  defp sanitize(data), do: data

  # A patch can hold bytes that are not text; JSON cannot.
  defp scrub(data) when is_binary(data), do: String.replace_invalid(data)
  defp scrub(%DateTime{} = data), do: data
  defp scrub(%{__struct__: _} = data), do: data
  defp scrub(data) when is_map(data), do: Map.new(data, fn {k, v} -> {k, scrub(v)} end)
  defp scrub(data) when is_list(data), do: Enum.map(data, &scrub/1)
  defp scrub(data), do: data
end
