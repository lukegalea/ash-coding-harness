defmodule Harness.Drive.Data do
  @moduledoc """
  A task's data (`data:` in `Harness.Drive.Task`): a directory of files the run reads and never
  changes, staged into the task's checkout by digest and kept outside its scope.

  **The digest** is `sha256:` and the SHA-256, in lowercase hex, of the listing that

      find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum

  prints in the data directory: one `<sha256>  ./<path>` line per file, sorted by path byte by
  byte. So anyone can recompute it with coreutils, and the same command, as `check_command/2`, is
  the locked check that judges the data unchanged at the end of a run. A directory with no files,
  a symbolic link or any other entry that is not a regular file or a directory, and a file name
  with a newline or a backslash (which `sha256sum` escapes) are refused, never digested.

  **Staging** (`stage/3`) copies the directory into the checkout and removes every write
  permission from the copy, so neither a setup command nor the run changes it by accident. That
  is file mode, not a mount: a process that means to can give the permission back. The digest
  check at the end catches it if one does. A read-only mount is the grading sandbox's to give.
  `writable!/1` gives the permission back before a checkout is removed.
  """

  @chunk 1_048_576

  @doc "The digest of the data directory `dir`, or `{:error, reason}`."
  @spec digest(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def digest(dir) do
    with {:ok, files} <- files(dir) do
      listing =
        Enum.reduce(files, :crypto.hash_init(:sha256), fn rel, acc ->
          line = file_sha(Path.join(dir, rel)) <> "  ./" <> rel <> "\n"
          :crypto.hash_update(acc, line)
        end)

      {:ok, "sha256:" <> hex(:crypto.hash_final(listing))}
    end
  rescue
    e in File.Error -> {:error, "cannot read the data: " <> Exception.message(e)}
  end

  @doc """
  A POSIX shell command, run from the checkout's top level, that exits 0 only when the directory
  at `path` holds regular files and directories alone and its digest is `digest`. `path` is a
  validated relative path (`Harness.Drive.Task`); it is quoted all the same.
  """
  @spec check_command(String.t(), String.t()) :: String.t()
  def check_command(path, "sha256:" <> hex) do
    "cd #{quote_shell(path)} && " <>
      "test -z \"$(find . ! -type f ! -type d -print | head -n 1)\" && " <>
      "test \"$(find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d ' ' -f 1)\" = #{quote_shell(hex)}"
  end

  @doc """
  Copy the data directory `source` to `rel` inside `checkout` and make the copy read-only.
  `{:ok, digest}` of the copy, or `{:error, reason}` with nothing left at the destination.
  """
  @spec stage(String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def stage(source, checkout, rel) do
    dest = Path.join(checkout, rel)

    with {:ok, _} <- files(source),
         :ok <- absent(dest, rel) do
      copy_in(source, dest)
    end
  end

  # Past this point the destination is ours: a failure removes what was copied.
  defp copy_in(source, dest) do
    with :ok <- copy(source, dest),
         :ok <- read_only(dest),
         {:ok, digest} <- digest(dest) do
      {:ok, digest}
    else
      {:error, reason} ->
        remove(dest)
        {:error, reason}
    end
  end

  @doc "Give the owner write permission back under `dir`, so it can be removed. Never raises."
  @spec writable!(String.t()) :: :ok
  def writable!(dir) do
    if File.exists?(dir),
      do:
        System.cmd("chmod", ["-R", "u+w", "--", dir],
          env: Harness.Execution.ChildEnv.for_child(closed_view: false),
          stderr_to_stdout: true
        )

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  The regular files under `dir`, relative to it and sorted byte by byte, or `{:error, reason}` for
  a directory `digest/1` refuses.
  """
  @spec files(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def files(dir) do
    case File.lstat(dir) do
      {:ok, %{type: :directory}} ->
        case walk(dir, "", []) do
          {:ok, []} -> {:error, "the data directory #{dir} holds no files"}
          {:ok, files} -> {:ok, Enum.sort(files)}
          error -> error
        end

      {:ok, _} ->
        {:error, "#{dir} is not a directory"}

      {:error, _} ->
        {:error, "no data directory at #{dir}"}
    end
  end

  defp walk(dir, prefix, acc) do
    case File.ls(Path.join(dir, prefix)) do
      {:ok, names} ->
        Enum.reduce_while(names, {:ok, acc}, fn name, {:ok, acc} ->
          rel = if prefix == "", do: name, else: prefix <> "/" <> name

          case entry(dir, rel) do
            :file -> {:cont, {:ok, [rel | acc]}}
            :directory -> dive(walk(dir, rel, acc))
            {:error, _} = error -> {:halt, error}
          end
        end)

      {:error, reason} ->
        {:error, "cannot list #{Path.join(dir, prefix)}: #{:file.format_error(reason)}"}
    end
  end

  defp dive({:ok, acc}), do: {:cont, {:ok, acc}}
  defp dive({:error, _} = error), do: {:halt, error}

  defp entry(dir, rel) do
    cond do
      String.contains?(rel, ["\n", "\\"]) ->
        {:error, "the data holds a file name with a newline or a backslash: #{inspect(rel)}"}

      true ->
        case File.lstat(Path.join(dir, rel)) do
          {:ok, %{type: :regular}} -> :file
          {:ok, %{type: :directory}} -> :directory
          {:ok, %{type: type}} -> {:error, "#{rel} in the data is not a regular file (#{type})"}
          {:error, reason} -> {:error, "cannot read #{rel}: #{:file.format_error(reason)}"}
        end
    end
  end

  defp file_sha(path) do
    path
    |> File.stream!(@chunk)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> hex()
  end

  defp absent(dest, rel) do
    if File.exists?(dest) or match?({:ok, _}, File.lstat(dest)),
      do: {:error, "the data path #{rel} already exists in the checkout"},
      else: :ok
  end

  # `System.cmd` only (AGENTS.md). `cp -R` of a directory with no links copies files and modes.
  defp copy(source, dest) do
    File.mkdir_p!(Path.dirname(dest))

    case System.cmd("cp", ["-R", "--", source, dest],
           env: Harness.Execution.ChildEnv.for_child(closed_view: false),
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      {out, code} -> {:error, "cannot copy the data (cp exited #{code}): #{String.trim(out)}"}
    end
  rescue
    e -> {:error, "cannot copy the data: " <> Exception.message(e)}
  end

  defp read_only(dest) do
    case System.cmd("chmod", ["-R", "a-w", "--", dest],
           env: Harness.Execution.ChildEnv.for_child(closed_view: false),
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      {out, code} ->
        {:error, "cannot make the data read-only (chmod exited #{code}): #{String.trim(out)}"}
    end
  end

  defp remove(dest) do
    writable!(dest)
    File.rm_rf(dest)
  end

  defp hex(bin), do: Base.encode16(bin, case: :lower)

  defp quote_shell(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"
end
