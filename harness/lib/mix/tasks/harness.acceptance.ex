# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Mix.Tasks.Harness.Acceptance do
  @shortdoc "The owner's acceptance-signing commands (run from the harness checkout)"

  @moduledoc """
  The owner's side of the signed-acceptance boundary. The private key lives on
  the owner's machine, never on the harness host; these commands print the exact
  text to sign and carry the pasted signature into the harness.

  Print the canonical text for a run (sign this on the owner's machine):

      mix harness.acceptance text RUN_ID [--branch main] [--base COMMIT]

      ssh-keygen -Y sign -n harness-landing -f ~/.signing/acceptance \
        acceptance-RUN_ID.txt

  Standard output is exactly the bytes to sign (no trailing comment); the
  digest/branch/base note goes to standard error.

  Take the signature:

      mix harness.acceptance accept RUN_ID --digest DIGEST --signature-file FILE \
        [--branch main]

  The configured signing fingerprint is printable at any time:

      mix harness.acceptance fingerprint
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.start", [])

    case args do
      ["text", run_id | rest] ->
        text(run_id, parse(rest, branch: :string, base: :string))

      ["accept", run_id | rest] ->
        accept(
          run_id,
          parse(rest, digest: :string, signature_file: :string, branch: :string)
        )

      ["fingerprint"] ->
        fingerprint()

      _ ->
        Mix.raise("usage: mix harness.acceptance text|accept RUN_ID [...] | fingerprint")
    end
  end

  # Strict options only: an unknown switch is refused, never silently ignored.
  defp parse(rest, switches) do
    {opts, positional, invalid} = OptionParser.parse(rest, strict: switches)

    cond do
      invalid != [] ->
        Mix.raise("unknown or malformed options: " <> inspect(invalid))

      positional != [] ->
        Mix.raise("unexpected arguments: " <> inspect(positional))

      true ->
        opts
    end
  end

  defp text(run_id, opts) do
    with {:ok, run} <- Harness.Drive.fetch(run_id),
         {:ok, workspace} <- workspace_of(run),
         {:ok, %{digest: digest} = diff} <- Harness.Drive.diff(run.id),
         :ok <- Harness.Drive.acceptance_gate(run, diff) do
      branch = Keyword.get(opts, :branch, "main")
      base = Keyword.get(opts, :base) || workspace.base

      text =
        Harness.Drive.AcceptanceSignature.text(
          Harness.Drive.AcceptanceSignature.repo_identity(workspace),
          run.id,
          digest,
          branch,
          base
        )

      # Exactly the signed bytes on stdout; the note goes to stderr.
      IO.write(text)
      IO.puts(:stderr, "# digest: #{digest}  branch: #{branch}  base: #{base}")

      starting = Harness.Drive.StartingCheck.view(run)
      IO.puts(:stderr, "# starting check: #{starting.message}")

      case starting.override do
        %{kind: kind, reason: reason} ->
          IO.puts(:stderr, "# override declared: #{kind}: #{reason}")

        _ ->
          :ok
      end
    else
      {:error, reason} -> Mix.raise(inspect(reason))
    end
  end

  defp accept(run_id, opts) do
    with {:ok, digest} <- fetch_opt(opts, :digest, "--digest"),
         {:ok, file} <- fetch_opt(opts, :signature_file, "--signature-file"),
         {:ok, signature} <- read_file(file) do
      case Harness.Drive.decide(run_id, :accept,
             digest: digest,
             signature: signature,
             target_branch: Keyword.get(opts, :branch, "main"),
             actor: Harness.Execution.Identity.owner_actor()
           ) do
        {:ok, decided} ->
          Mix.shell().info("accepted: #{inspect(decided)}")

        {:error, reason} ->
          Mix.raise("accept refused: " <> inspect(reason))
      end
    else
      {:error, reason} -> Mix.raise(reason)
    end
  end

  defp fingerprint do
    case Harness.Drive.AcceptanceSignature.configured_fingerprint() do
      {:ok, fp} -> Mix.shell().info(fp)
      {:error, reason} -> Mix.raise(inspect(reason))
    end
  end

  defp fetch_opt(opts, key, flag) do
    case Keyword.get(opts, key) do
      nil -> {:error, flag <> " is required"}
      value -> {:ok, value}
    end
  end

  defp read_file(path) do
    case File.read(String.trim(path)) do
      {:ok, content} -> {:ok, String.trim(content)}
      _ -> {:error, "cannot read " <> path}
    end
  end

  defp workspace_of(run) do
    case Ash.get(
           Harness.Mission.Workspace,
           run.subject_id,
           actor: Harness.Execution.Identity.owner_actor()
         ) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, reason} -> {:error, reason}
    end
  end
end
