# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.AcceptanceSignature do
  @moduledoc """
  The owner's signature over an acceptance that may land to the default branch.

  The signature is an SSH signature (`ssh-keygen -Y sign`) over one canonical
  text block, made on the owner's own machine with a key that never touches an
  agent's machine. The harness verifies it with `ssh-keygen -Y verify` against
  the host's allowed-signers file — host configuration, not the database, not
  the repository, not a mission or run option.

  What it proves, and what it does not: the signature shows who accepted when
  someone checks it later. It does not by itself stop a bypass — an agent on
  the same account can edit host configuration or the harness code, or push
  with git directly. The configured file should be owned by an account agents
  cannot write as, and branch protection stays the outer guard.

  Configuration (host config, not the repo):

      config :harness, :acceptance_signing,
        allowed_signers: "/etc/ash-coding-harness/allowed_signers",
        principal: "owner@host",
        namespace: "harness-landing"

  No configuration, or no allowed-signers file, means nothing signed verifies
  and nothing lands to the default branch.
  """

  @namespace "harness-landing"

  @doc "The namespace signatures are made and verified under."
  @spec namespace() :: String.t()
  def namespace, do: @namespace

  @typedoc "The host's signing configuration, or nil when none is configured."
  @type config() :: %{
          required(:allowed_signers) => String.t(),
          required(:principal) => String.t(),
          optional(:namespace) => String.t()
        }

  @doc "The host's signing configuration, or nil when none is configured."
  @spec config() :: config() | nil
  # The host's configuration, gated: the allowed-signers file and its directory
  # must not be writable by the user the harness runs as — an agent on the same
  # account could otherwise rewrite the boundary (review of #248, point 6). A
  # missing or unreadable file, or a writable one, is no configuration: nothing
  # lands to the default branch.
  def config do
    case Application.get_env(:harness, :acceptance_signing) do
      %{allowed_signers: file} = cfg when is_binary(file) ->
        if writable_by_us?(file) or writable_by_us?(Path.dirname(file)) do
          nil
        else
          cfg
        end

      _ ->
        nil
    end
  end

  defp writable_by_us?(path) do
    case File.stat(path) do
      {:ok, %{access: access}} -> access == :read_write or access == :write
      _ -> true
    end
  end

  @doc """
  The one canonical text block an acceptance is signed over. Fixed field order,
  one field per line, trailing newline — the exact bytes the owner signed are
  the exact bytes landing rebuilds.
  """
  @spec text(String.t(), String.t(), String.t(), String.t(), String.t()) :: String.t()
  def text(repository, run_id, digest, branch, base_commit) do
    """
    Ash coding harness acceptance
    Repository: #{repository}
    Run: #{run_id}
    Digest: #{digest}
    Branch: #{branch}
    Base: #{base_commit}
    """
  end

  # The fingerprint the host's allowed-signers file carries. The file's lines
  # carry options before the key (`principal namespaces="..." ssh-ed25519 AAAA…`),
  # which `ssh-keygen -lf` on the whole file refuses, so the key type and key
  # material are taken from the line and fingerprinted on their own.
  @spec configured_fingerprint() :: {:ok, String.t()} | {:error, String.t()}
  def configured_fingerprint do
    case config() do
      %{allowed_signers: file} when is_binary(file) ->
        case File.read(file) do
          {:ok, content} ->
            content
            |> String.split("\n", trim: true)
            |> Enum.reject(&(String.trim(&1) == "" or String.starts_with?(String.trim(&1), "#")))
            |> Enum.find_value({:error, "the allowed-signers file has no key line"}, fn line ->
              fingerprint_line(String.trim(line))
            end)

          _ ->
            {:error, "the allowed-signers file cannot be read"}
        end

      _ ->
        {:error, "no acceptance signing configuration"}
    end
  end

  defp fingerprint_line(line) do
    tokens = String.split(line, ~r{\s+}, trim: true)

    key_index =
      Enum.find_index(
        tokens,
        &(&1 in [
            "ssh-ed25519",
            "ssh-rsa",
            "ecdsa-sha2-nistp256",
            "ecdsa-sha2-nistp384",
            "ecdsa-sha2-nistp521"
          ] or String.starts_with?(&1, "sk-"))
      )

    case key_index do
      nil ->
        nil

      idx ->
        key_line = Enum.at(tokens, idx) <> " " <> Enum.at(tokens, idx + 1, "")
        tmp = Path.join(System.tmp_dir!(), "acceptance-fp-" <> random_hex(8))
        File.write!(tmp, key_line <> "\n")

        try do
          case System.cmd("ssh-keygen", ["-lf", tmp], stderr_to_stdout: true) do
            {out, 0} -> {:ok, String.trim(out)}
            {out, _} -> {:error, String.trim(out)}
          end
        after
          File.rm(tmp)
        end
    end
  end

  @doc """
  Verify the caller's signature over the canonical text for (repository, run,
  digest, target branch, base). NOTHING is written here: the acceptance row is
  recorded by `record/4` only after the vendor's accept has succeeded, so a
  refused accept can never leave a signature behind for a change that was never
  accepted (review of #248, points 2 and 3).
  """
  @spec verify_acceptance(
          Ash.Resource.record(),
          {:ok, map()} | {:error, term()},
          String.t(),
          keyword()
        ) ::
          {:ok, String.t()} | {:error, {:acceptance_not_signed, String.t()}}
  def verify_acceptance(run, workspace, digest, opts) do
    signature = opts[:signature]

    if signature do
      ws = elem(workspace, 1)
      repo = repo_identity(ws)
      branch = opts[:target_branch] || "main"
      base = base_commit(ws, opts)
      text = text(repo, run.id, digest, branch, base)
      principal = config_principal()

      case verify(text, signature, principal) do
        {:ok, fingerprint} -> {:ok, fingerprint}
        {:error, reason} -> {:error, {:acceptance_not_signed, reason}}
      end
    else
      {:ok, nil}
    end
  end

  @doc """
  Record the signed acceptance of a run: called after the vendor's accept
  succeeded, with the fingerprint the verification answered.
  """
  @spec record(Ash.Resource.record(), map(), String.t(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def record(run, ws, digest, fingerprint, opts) do
    if fingerprint do
      repo = repo_identity(ws)
      branch = opts[:target_branch] || "main"
      base = base_commit(ws, opts)
      text = text(repo, run.id, digest, branch, base)

      Ash.create(
        Harness.Drive.Acceptance,
        %{
          run_id: run.id,
          digest: digest,
          signed_text: text,
          signature: opts[:signature],
          key_fingerprint: fingerprint,
          target_branch: branch,
          base_commit: base
        },
        action: :record,
        authorize?: false
      )
      |> case do
        {:ok, _row} -> :ok
        {:error, error} -> {:error, {:acceptance_not_signed, Exception.message(error)}}
      end
    else
      :ok
    end
  end

  @doc """
  Verify `signature` over `text` as `principal` under the configured namespace.
  Returns `{:ok, key_fingerprint}` — the fingerprint taken from the verifier's
  own answer — or `{:error, reason}`. Refuses rather than guesses.
  """
  @spec verify(String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def verify(text, signature, principal) do
    case config() do
      %{allowed_signers: file} = cfg when is_binary(file) and is_binary(principal) ->
        verify(file, cfg[:namespace] || @namespace, principal, text, signature)

      _ ->
        {:error, "no acceptance signing configuration"}
    end
  end

  # Runs the verifier with the text on stdin, cleans up everything it made, and
  # takes the fingerprint from the verifier's own success answer. Every path in
  # the command is single-quoted: an allowed-signers path with a space, or a
  # principal with one, must not split the command (review of #248, point 8).
  defp verify(file, namespace, principal, text, signature) do
    dir = Path.join(System.tmp_dir!(), "acceptance-verify-" <> random_hex(8))
    File.mkdir_p!(dir)
    sig_file = Path.join(dir, "sig")
    msg_file = Path.join(dir, "text")

    command =
      "ssh-keygen -Y verify -n #{sh_quote(namespace)} -I #{sh_quote(principal)} -f #{sh_quote(file)} -s #{sh_quote(sig_file)} < #{sh_quote(msg_file)}"

    try do
      with :ok <- File.write(sig_file, signature),
           :ok <- File.write(msg_file, text),
           {out, 0} <-
             System.cmd("sh", ["-c", command], stderr_to_stdout: true) do
        {:ok, fingerprint(out)}
      else
        {out, _} ->
          {:error, "signature not verified: " <> String.trim(out)}

        e ->
          {:error, inspect(e)}
      end
    after
      File.rm(sig_file)
      File.rm(msg_file)
      File.rmdir(dir)
    end
  end

  defp sh_quote(part) when is_binary(part) do
    "'" <> String.replace(part, "'", "'\\''") <> "'"
  end

  # The verifier answers `Good "namespace" signature for principal with ED25519
  # key SHA256:...` on success — the fingerprint is the configured key's, as the
  # owner confirmed it.
  defp fingerprint(out) do
    case Regex.run(~r/SHA256:[A-Za-z0-9+\/=]+/, out) do
      [fp] -> fp
      _ -> "unknown"
    end
  end

  defp config_principal do
    case config() do
      %{principal: p} -> p
      _ -> "owner"
    end
  end

  @doc "The repository identity a signature binds: the workspace's origin URL, or its path."
  @spec repo_identity(map() | nil) :: String.t() | nil
  def repo_identity(nil), do: nil

  def repo_identity(workspace) do
    case System.cmd("git", ["-C", workspace.path, "config", "--get", "remote.origin.url"],
           stderr_to_stdout: true
         ) do
      # The identity is stored on the acceptance row and printed for the owner:
      # any user:token@ in the origin URL is stripped, so no credential is ever
      # carried in the signed text (review of #248, point 9).
      {url, 0} -> url |> String.trim() |> strip_credentials()
      _ -> Path.absname(workspace.path)
    end
  end

  defp strip_credentials(url) do
    Regex.replace(~r{(^[a-z][a-z0-9+.-]*://)[^/@]+@}, url, "\\1")
  end

  defp base_commit(workspace, opts) do
    case opts[:base_commit] do
      base when is_binary(base) -> base
      _ -> workspace && Map.get(workspace, :base)
    end
  end

  defp random_hex(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)
end
