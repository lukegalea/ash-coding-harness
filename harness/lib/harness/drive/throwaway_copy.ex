# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.ThrowawayCopy do
  @moduledoc """
  A throwaway copy of a workspace for checks that run code before or after the
  run itself. The copy lives under the system temporary directory, is removed
  when the caller is done, and never changes the original workspace.

  A git workspace gets its own git directory (a local clone, never a pointer to
  the original, and with no hooks), the original index and `info/exclude`, and
  detached HEAD at the workspace's HEAD. Working-tree files are copied with
  `cp -a --reflink=auto`, so their timestamps are kept and Mix does not
  recompile a warm `_build` on every copy. The parent directory is mode 0700.

  Known limit: in the open view a check can still write through an absolute
  path or an absolute symlink. That is what the closed view is for.
  """

  alias Harness.Execution.WorkspaceGit

  @parent_name "ash-throwaway-copies"
  @cp_options ["-a", "--reflink=auto"]

  @doc """
  Copy `path` to a new temporary directory and run `fun` with it. Removes the
  copy afterwards, including when `fun` raises. Returns `{:error, reason}` when
  the copy cannot be made.
  """
  @spec with_copy(String.t(), (String.t() -> result)) :: result | {:error, String.t()}
        when result: term()
  def with_copy(path, fun) when is_binary(path) and is_function(fun, 1) do
    case copy(path) do
      {:ok, copy} ->
        try do
          fun.(copy)
        after
          remove(copy)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Copy a workspace to a fresh temporary directory."
  @spec copy(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def copy(path) when is_binary(path) do
    source = Path.expand(path)

    if not File.dir?(source) do
      {:error, "the workspace is not a directory: #{source}"}
    else
      name = "harness-copy-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      parent = Path.join(System.tmp_dir!(), @parent_name)
      dest = Path.join(parent, name)

      try do
        File.mkdir_p!(parent)
        File.chmod!(parent, 0o700)
        File.mkdir_p!(dest)
        File.chmod!(dest, 0o700)

        with :ok <- copy_tree(source, dest),
             :ok <- copy_git(source, dest),
             :ok <- same_status(source, dest) do
          _ = WorkspaceGit.remember(dest)
          {:ok, dest}
        else
          {:error, reason} ->
            File.rm_rf(dest)
            {:error, reason}
        end
      rescue
        error ->
          File.rm_rf(dest)
          {:error, "the workspace could not be copied: #{Exception.message(error)}"}
      catch
        kind, reason ->
          File.rm_rf(dest)
          {:error, "the workspace could not be copied: #{kind} #{inspect(reason)}"}
      end
    end
  end

  @doc "Remove a copy made by `copy/1` and forget its git record."
  @spec remove(String.t()) :: :ok
  def remove(path) when is_binary(path) do
    WorkspaceGit.forget(path)
    _ = File.rm_rf(path)
    :ok
  end

  def remove(_path), do: :ok

  # Copy every top-level entry except `.git` with timestamps and permissions
  # kept. The call site never passes `.git` to `cp`.
  defp copy_tree(source, dest) do
    source
    |> File.ls!()
    |> Enum.reject(&(&1 == ".git"))
    |> Enum.reduce_while(:ok, fn entry, _acc ->
      case System.cmd(
             "cp",
             @cp_options ++ [Path.join(source, entry), dest],
             stderr_to_stdout: true
           ) do
        {_out, 0} -> {:cont, :ok}
        {out, code} -> {:halt, {:error, "copy failed for #{entry} (exit #{code}): #{tail(out)}"}}
      end
    end)
  rescue
    error -> {:error, "the workspace tree could not be copied: #{Exception.message(error)}"}
  end

  # Give the copy its own git directory and the workspace's state.
  defp copy_git(source, dest) do
    if not File.exists?(Path.join(source, ".git")) do
      :ok
    else
      clone = Path.join(Path.dirname(dest), "clone-" <> Path.basename(dest))

      with {:ok, head} <- git(source, ["rev-parse", "HEAD"]),
           {:ok, index_path} <- git(source, ["rev-parse", "--git-path", "index"]),
           {:ok, exclude_path} <-
             git(source, ["rev-parse", "--git-path", "info/exclude"]) do
        try do
          case System.cmd(
                 "git",
                 ["clone", "--local", "--no-hardlinks", "--no-checkout", source, clone],
                 stderr_to_stdout: true
               ) do
            {_out, 0} ->
              git_dir = Path.join(dest, ".git")
              File.rename!(Path.join(clone, ".git"), git_dir)
              File.rm_rf(clone)

              # Never let a copied hook run in the copy.
              hooks = Path.join(git_dir, "hooks")
              File.rm_rf(hooks)
              File.mkdir_p!(hooks)

              # Detach at the workspace's HEAD without touching the copied
              # working tree; the workspace's index is copied over afterwards.
              File.write!(Path.join(git_dir, "HEAD"), String.trim(head) <> "\n")
              index = Path.expand(index_path, source)
              exclude = Path.expand(exclude_path, source)
              copy_if_exists(index, Path.join(git_dir, "index"))

              unless exclude == Path.expand(Path.join(git_dir, "info/exclude")) do
                copy_if_exists(exclude, Path.join(git_dir, "info/exclude"))
              end

              :ok

            {out, code} ->
              {:error, "git clone failed (exit #{code}): #{tail(out)}"}
          end
        after
          File.rm_rf(clone)
        end
      end
    end
  end

  defp copy_if_exists(source, dest) do
    if File.regular?(source) do
      File.mkdir_p!(Path.dirname(dest))
      File.cp!(source, dest)
    end

    :ok
  end

  # The copy must present the same working-tree status before any check runs.
  defp same_status(source, dest) do
    if not File.exists?(Path.join(source, ".git")) do
      :ok
    else
      with {:ok, source_status} <- git(source, ["status", "--porcelain=v1", "-uall"]),
           {:ok, copy_status} <- git(dest, ["status", "--porcelain=v1", "-uall"]) do
        if source_status == copy_status do
          :ok
        else
          {:error, "the copied workspace does not have the workspace's git status"}
        end
      end
    end
  end

  defp git(dir, args) do
    case System.cmd(
           "git",
           ["-C", dir, "--no-pager"] ++ args,
           stderr_to_stdout: true
         ) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, code} -> {:error, "git #{Enum.join(args, " ")} failed (exit #{code}): #{tail(out)}"}
    end
  rescue
    error -> {:error, "git could not run: #{Exception.message(error)}"}
  end

  defp tail(out) do
    out |> String.split("\n") |> Enum.take(-6) |> Enum.join("\n") |> String.trim()
  end
end
