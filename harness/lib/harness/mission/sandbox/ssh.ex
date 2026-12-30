# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.Sandbox.Ssh do
  @moduledoc """
  The SSH transport to the sandbox runner: the `submit` / `wait` / `cancel` /
  `checks` commands of the runner's account, with the host key pinned in a
  known_hosts file of the transport's own and the source sent as one request
  line plus the raw bundle on standard input.

  Host configuration only — `Application.get_env(:harness, :sandbox_ssh)` with
  `host`, `port`, `user`, `identity_file`, `known_hosts_file`, `live_repo` and,
  for tests, a `runner` function `(args, input_binary) -> {stdout, exit_code}`
  (or `{stdout, exit_code, stderr}`) that replaces the `ssh` call. Nothing here
  reads the environment; runtime.exs does. Optional timing overrides for tests:
  `wait_slack_s`, `retry_pause_ms`, `max_pause_ms`, `max_bad_ms`.

  The rules the runner's review asked for:

    * stdout is the answer and stderr is a note: each command's stderr goes to
      a file of its own and only ever appears in an error message, so one ssh
      warning line cannot spoil a run id or a finished result;
    * a lost connection (ssh exit 255) is not the end: `wait` is asked again on
      the same id after a growing pause (1, 2, 4 ... 15 s), and a `submit` whose
      ssh died goes straight to waiting on the id (the run may exist; the
      runner's `unknown_run` refusal means it never was accepted). A run of
      consecutive 255s is given up after at most two minutes — and less for a
      short deadline — with the last stderr in the message; any real answer
      resets the count. `Permission denied` and `Host key verification failed`
      end it at once: they do not heal;
    * the connection cannot hang forever: `BatchMode=yes` (never prompt),
      `ServerAliveInterval=15` and `ServerAliveCountMax=4`, and `-F /dev/null`
      with `GlobalKnownHostsFile=/dev/null` so the host user's ssh config and
      the system known_hosts cannot change what is pinned; when the transport
      gives up it asks the runner to cancel the run (it holds two runs at a
      time) and says "cancelled" only when the cancel answered :ok;
    * the result map is schema 2 passed through whole — unknown keys are kept,
      never refused. `failures` (untrusted text written by candidate code) and
      `image_source` are simply carried; `Harness.Mission.Sandbox` decides what
      evidence they become.

  A refusal (`exit 2`) is `{:error, {kind, message}}`; `deps_mismatch` is
  turned into a message a person can act on. A result with `state: "error"` is
  still a result: the check did not run (no verdict on the change), never a
  failed test.
  """

  @behaviour Harness.Mission.Sandbox.Transport

  @wait_chunk_s 60
  # The runner's own limit is the deadline plus 45 s, plus up to 60 s to stop,
  # and it writes the result only after the sandbox is destroyed: a run that
  # passes just before its deadline can answer later than 10 s after it.
  @wait_slack_s 120
  @retry_pause_ms 1_000
  @max_retry_pause_ms 15_000
  # Consecutive ssh exit-255s (never a real answer) give up after at most this.
  @max_bad_ms 120_000

  @deps_mismatch_message "this commit's mix.lock differs from the one the runner's " <>
                           "image was built with; use a commit with the same lock, or ask " <>
                           "a person to build a new image"

  @impl true
  def evidence, do: "sandbox"

  @doc "The actionable deps_mismatch message (same lock, or a new image)."
  @spec deps_mismatch_message() :: String.t()
  def deps_mismatch_message, do: @deps_mismatch_message

  @doc "The host's configuration for this transport, or an empty map."
  @spec config() :: map()
  def config, do: Application.get_env(:harness, :sandbox_ssh) || %{}

  @doc "Whether a usable configuration exists (host, identity file, known_hosts file)."
  @spec configured?() :: boolean()
  def configured? do
    c = config()

    is_binary(c[:host]) and c[:host] != "" and is_binary(c[:identity_file]) and
      File.exists?(c[:identity_file]) and is_binary(c[:known_hosts_file]) and
      File.exists?(c[:known_hosts_file])
  end

  @impl true
  def submit(request) do
    with :ok <- check_configured() do
      id = request["request_id"]

      case run(["submit"], submit_input(request)) do
        {out, 0, err} ->
          submitted = String.trim(out)

          if submitted == id do
            await(id, request, nil)
          else
            {:error,
             {:runner_error, "the runner answered #{inspect(submitted)} for #{id}" <> suffix(err)}}
          end

        {out, 2, _err} ->
          refusal(out)

        # ssh itself failed. `Permission denied` / a host key failure will not
        # heal: report it now with ssh's own text. Any other 255 may have died
        # after the runner accepted, so wait on the id with the streak started —
        # a run that never started is the runner's unknown_run refusal.
        {_out, 255, err} ->
          if fatal_ssh_error(err) do
            {:error, {:runner_error, "ssh could not reach the runner: " <> trimmed(err)}}
          else
            await(id, request, start_streak(err))
          end

        {out, code, err} ->
          {:error, {:runner_error, "submit exited #{code}: " <> String.trim(out) <> suffix(err)}}
      end
    end
  end

  @impl true
  def checks do
    if configured?() do
      case run(["checks"], "") do
        {out, 0, _err} ->
          case Jason.decode(out) do
            {:ok, %{"checks" => checks}} when is_map(checks) -> {:ok, checks}
            _ -> :unknown
          end

        # Today's runner refuses the word with bad_request: not known.
        _ ->
          :unknown
      end
    else
      :unknown
    end
  end

  @doc "Cancel a running request. `:ok`, or `{:error, reason}`."
  @spec cancel(String.t()) :: :ok | {:error, term()}
  def cancel(request_id) do
    with :ok <- check_configured() do
      case run(["cancel", request_id], "") do
        {_, 0, _err} ->
          :ok

        {out, code, err} ->
          {:error, {:runner_error, "cancel exited #{code}: " <> String.trim(out) <> suffix(err)}}
      end
    end
  end

  @doc """
  The one-line request, exactly the contract's fields (never the bundle path):
  `request_id`, `commit`, `source_sha256`, `check`, `deadline_s`, ending in a
  newline, followed by the raw bundle bytes.
  """
  @spec submit_input(map()) :: binary()
  def submit_input(request) do
    line =
      request
      |> Map.take(["request_id", "commit", "source_sha256", "check", "deadline_s"])
      |> Jason.encode!()

    line <> "\n" <> File.read!(request["bundle"])
  end

  @doc """
  A refusal body (`{"state": "refused", "error": {"kind", "detail"}}`) as
  `{:error, {kind, message}}`, with the actionable text for the kinds a person
  can fix.
  """
  @spec refusal(String.t()) :: {:error, {String.t(), String.t()}}
  def refusal(out) do
    case Jason.decode(out) do
      {:ok, %{"error" => %{"kind" => kind} = error}} ->
        {:error, {kind, explain(kind, error["detail"])}}

      _ ->
        {:error, {"runner_error", "the runner refused with: " <> String.trim(out)}}
    end
  end

  @doc "A message a person can act on for a runner error kind; the detail otherwise."
  @spec explain(String.t(), String.t() | nil) :: String.t()
  def explain("deps_mismatch", _detail), do: @deps_mismatch_message
  def explain(kind, nil), do: kind
  def explain(kind, detail), do: kind <> ": " <> detail

  # Wait for the result of `id`. `streak` is the run of consecutive ssh 255s so
  # far (nil after any real answer from the runner).
  defp await(id, request, streak) do
    deadline_s = request["deadline_s"] || 900
    bound_ms = (deadline_s + slack_s()) * 1000
    bad_budget_ms = min(max_bad_ms(), (deadline_s + 10) * 1000)

    wait_loop(id, bound_ms, bad_budget_ms, mono_ms(), streak)
  end

  defp wait_loop(id, bound_ms, bad_budget_ms, started, streak) do
    if mono_ms() - started > bound_ms do
      give_up(
        id,
        "the runner did not answer #{id} within the deadline plus #{slack_s()} s",
        streak && streak.last_err
      )
    else
      case run(["wait", id, Integer.to_string(@wait_chunk_s)], "") do
        {out, 0, err} ->
          case Jason.decode(out) do
            {:ok, result} when is_map(result) ->
              {:ok, result}

            _ ->
              {:error,
               {:runner_error, "wait answered non-JSON: " <> String.trim(out) <> suffix(err)}}
          end

        # Still running: a real answer from the runner, so the 255 count resets.
        {_out, 3, _err} ->
          wait_loop(id, bound_ms, bad_budget_ms, started, nil)

        {out, 2, _err} ->
          refusal(out)

        {_out, 255, err} ->
          if fatal_ssh_error(err) do
            give_up(id, "ssh could not reach the runner: " <> trimmed(err), trimmed(err))
          else
            streak = bump_streak(streak, err)

            if mono_ms() - streak.since >= bad_budget_ms do
              give_up(
                id,
                "ssh could not reach the runner (#{streak.count} attempts over " <>
                  "#{div(mono_ms() - streak.since, 1000)} s)",
                streak.last_err
              )
            else
              Process.sleep(streak.pause)
              wait_loop(id, bound_ms, bad_budget_ms, started, streak)
            end
          end

        {out, code, err} ->
          {:error, {:runner_error, "wait exited #{code}: " <> String.trim(out) <> suffix(err)}}
      end
    end
  end

  # Two ssh failures that do not heal on retry: a changed or unknown host key,
  # and credentials the runner refuses. Everything else may be a dropped link.
  defp fatal_ssh_error(err) do
    text = String.downcase(err || "")
    text =~ "host key verification failed" or text =~ "permission denied"
  end

  defp start_streak(err) do
    %{since: mono_ms(), count: 1, pause: pause_ms(), last_err: trimmed(err)}
  end

  defp bump_streak(nil, err), do: start_streak(err)

  defp bump_streak(streak, err) do
    %{
      streak
      | count: streak.count + 1,
        pause: min(streak.pause * 2, max_pause_ms()),
        last_err: if(trimmed(err) == "", do: streak.last_err, else: trimmed(err))
    }
  end

  # Give up on a run: ask the runner to cancel it (the runner holds two runs at
  # a time) and say "cancelled" only when the cancel actually answered :ok. The
  # last ssh stderr is carried into the message.
  defp give_up(id, reason, last_err) do
    cancel_note =
      case cancel(id) do
        :ok -> "; the run was cancelled"
        {:error, _} -> "; the cancel failed too (the runner may still hold the run)"
      end

    note =
      case trimmed(last_err) do
        "" -> ""
        err -> " (last ssh error: " <> err <> ")"
      end

    {:error, {:runner_error, reason <> note <> cancel_note}}
  end

  defp mono_ms, do: System.monotonic_time(:millisecond)
  defp trimmed(nil), do: ""
  defp trimmed(text), do: String.trim(text)
  defp slack_s, do: config()[:wait_slack_s] || @wait_slack_s
  defp pause_ms, do: config()[:retry_pause_ms] || @retry_pause_ms
  defp max_pause_ms, do: config()[:max_pause_ms] || @max_retry_pause_ms
  defp max_bad_ms, do: config()[:max_bad_ms] || @max_bad_ms

  defp suffix(err) do
    case String.trim(err) do
      "" -> ""
      note -> " (stderr: " <> note <> ")"
    end
  end

  defp check_configured do
    if configured?() do
      :ok
    else
      {:error,
       {:runner_error,
        "the sandbox SSH transport is not configured (host, identity file and " <>
          "known_hosts file from the host's config)"}}
    end
  end

  # {stdout, exit_code, stderr}. stderr is kept apart from the answer and only
  # ever appears in an error message.
  defp run(command_args, input) do
    case config()[:runner] do
      fun when is_function(fun, 2) ->
        case fun.(command_args, input) do
          {out, code} -> {out, code, ""}
          {out, code, err} -> {out, code, err}
        end

      _ ->
        run_ssh(command_args, input)
    end
  end

  defp run_ssh(command_args, input) do
    tag = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    dir = System.tmp_dir!()
    stderr_file = Path.join(dir, "sandbox-stderr-" <> tag)

    stdin_file =
      if input == "" do
        nil
      else
        path = Path.join(dir, "sandbox-stdin-" <> tag)
        File.write!(path, input)
        path
      end

    ssh = "ssh " <> Enum.map_join(ssh_args(config()) ++ command_args, " ", &shq/1)

    full =
      if stdin_file do
        "cat " <> shq(stdin_file) <> " | " <> ssh <> " 2>" <> shq(stderr_file)
      else
        ssh <> " 2>" <> shq(stderr_file)
      end

    try do
      {out, code} = System.cmd("/bin/sh", ["-c", full])

      err =
        case File.read(stderr_file) do
          {:ok, e} -> e
          _ -> ""
        end

      {out, code, err}
    after
      if stdin_file, do: File.rm(stdin_file)
      File.rm(stderr_file)
    end
  end

  # BatchMode: never prompt (a prompt would hang a done-condition).
  # ServerAlive*: a silently dropped link is noticed in about a minute.
  # -F /dev/null and GlobalKnownHostsFile=/dev/null: the host user's ssh config
  # and the system's known hosts cannot change what is pinned.
  defp ssh_args(c) do
    [
      "-F",
      "/dev/null",
      "-T",
      "-i",
      c[:identity_file],
      "-o",
      "BatchMode=yes",
      "-o",
      "ServerAliveInterval=15",
      "-o",
      "ServerAliveCountMax=4",
      "-o",
      "GlobalKnownHostsFile=/dev/null",
      "-o",
      "IdentitiesOnly=yes",
      "-o",
      "StrictHostKeyChecking=yes",
      "-o",
      "UserKnownHostsFile=#{c[:known_hosts_file]}",
      "-o",
      "ConnectTimeout=15",
      "-p",
      to_string(c[:port] || 22),
      "#{c[:user] || "sbx-gate"}@#{c[:host]}"
    ]
  end

  defp shq(part), do: "'" <> String.replace(part, "'", "'\\''") <> "'"
end
