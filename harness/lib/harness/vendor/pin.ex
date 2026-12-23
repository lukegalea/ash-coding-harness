# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Vendor.Pin do
  @moduledoc """
  `pin.move`: move one vendored pin to a new upstream commit, the hand sequence as a verb —
  verify the upstream commit is merged, edit the pin record (`vendor/PINS.md`: the table row and
  the log entry), move the vendored clone, run the harness gate on the new pin, open the pull
  request. The rule it implements is `vendor/PINS.md`, "Moving a pin": a pin moves only to a
  merged upstream commit, in its own PR that names the upstream issue it closes, with the harness
  gate green on the new pin. The design note is
  `docs/design/2026-12-23-work-repo-governance.md`, "Integration, environment and pins"; the
  issue is #173.

  `move/3` without `:execute` plans and checks, and returns the plan — the part that is
  hermetically testable. With `execute: true` it runs the whole sequence: the clone moves, the
  gate runs (`mix deps.get`, `mix ash.codegen --check`, `mix ash_agent.domain_map --check`,
  `mix test`), the branch `pin/<repo>-<short sha>` is pushed and the PR opened. A gate step that
  fails stops the move with the step's name and output tail, and leaves the tree as the failed
  step left it — the same honesty as a hand move.
  """

  @repos ~w(ash_agent ash_agent_tools ash_judgments ash_acceptance ash_asker)
  @pins_file "vendor/PINS.md"

  @typedoc "The outcome of `move/3`."
  @type outcome ::
          {:ok, %{plan: [map()], repo: String.t(), from: String.t(), to: String.t()}}
          | {:error, String.t()}

  @doc """
  Plan (default) or execute the move of `repo`'s pin to `sha`. `opts`:

    * `:issue` — the upstream issue or pull request the move closes; required on execute, named
      in the log entry and the PR body.
    * `:note` — one sentence on what the upstream change carries; required on execute, goes in
      the log entry after the issue.
    * `:execute` — run the sequence, not only plan it.
    * `:upstream_url` — where to fetch; default the clone's own origin, and in tests a path.
    * `:default_branch` — the upstream branch the commit must be merged to; default resolved
      from the clone's `origin/HEAD`.
    * `:root` — the harness repository's root; default found from the working directory.
  """
  @spec move(String.t(), String.t(), keyword()) :: outcome()
  def move(repo, sha, opts \\ []) do
    with :ok <- known_repo(repo),
         root = root(opts),
         {:ok, old} <- pin_of(root, repo),
         :ok <- unchanged?(old, sha),
         {:ok, sha} <- full_sha(root, repo, sha),
         :ok <- merged?(root, repo, sha, opts),
         {:ok, row, old_row} <- row_for(root, repo, sha),
         {:ok, entry} <- log_entry(root, repo, old, sha, opts) do
      plan = [%{file: @pins_file, change: "table row"}, %{file: @pins_file, change: "log entry"}]

      if opts[:execute] do
        execute(root, repo, old, sha, row, old_row, entry, opts)
      else
        {:ok, %{plan: plan, repo: repo, from: old, to: sha, row: row, entry: entry}}
      end
    end
  end

  # --- the checks -----------------------------------------------------------------------------

  defp known_repo(repo) when repo in @repos, do: :ok

  defp known_repo(repo),
    do: {:error, "no vendored repo #{inspect(repo)}; known: " <> Enum.join(@repos, ", ")}

  defp unchanged?(old, sha) when old == sha,
    do: {:error, "the pin is already at " <> sha}

  defp unchanged?(_old, _sha), do: :ok

  defp full_sha(root, repo, sha) do
    case git(clone_path(root, repo), ["rev-parse", "--verify", sha <> "^{commit}"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, "no commit #{sha} in vendor/#{repo}: #{reason}"}
    end
  end

  # A pin never moves to a commit the upstream default branch does not carry: fetch the branch,
  # then `merge-base --is-ancestor`.
  defp merged?(root, repo, sha, opts) do
    clone = clone_path(root, repo)
    url = opts[:upstream_url] || upstream_of(clone)
    branch = opts[:default_branch] || default_branch(clone, url)

    with {:ok, _} <- git(clone, ["fetch", "--quiet", url, branch]),
         :ok <- ancestor(clone, sha, branch) do
      :ok
    else
      {:error, reason} -> {:error, "#{sha} is not merged on #{branch} of #{repo}: #{reason}"}
    end
  end

  defp ancestor(clone, sha, branch) do
    case git(clone, ["merge-base", "--is-ancestor", sha, "FETCH_HEAD"]) do
      {:ok, _} -> :ok
      {:error, _out} -> {:error, "the commit is not on " <> branch}
    end
  end

  defp upstream_of(clone) do
    case git(clone, ["remote", "get-url", "origin"]) do
      {:ok, out} -> String.trim(out)
      {:error, reason} -> raise "vendor clone has no origin: #{reason}"
    end
  end

  defp default_branch(clone, url) do
    case git(clone, ["ls-remote", "--symref", url, "HEAD"]) do
      {:ok, out} ->
        case Regex.run(~r{ref: refs/heads/(\S+)}, out) do
          [_, branch] -> branch
          _ -> raise "cannot read the default branch of #{url}"
        end

      {:error, reason} ->
        raise "cannot read the default branch of #{url}: #{reason}"
    end
  end

  # --- the record -----------------------------------------------------------------------------

  defp pin_of(root, repo) do
    case Regex.run(row_regex(repo), pins_text(root)) do
      [_, sha | _] -> {:ok, String.trim(sha)}
      _ -> {:error, "no pin row for #{repo} in #{@pins_file}"}
    end
  end

  # Compiled, not a sigil: the pattern mixes pipes, backticks, a capture group and a brace
  # quantifier after interpolation, which this tokenizer mangles inside a sigil.
  defp row_regex(repo) when is_binary(repo) do
    Regex.compile!("^\\| `" <> repo <> "` \\| `([0-9a-f]{40})` \\|", "m")
  end

  defp row_regex_any(repo) when is_binary(repo) do
    Regex.compile!("^\\| `" <> repo <> "` \\| `[^`]+` \\|", "m")
  end

  # The plan's row: the matched table line with its sha column (the fourth backtick field)
  # rewritten; note and url columns stay as they are. The line is matched whole — a prefix
  # match would drop the columns after the sha.
  defp row_for(root, repo, sha) do
    case Regex.run(row_regex_line(repo), pins_text(root)) do
      [old_row, tail] ->
        {:ok, "| `" <> repo <> "` | `" <> sha <> "` " <> tail, old_row}

      _ ->
        {:error, "no pin row for #{repo} in #{@pins_file}"}
    end
  end

  defp row_regex_line(repo) when is_binary(repo) do
    Regex.compile!("^\\| `" <> repo <> "` \\| `[^`]+` (.*)$", "m")
  end

  defp replace_row(text, new_row, old_row),
    do: String.replace(text, old_row, new_row, global: false)

  defp log_entry(_root, repo, old, sha, opts) do
    with :ok <- require_execute_opt(opts, :issue),
         :ok <- require_execute_opt(opts, :note) do
      old_short = String.slice(old, 0, 7)
      date = Date.utc_today() |> Date.to_iso8601()

      {:ok,
       "#{date}: `#{repo}` moved `#{old_short}` → `#{sha}` — #{opts[:note]} " <>
         "Closes #{opts[:issue]}. Upstream: #{repo}, CI green on the pin."}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp require_execute_opt(opts, key) do
    if opts[:execute] && blank?(opts[key]),
      do: {:error, "execute needs :#{key}"},
      else: :ok
  end

  defp blank?(nil), do: true
  defp blank?(v) when is_binary(v), do: String.trim(v) == ""
  defp blank?(_), do: false

  # --- execution ------------------------------------------------------------------------------

  defp execute(root, repo, old, sha, row, old_row, entry, opts) do
    pins = Path.join(root, @pins_file)
    old_text = File.read!(pins)

    File.write!(pins, old_text |> replace_row(row, old_row) |> append_entry(entry))

    with :ok <- clone_to(root, repo, sha),
         :ok <- run_gate(root) do
      branch = "pin/#{repo}-#{String.slice(sha, 0, 7)}"
      {:ok, pr} = open_pr(root, repo, old, sha, branch, entry, opts)

      {:ok, %{repo: repo, from: old, to: sha, branch: branch, pr: pr}}
    else
      {:error, reason} ->
        # The record is restored: a move that does not complete leaves the pin where it was.
        File.write!(pins, old_text)
        {:error, reason}
    end
  end

  defp append_entry(text, entry) do
    if String.ends_with?(text, "\n"),
      do: text <> "\n" <> entry <> "\n",
      else: text <> "\n\n" <> entry <> "\n"
  end

  defp clone_to(root, repo, sha) do
    case git(clone_path(root, repo), ["checkout", "--quiet", sha]) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, "cannot move vendor/#{repo} to #{sha}: #{reason}"}
    end
  end

  # The gate, in the order the Moving-a-pin rule names it: dependencies, codegen, the domain
  # map, the tests. Format is checked, not rewritten: a move touches only the record.
  defp run_gate(root) do
    steps = [
      {"mix deps.get", ["deps.get"]},
      {"mix ash.codegen --check", ["ash.codegen", "--check"]},
      {"mix ash_agent.domain_map --check", ["ash_agent.domain_map", "--check"]},
      {"mix test", ["test"]}
    ]

    Enum.reduce_while(steps, :ok, fn {name, args}, :ok ->
      dir = Path.join(root, "harness")

      case System.cmd("mix", args, cd: dir, stderr_to_stdout: true) do
        {_, 0} -> {:cont, :ok}
        {out, _} -> {:halt, {:error, "gate step failed — #{name}:\n" <> tail(out)}}
      end
    end)
  end

  @tail_bytes 1_500

  defp tail(out) do
    size = byte_size(out)

    if size <= @tail_bytes,
      do: out,
      else: "…" <> binary_part(out, size - @tail_bytes, @tail_bytes)
  end

  defp open_pr(root, repo, old, sha, branch, entry, opts) do
    title = "Vendor pin: #{repo} #{String.slice(sha, 0, 7)}"
    short_old = String.slice(old, 0, 7)

    body =
      "Moves the `#{repo}` pin #{short_old} → #{String.slice(sha, 0, 7)}. #{entry}\n\n" <>
        "Per `vendor/PINS.md`, \"Moving a pin\": the upstream commit is merged, the harness " <>
        "gate ran green on the new pin, and this PR names #{opts[:issue]}."

    with {:ok, _} <- git(root, ["push", "--quiet", "-u", "origin", branch]),
         {out, 0} <-
           System.cmd("/usr/bin/gh", [
             "pr",
             "create",
             "--head",
             branch,
             "--title",
             title,
             "--body",
             body
           ]) do
      {:ok, String.trim(out)}
    else
      {:error, reason} -> {:error, "cannot push the pin branch: #{reason}"}
      {out, _} -> {:error, "gh pr create failed: " <> tail(out)}
    end
  end

  # --- paths and git --------------------------------------------------------------------------

  defp root(opts) do
    case opts[:root] do
      root when is_binary(root) ->
        root

      _ ->
        case git(".", ["rev-parse", "--show-toplevel"]) do
          {:ok, out} -> String.trim(out)
          {:error, _} -> File.cwd!()
        end
    end
  end

  defp clone_path(root, repo), do: Path.join([root, "vendor", repo])
  defp pins_text(root), do: File.read!(Path.join(root, @pins_file))

  defp git(dir, args) do
    case System.cmd("git", ["-C", dir | args], stderr_to_stdout: true) do
      {out, 0} -> {:ok, out}
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end
end
