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

  Take the signature (the paste, or the .sig file's contents):

      mix harness.acceptance accept RUN_ID --digest DIGEST --signature-file FILE \
        [--branch main]

  `accept` verifies the signature over the same canonical text and records it
  with the acceptance; an unsigned accept of a non-default-branch landing stays
  available through `Drive.decide/3` directly. The configured signing
  fingerprint is printable at any time:

      mix harness.acceptance fingerprint
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.start", [])

    case args do
      ["text", run_id | rest] -> text(run_id, rest)
      ["accept", run_id | rest] -> accept(run_id, rest)
      ["fingerprint"] -> fingerprint()
      _ -> Mix.raise("usage: mix harness.acceptance text|accept RUN_ID [...] | fingerprint")
    end
  end

  defp text(run_id, opts) do
    with {:ok, run} <- Harness.Drive.fetch(run_id),
         {:ok, workspace} <- workspace_of(run),
         {:ok, run} <- re_fetch(run) do
      branch = branch_of(opts)
      base = Keyword.get(opts, :base) || workspace.base
      {:ok, %{digest: digest}} = Harness.Drive.diff(run.id)

      text =
        Harness.Drive.AcceptanceSignature.text(
          Harness.Drive.AcceptanceSignature.repo_identity(workspace),
          run.id,
          digest,
          branch,
          base
        )

      IO.puts(text)
      IO.puts("# digest: #{digest}  branch: #{branch}  base: #{base}")
    else
      {:error, reason} -> Mix.raise(inspect(reason))
    end
  end

  defp accept(run_id, opts) do
    with {:ok, file} <- fetch_opt(opts, "--signature-file"),
         {:ok, signature} <- read_file(file),
         digest <- Keyword.get(opts, :digest) || Mix.raise("--digest is required") do
      case Harness.Drive.decide(run_id, :accept,
             digest: digest,
             signature: signature,
             target_branch: branch_of(opts)
           ) do
        {:ok, decided} ->
          Mix.shell().info("accepted: #{inspect(decided)}")

        {:error, reason} ->
          Mix.raise("accept refused: " <> inspect(reason))
      end
    else
      {:error, reason} -> Mix.raise(inspect(reason))
    end
  end

  defp fingerprint do
    case Harness.Drive.AcceptanceSignature.configured_fingerprint() do
      {:ok, fp} -> Mix.shell().info(fp)
      {:error, reason} -> Mix.raise(inspect(reason))
    end
  end

  defp branch_of(opts), do: Keyword.get(opts, :branch, "main")

  defp fetch_opt(opts, flag) do
    case Keyword.get(opts, option_key(flag)) do
      nil -> {:error, flag <> " is required"}
      value -> {:ok, value}
    end
  end

  defp option_key("--signature-file"), do: :signature_file
  defp option_key("--digest"), do: :digest
  defp option_key("--branch"), do: :branch
  defp option_key("--base"), do: :base

  defp read_file(path) do
    case File.read(String.trim(path)) do
      {:ok, content} -> {:ok, String.trim(content)}
      _ -> {:error, "cannot read " <> path}
    end
  end

  defp workspace_of(run) do
    case Ash.get(Harness.Mission.Workspace, run.subject_id,
           actor: Harness.Execution.Identity.owner_actor()
         ) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, reason} -> {:error, reason}
    end
  end

  defp re_fetch(run), do: Harness.Drive.fetch(run.id)
end
