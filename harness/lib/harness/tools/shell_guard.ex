defmodule Harness.Tools.ShellGuard do
  @moduledoc """
  Confines the coding kit's `shell` tool to its workspace.

  The kit's `read`, `grep`, `glob` and `edit` tools refuse a path outside the workspace root
  (`AshAgentTools.Kit.resolve/2`: the path is expanded lexically, so `..` is collapsed before
  the operating system sees it). The shell tool is different: it hands its arguments to `cat`,
  `ls`, `find`, `rg` and `git` untouched, so an absolute path (`cat /workspace/...`) reads
  anything the host user can, and `..` after a symlink is resolved physically by the system:
  `cat harness/deps/../missions/m1-ash-bench/...` goes through the `harness/deps` link into the
  checkout the worktree was cut from.

  This check runs before the command, in the harness (the kit is a public package):

    * every argument that names a path is resolved physically (symlinks followed, `..` taken
      from the real directory), relative to the shell's current directory;
    * it must land inside the workspace root, or inside the target of a link the workspace
      itself carries (`vendor/*`, `harness/deps`, `harness/_build`, `deps`, `_build`: the public
      dependencies an agent is meant to read);
    * a path is what an argument is, after dropping a leading `--option=` and, for a
      `rev:path` argument, the revision.

  A path inside the root written absolutely is accepted. **A search pattern that begins
  with `/`** cannot be told from an absolute path outside the root, so it is refused; write
  it inside a character class, `rg '[/]api'`, which means the same thing and is not a path.

  The refusal names the rule, so the model can correct itself. History of other repositories
  is not a case here: a bench worktree is a standalone repository (`scripts/bench-lib.sh`), so
  `git log`/`show` only see its own baseline commit; and a path-bearing option such as
  `git --git-dir=/x` or `-C /x` fails this check or the kit's own subcommand allow-list.
  """

  # Links the workspace carries itself, whose targets are readable: public dependencies.
  @link_globs ~w(vendor/* harness/deps harness/_build deps _build)

  @max_links 40

  @doc "`:ok`, or `{:error, {:not_allowed, message}}` in the shape the kit uses for a refused command."
  @spec check(String.t(), String.t() | nil) :: :ok | {:error, {:not_allowed, String.t()}}
  def check(root, command) when is_binary(root) and is_binary(command) do
    case split(command) do
      {:ok, [_program | args]} -> check_args(root, args)
      # An empty or unparseable command is the kit's to refuse, with its own messages.
      _ -> :ok
    end
  end

  def check(_root, _command), do: :ok

  defp split(command) do
    case OptionParser.split(command) do
      [] -> :error
      argv -> {:ok, argv}
    end
  rescue
    _ -> :error
  end

  defp check_args(root, args) do
    root_real = physical(Path.expand(root))
    allowed = [root_real | link_targets(root)]
    cwd = current_cwd(root)

    args
    |> Enum.flat_map(&candidates/1)
    |> Enum.find(fn candidate -> not inside_allowed?(candidate, cwd, allowed) end)
    |> case do
      nil -> :ok
      candidate -> {:error, {:not_allowed, refusal(candidate)}}
    end
  end

  # The strings of one argument that may be a path.
  defp candidates("-"), do: []

  defp candidates("--" <> _ = arg) do
    case String.split(arg, "=", parts: 2) do
      [_flag, value] -> value_candidates(value)
      _ -> []
    end
  end

  defp candidates("-" <> _), do: []
  defp candidates(arg), do: value_candidates(arg)

  # `rev:path` (git show HEAD:lib/x.ex): the path is after the first colon, unless the
  # argument is an absolute path, which may itself contain colons.
  defp value_candidates(value) do
    cond do
      value == "" -> []
      String.starts_with?(value, "/") -> [value]
      String.contains?(value, ":") -> [value | tl_after_colon(value)]
      true -> [value]
    end
  end

  defp tl_after_colon(value) do
    case String.split(value, ":", parts: 2) do
      [_rev, path] when path != "" -> [path]
      _ -> []
    end
  end

  defp inside_allowed?(candidate, cwd, allowed) do
    absolute =
      if String.starts_with?(candidate, "/"), do: candidate, else: Path.join(cwd, candidate)

    case physical(absolute) do
      :loop -> false
      real -> Enum.any?(allowed, &within?(real, &1))
    end
  end

  defp within?(path, base), do: path == base or String.starts_with?(path, base <> "/")

  # The shell's current directory (the kit keeps it in <root>/.harness/shell/cwd, relative to
  # the root); the root itself when there is none.
  defp current_cwd(root) do
    base = Path.expand(root)

    case File.read(Path.join([base, ".harness", "shell", "cwd"])) do
      {:ok, text} ->
        rel = String.trim(text)
        if rel in ["", "."], do: base, else: Path.join(base, rel)

      _ ->
        base
    end
  end

  # The real directories behind the links the workspace carries.
  defp link_targets(root) do
    base = Path.expand(root)

    @link_globs
    |> Enum.flat_map(fn glob -> Path.wildcard(Path.join(base, glob), match_dot: true) end)
    |> Enum.filter(fn path -> match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path)) end)
    |> Enum.map(&physical/1)
    |> Enum.reject(&(&1 == :loop))
  end

  # The physical path of `path` (absolute): symlinks are followed component by component and
  # `..` is taken from the real directory reached so far, as the kernel does. Components that do
  # not exist are kept as written.
  defp physical(path), do: walk(String.split(path, "/", trim: true), "/", 0)

  defp walk([], current, _links), do: current
  defp walk(_parts, _current, links) when links > @max_links, do: :loop
  defp walk(["." | rest], current, links), do: walk(rest, current, links)
  defp walk([".." | rest], current, links), do: walk(rest, parent(current), links)

  defp walk([part | rest], current, links) do
    next = Path.join(current, part)

    case File.read_link(next) do
      {:ok, target} ->
        base = if String.starts_with?(target, "/"), do: "/", else: current
        walk(String.split(target, "/", trim: true) ++ rest, base, links + 1)

      _ ->
        walk(rest, next, links)
    end
  end

  defp parent("/"), do: "/"
  defp parent(path), do: Path.dirname(path)

  defp refusal(candidate) do
    "#{inspect(candidate)} is outside the workspace. The shell is confined to this workspace: " <>
      "use paths relative to it (no absolute paths outside it, and no `..` that leaves it). " <>
      "A search pattern that begins with / can be written inside a character class instead, " <>
      "for example rg '[/]api'."
  end
end
