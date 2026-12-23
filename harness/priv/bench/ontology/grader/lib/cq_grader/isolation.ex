defmodule CqGrader.Isolation do
  @moduledoc """
  The grader refuses to grade in a VM where code that is not its own is loaded: the
  isolation from the app under test is checked, not assumed.

  Every module `:code.all_loaded/0` lists must be one of:

    * preloaded by the runtime;
    * loaded from a file under Erlang/OTP's root, under Elixir's library tree, or under
      the grader's own build directory (its own code, its dependencies and its
      consolidated protocols: the build holds only what the grader's `mix.exs`
      declares);
    * loaded from an archive Mix installed (Hex), when Mix is running;
    * compiled in memory from a source file that is the grader's: inside its project or
      one of its dependencies' directories (its test files, the `mix.exs` files Mix
      reads), in Elixir's library tree, the CQ set library `CqGrader.CqLib` loads, or
      the `mix` script that started the VM. Elixir's own evaluation modules
      (`:elixir_compiler_<n>`) are judged by the same rule, by the file they evaluated.

  Anything else is foreign: a module of the app under test compiled from a string or
  from its source, or read from its build, whatever it is called. The grader never
  looks for a name of the app under test; it lists what it does not know. Paths are
  compared after symbolic links are resolved.
  """

  @root Path.expand("../..", __DIR__)

  # Mix is there when the grader runs under `mix` (its tests, `mix run`) and absent
  # otherwise; the grader does not depend on it, so it is reached through `apply/3`.
  @mix Mix
  @mix_project Mix.Project

  @doc """
  `:ok` when every loaded module is the grader's own, or `{:error, modules}` with every
  foreign module, sorted.
  """
  @spec check() :: :ok | {:error, [module()]}
  def check do
    case foreign() do
      [] -> :ok
      modules -> {:error, modules}
    end
  end

  @doc "Every loaded module that is not the grader's own, sorted."
  @spec foreign() :: [module()]
  def foreign do
    places = %{beams: beam_dirs(), sources: source_dirs(), files: source_files()}

    :code.all_loaded()
    |> Enum.reject(fn {module, loaded} -> own?(module, loaded, places) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp own?(_module, :preloaded, _places), do: true

  defp own?(module, loaded, places) when loaded in [[], :cover_compiled] do
    case source(module) do
      nil -> false
      path -> within?(path, places.sources) or matches?(path, places.files)
    end
  end

  defp own?(_module, loaded, places) when is_list(loaded),
    do: within?(List.to_string(loaded), places.beams)

  defp own?(_module, _loaded, _places), do: false

  defp source(module) do
    case module.module_info(:compile)[:source] do
      # Code compiled from a string records "nofile" in the working directory, a file
      # that is not there: only a source that exists names where the code came from.
      source when is_list(source) ->
        source = List.to_string(source)
        if File.regular?(source), do: source

      _none ->
        nil
    end
  rescue
    _ -> nil
  end

  defp beam_dirs do
    # .../<build>/<env>/lib/cq_grader: the build of this environment is two up.
    build = :code.lib_dir(:cq_grader) |> List.to_string() |> Path.join("../..")
    real_all([List.to_string(:code.root_dir()), elixir_tree(), build | mix_archives()])
  end

  defp source_dirs, do: real_all([@root, elixir_tree() | mix_deps()])

  defp source_files do
    library = if CqGrader.CqLib.modules() == [], do: [], else: [CqGrader.CqLib.path()]
    real_all(library ++ mix_script())
  end

  # .../lib/elixir is Elixir's application; its parent holds mix, ex_unit, logger, eex.
  defp elixir_tree, do: :code.lib_dir(:elixir) |> List.to_string() |> Path.join("..")

  defp mix_archives, do: if(mix?(), do: [apply(@mix, :path_for, [:archives])], else: [])

  defp mix_deps do
    if mix?() and apply(@mix_project, :get, []) != nil,
      do: @mix_project |> apply(:deps_paths, []) |> Map.values(),
      else: []
  end

  defp mix_script do
    case mix?() && System.find_executable("mix") do
      path when is_binary(path) -> [path]
      _none -> []
    end
  end

  defp mix?, do: Code.loaded?(@mix_project) and Code.loaded?(@mix)

  # Most paths are inside a directory as given; only the rest pay for resolving links.
  defp within?(path, dirs) do
    expanded = Path.expand(path)
    Enum.any?(dirs, &inside?(expanded, &1)) or Enum.any?(dirs, &inside?(real(expanded), &1))
  end

  defp matches?(path, files), do: real(path) in files

  defp inside?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  defp real_all(paths), do: paths |> Enum.map(&real/1) |> Enum.uniq()

  # The path with every symbolic link in it resolved.
  defp real(path), do: real(path, 0)

  defp real(path, depth) when depth > 40, do: Path.expand(path)

  defp real(path, depth) do
    path
    |> Path.expand()
    |> Path.split()
    |> Enum.reduce("/", fn part, dir ->
      next = Path.join(dir, part)

      case :file.read_link(next) do
        {:ok, target} -> real(Path.expand(List.to_string(target), dir), depth + 1)
        {:error, _not_a_link} -> next
      end
    end)
  end
end
