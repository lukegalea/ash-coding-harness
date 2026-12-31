# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.ThrowawayCopy do
  @moduledoc """
  A throwaway copy of a workspace for checks that run code before or after the
  run itself. The copy lives under the system temporary directory, is removed
  when the caller is done, and never changes the original workspace.

  A git workspace gets its own git directory (a local clone, never a pointer to
  the original, with no hooks and no remote), the original index and
  `info/exclude`, and detached HEAD at the workspace's HEAD. Every git call on
  the workspace and on the copy goes through `Harness.Execution.WorkspaceGit`,
  so repository config (fsmonitor, filters, hooks) cannot run on the host and
  the original is resolved through its recorded git directory. Working-tree
  files are copied with `cp -a --reflink=auto`, so their timestamps are kept and
  Mix does not recompile a warm `_build` on every copy. The parent directory is
  mode 0700.

  Known limit: in the open view a check can still write through an absolute
  path or an absolute symlink. That is what the closed view is for.
  """

  alias Harness.Execution.{ChildEnv, WorkspaceGit}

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
      command =
        Enum.join(
          ["cp" | @cp_options] ++ ["--", quote_shell(Path.join(source, entry)), quote_shell(dest)],
          " "
        )

      full = "cd #{quote_shell(source)} && sh -c #{quote_shell(command)}"

      case System.cmd("/bin/sh", ["-c", full],
             env: ChildEnv.for_child(closed_view: false),
             stderr_to_stdout: true
           ) do
        {_out, 0} -> {:cont, :ok}
        {out, code} -> {:halt, {:error, "copy failed for #{entry} (exit #{code}): #{tail(out)}"}}
      end
    end)
  rescue
    error -> {:error, "the workspace tree could not be copied: #{Exception.message(error)}"}
  end

  # Give the copy its own git directory and the workspace's state. The original
  # is read only through its recorded git directory, never through a `.git`
  # file the agent could have replaced.
  defp copy_git(source, dest) do
    if not File.exists?(Path.join(source, ".git")) do
      :ok
    else
      with {:ok, head} <- git(source, ["rev-parse", "HEAD"]),
           {:ok, index_path} <- git(source, ["rev-parse", "--git-path", "index"]),
           {:ok, exclude_path} <-
             git(source, ["rev-parse", "--git-path", "info/exclude"]),
           {:ok, %{common_git_dir: common}} <- WorkspaceGit.common_record(source) do
        clone = Path.join(Path.dirname(dest), "clone-" <> Path.basename(dest))

        try do
          case WorkspaceGit.run_common(source, [
                 "clone",
                 "--local",
                 "--no-hardlinks",
                 "--no-checkout",
                 common,
                 clone
               ]) do
            {:ok, _out} ->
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

              with :ok <- remember(dest),
                   {:ok, _out} <- remove_remote(dest) do
                :ok
              end

            {:error, reason} ->
              {:error, "git clone failed: #{tail(reason)}"}
          end
        after
          File.rm_rf(clone)
        end
      end
    end
  end

  defp remember(dest) do
    case WorkspaceGit.remember(dest) do
      :ok -> :ok
      {:error, reason} -> {:error, "the copied git directory could not be recorded: #{reason}"}
    end
  end

  # The clone carries `origin` pointing at the real repository; remove it (and
  # its remote-tracking refs) so a check cannot push into the real repository.
  defp remove_remote(dest) do
    case WorkspaceGit.run(dest, ["remote", "remove", "origin"]) do
      {:ok, out} ->
        {:ok, out}

      {:error, reason} ->
        {:error, "the copied repository remote could not be removed: #{tail(reason)}"}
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
  # Skipped for a non-git workspace; a git workspace that cannot be resolved is
  # an error, so the check never runs in place.
  defp same_status(source, dest) do
    if not File.exists?(Path.join(source, ".git")) do
      :ok
    else
      with {:ok, source_status} <- status(source),
           {:ok, copy_status} <- status(dest) do
        if source_status == copy_status do
          :ok
        else
          {:error, "the copied workspace does not have the workspace's git status"}
        end
      end
    end
  end

  # `git status` can refresh the index through a configured clean filter. The
  # filter list comes from the repository config read through the helper, and
  # every configured filter is neutralised for this read so no planted command
  # runs on the host.
  defp status(dir) do
    filter_names =
      case WorkspaceGit.run_cmd(dir, ["config", "--get-regexp", "^filter\\."]) do
        {out, 0} -> filter_names(out)
        {_out, 1} -> []
        {:error, reason} -> throw({:status_config_error, reason})
      end

    overrides =
      Enum.flat_map(filter_names, fn name ->
        [
          "-c",
          "filter.#{name}.clean=",
          "-c",
          "filter.#{name}.smudge=",
          "-c",
          "filter.#{name}.process=",
          "-c",
          "filter.#{name}.required=false"
        ]
      end)

    args = overrides ++ ["status", "--ignore-submodules=dirty", "--porcelain=v1", "-uall"]

    case WorkspaceGit.run(dir, args) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, "git status failed: #{tail(reason)}"}
    end
  catch
    {:status_config_error, reason} -> {:error, "git config could not be read: #{tail(reason)}"}
  end

  defp filter_names(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^filter\.(.+)\.(?:clean|smudge|process|required)\s/, line) do
        [_, name] -> [name]
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp git(dir, args) do
    case WorkspaceGit.run(dir, args) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, "git #{Enum.join(args, " ")} failed: #{tail(reason)}"}
    end
  end

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  defp tail(out) do
    out |> String.split("\n") |> Enum.take(-6) |> Enum.join("\n") |> String.trim()
  end
end
