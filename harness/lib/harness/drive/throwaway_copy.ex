# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.ThrowawayCopy do
  @moduledoc """
  A throwaway copy of a workspace for checks that run code before or after the
  run itself. The copy lives under the system temporary directory, is removed
  when the caller is done, and never changes the original workspace.

  The copy keeps the workspace's files, including untracked files and its git
  metadata, so checks that read the base commit or the working tree see the
  same tree. If a copy cannot be made, the caller records `not_known` and does
  not run the check in place.
  """

  alias Harness.Execution.WorkspaceGit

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
      parent = Path.join(System.tmp_dir!(), "ash-throwaway-copies")
      dest = Path.join(parent, name)

      try do
        File.mkdir_p!(parent)

        case File.cp_r(source, dest) do
          {:ok, _} ->
            # A linked worktree's `.git` file points at the original git dir;
            # record the copy so git and the closed view can resolve it.
            _ = WorkspaceGit.remember(dest)
            {:ok, dest}

          {:error, reason, file} ->
            File.rm_rf(dest)
            {:error, "the workspace could not be copied (#{inspect(reason)} at #{file})"}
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
end
