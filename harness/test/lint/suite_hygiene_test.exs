defmodule Harness.Lint.SuiteScan do
  @moduledoc """
  The static scanner behind `Harness.Lint.SuiteHygieneTest` (docs/design/test-suite/lint.md). Pure: it reads
  source text, parses it with `Code.string_to_quoted/2` and returns violations; nothing is compiled
  or run. The rules are the suite's own history:

    * `:env_peek`  - `System.get_env/1`, `fetch_env/1` or `fetch_env!/1` inside an
      `assert`/`refute`, directly or through a variable bound from one in the same function or test:
      a test that reads the process environment is green on a dev box and red in a bench worktree
      (or the reverse). Assert on application config, which `config/test.exs` and `config/runtime.exs`
      make hermetic.
    * `:async_env` - `System.put_env`/`delete_env` or `Application.put_env`/`delete_env`/`put_all_env`
      in a module that is `async: true`: another async module can read the key in the same
      millisecond (the five modules an audit found, docs/design/test-suite/lint.md).
    * `:tmp_dir_tag` - `@tag :tmp_dir` (and `@moduletag`/`@describetag`, list or keyword form):
      ExUnit puts the directory inside the project tree and never removes it, so an agent's worktree
      gains untracked files. Use `Harness.TestTmp.setup_dir/1`.
    * `:scratch_name` - a literal `/tmp...` path, or a `System.unique_integer` folded into a
      `System.tmp_dir` path: the integer restarts in every VM, so two suites on one host collide.
      Use `Harness.TestTmp.dir/1`.
    * `:inert_config` - `config :harness, <key>` that no `Application.get_env/fetch_env/
      compile_env(:harness, <key>)` in `lib/` reads (and that no framework reads on its own, listed
      in `@framework_keys`): `config :harness, Oban, testing: :manual` set a key nothing read, and
      the suite was not manual.
  """

  @env_reads [:get_env, :fetch_env, :fetch_env!]
  @sys_mutators [:put_env, :delete_env]
  @app_mutators [:put_env, :delete_env, :put_all_env]
  @app_readers [:get_env, :fetch_env, :fetch_env!, :compile_env, :compile_env!, :get_all_env]
  @tag_attrs [:tag, :moduletag, :describetag]

  # Keys a framework reads for us: Ecto reads `config :harness, Harness.Repo` (the repo's `otp_app`),
  # Ash `:ash_domains`, Mix `:ecto_repos`.
  @framework_keys [Harness.Repo, :ash_domains, :ecto_repos]

  @type violation :: %{
          rule: atom(),
          file: String.t(),
          line: pos_integer() | nil,
          message: String.t()
        }

  @doc "Every `.exs` file of the suite (`test/**`), relative to the harness root."
  def suite_files(root), do: Path.wildcard(Path.join(root, "test/**/*.exs")) |> Enum.sort()

  @doc "Violations of the four test rules in one source text."
  @spec scan_test_source(String.t(), String.t()) :: [violation()]
  def scan_test_source(source, file) do
    ast = Code.string_to_quoted!(source, file: file)

    Enum.concat([
      env_peeks(ast, file),
      async_env(ast, file),
      crypto_pipes(ast, file),
      tmp_dir_tags(ast, file),
      scratch_names(ast, file)
    ])
  end

  # -- crypto pipes ----------------------------------------------------------
  # 2026-12-29, three times in one day: a pipe into :crypto.mac/:crypto.hash
  # passes the data as the FIRST argument, but those functions take the type
  # first. The result is a badarg at runtime. No pipe into them, ever.

  defp crypto_pipes(ast, file) do
    collect(ast, fn
      {:|>, meta, [_, {{:., _, [{:__aliases__, _, [:crypto]}, fun]}, _, _}]} = node
      when fun in [:mac, :hash] ->
        [crypto_pipe(file, meta, node)]

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  defp crypto_pipe(file, meta, _node) do
    violation(
      :crypto_pipe,
      file,
      meta[:line],
      "a pipe into :crypto.mac/:crypto.hash passes the data as the type argument (they " <>
        "take the type first); call them directly, not piped"
    )
  end

  # -- env reads -------------------------------------------------------------

  defp env_peeks(ast, file) do
    scopes(ast)
    |> Enum.flat_map(fn scope ->
      tainted = tainted_vars(scope)

      scope
      |> collect(fn
        {name, meta, args} = node when is_atom(name) and is_list(args) ->
          if assertion?(name) and peeks?(args, tainted), do: [{meta[:line], node}], else: []

        _ ->
          []
      end)
      |> Enum.map(fn {line, _node} ->
        violation(
          :env_peek,
          file,
          line,
          "an assertion reads the process environment (System.get_env/fetch_env): assert on application " <>
            "config instead (the suite must hold wherever it runs)"
        )
      end)
    end)
    |> Enum.uniq()
  end

  # A scope is a function or test body: the unit inside which a variable bound from the environment
  # and asserted on is one flow. Nested scopes are visited on their own as well.
  defp scopes(ast) do
    collect(ast, fn
      {kind, _, [_ | _]} = node
      when kind in [:def, :defp, :test, :setup, :setup_all, :defmacro] ->
        [node]

      _ ->
        []
    end)
  end

  defp tainted_vars(scope) do
    scope
    |> collect(fn
      {:=, _, [{var, _, ctx}, rhs]} when is_atom(var) and is_atom(ctx) ->
        if contains?(rhs, &env_read?/1), do: [var], else: []

      _ ->
        []
    end)
    |> MapSet.new()
  end

  defp assertion?(name) do
    name = Atom.to_string(name)

    name in ["assert", "refute"] or String.starts_with?(name, "assert_") or
      String.starts_with?(name, "refute_")
  end

  defp peeks?(args, tainted) do
    contains?(args, fn
      node -> env_read?(node) or tainted_ref?(node, tainted)
    end)
  end

  defp tainted_ref?({var, _, ctx}, tainted) when is_atom(var) and is_atom(ctx),
    do: MapSet.member?(tainted, var)

  defp tainted_ref?(_node, _tainted), do: false

  defp env_read?({{:., _, [{:__aliases__, _, [:System]}, fun]}, _, _}) when fun in @env_reads,
    do: true

  defp env_read?(_), do: false

  # -- async modules that mutate global state ------------------------------------------------------

  defp async_env(ast, file) do
    collect(ast, fn
      {:defmodule, _, [_name, [do: body]]} = mod ->
        if async?(body), do: mutations(mod, file), else: []

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  defp async?(body) do
    contains?(body, fn
      {:use, _, [{:__aliases__, _, [:ExUnit, :Case]}, opts]} when is_list(opts) ->
        Keyword.get(opts, :async) == true

      _ ->
        false
    end)
  end

  # Only this module's own body, not a nested module's (a nested non-async helper is its own case).
  defp mutations({:defmodule, _, [_name, [do: body]]}, file) do
    collect(body, fn
      {{:., _, [{:__aliases__, _, [:System]}, fun]}, meta, _} = node when fun in @sys_mutators ->
        [mutation(file, meta, node, "System.#{fun}")]

      {{:., _, [{:__aliases__, _, [:Application]}, fun]}, meta, _} = node
      when fun in @app_mutators ->
        [mutation(file, meta, node, "Application.#{fun}")]

      _ ->
        []
    end)
  end

  defp mutation(file, meta, _node, call) do
    violation(
      :async_env,
      file,
      meta[:line],
      "#{call} in an `async: true` module: it changes global state another async module can read " <>
        "concurrently; make the module `async: false` (or stop mutating the global)"
    )
  end

  # -- tmp_dir tag -----------------------------------------------------------

  defp tmp_dir_tags(ast, file) do
    collect(ast, fn
      {:@, meta, [{attr, _, [value]}]} when attr in @tag_attrs ->
        if tmp_dir_tag?(value) do
          [
            violation(
              :tmp_dir_tag,
              file,
              meta[:line],
              "@#{attr} :tmp_dir puts a directory in the project tree that nothing removes : " <>
                "use Harness.TestTmp.setup_dir/1"
            )
          ]
        else
          []
        end

      _ ->
        []
    end)
  end

  defp tmp_dir_tag?(:tmp_dir), do: true
  defp tmp_dir_tag?({:tmp_dir, _}), do: true
  defp tmp_dir_tag?(list) when is_list(list), do: Enum.any?(list, &tmp_dir_tag?/1)
  defp tmp_dir_tag?(_), do: false

  # -- scratch names ---------------------------------------------------------

  defp scratch_names(ast, file) do
    interpolated =
      collect(ast, fn
        {:<<>>, meta, [first | _]} when is_binary(first) -> [{meta[:line], first}]
        _ -> []
      end)

    interpolated_heads = MapSet.new(interpolated, &elem(&1, 1))

    bare =
      collect(ast, fn
        bin when is_binary(bin) ->
          if MapSet.member?(interpolated_heads, bin), do: [], else: [{nil, bin}]

        _ ->
          []
      end)

    literal_violations =
      for {line, bin} <- bare ++ interpolated, tmp_literal?(bin) do
        violation(
          :scratch_name,
          file,
          line,
          "the literal path #{inspect(bin)}: name scratch space through Harness.TestTmp.dir/1 " <>
            "(pid + random bytes), not a fixed /tmp path "
        )
      end

    folded =
      collect(ast, fn
        {{:., _, [{:__aliases__, _, [:Path]}, fun]}, meta, _} = node
        when fun in [:join, :expand] ->
          folded_unique(node, file, meta)

        {:<<>>, meta, _} = node ->
          folded_unique(node, file, meta)

        _ ->
          []
      end)

    Enum.uniq(literal_violations ++ folded)
  end

  # Built from parts: this file is itself scanned by the rule it implements.
  defp tmp_root, do: "/" <> "tmp"
  defp tmp_literal?(bin), do: bin == tmp_root() or String.starts_with?(bin, tmp_root() <> "/")

  defp folded_unique(node, file, meta) do
    if contains?(node, &sys_call?(&1, [:tmp_dir, :tmp_dir!])) and
         contains?(node, &sys_call?(&1, [:unique_integer])) do
      [
        violation(
          :scratch_name,
          file,
          meta[:line],
          "System.unique_integer in a System.tmp_dir path: the integer restarts in every VM, so two suites " <>
            "on one host pick the same name ; use Harness.TestTmp.dir/1"
        )
      ]
    else
      []
    end
  end

  defp sys_call?({{:., _, [{:__aliases__, _, [:System]}, fun]}, _, _}, funs), do: fun in funs
  defp sys_call?(_, _), do: false

  # -- inert config keys -----------------------------------------------------

  @doc """
  The `config :harness` keys the config files set (`%{key => {file, line}}`), over every form:
  `config :harness, Mod, kw`, `config :harness, :key, value`, `config :harness, key: value, ...`.
  """
  @spec config_keys(String.t(), String.t()) :: %{term() => {String.t(), pos_integer() | nil}}
  def config_keys(source, file) do
    source
    |> Code.string_to_quoted!(file: file)
    |> collect(fn
      {:config, meta, [:harness, key, _value]} ->
        [{literal_key(key), {file, meta[:line]}}]

      {:config, meta, [:harness, kw]} when is_list(kw) ->
        for {k, _} <- kw, do: {literal_key(k), {file, meta[:line]}}

      _ ->
        []
    end)
    |> Map.new()
  end

  @doc "The `:harness` keys read by `lib/` code (`Application.get_env/fetch_env/compile_env`)."
  @spec read_keys([{String.t(), String.t()}]) :: MapSet.t()
  def read_keys(sources) do
    sources
    |> Enum.flat_map(fn {source, file} ->
      source |> Code.string_to_quoted!(file: file) |> reads_in([])
    end)
    |> MapSet.new()
  end

  # Walks the AST tracking the enclosing module so `__MODULE__` resolves.
  defp reads_in({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, stack) do
    name = Module.concat(parts)
    full = if stack == [], do: name, else: Module.concat(hd(stack), name)
    reads_in(body, [full | stack])
  end

  defp reads_in(
         {{:., _, [{:__aliases__, _, [:Application]}, fun]}, _, [:harness, key | _]} = node,
         stack
       )
       when fun in @app_readers do
    [resolve_key(key, stack) | children_reads(node, stack)]
  end

  # `:harness |> Application.get_env(key, default)`: the piped value is the app.
  defp reads_in(
         {:|>, _, [:harness, {{:., _, [{:__aliases__, _, [:Application]}, fun]}, _, [key | _]}]} =
           node,
         stack
       )
       when fun in @app_readers do
    [resolve_key(key, stack) | children_reads(node, stack)]
  end

  defp reads_in({{:., _, [{:__aliases__, _, [:Application]}, fun]}, _, [:harness]} = node, stack)
       when fun in @app_readers,
       do: [:__all__ | children_reads(node, stack)]

  defp reads_in({_, _, _} = node, stack), do: children_reads(node, stack)
  defp reads_in(list, stack) when is_list(list), do: Enum.flat_map(list, &reads_in(&1, stack))
  defp reads_in({a, b}, stack), do: reads_in(a, stack) ++ reads_in(b, stack)
  defp reads_in(_other, _stack), do: []

  defp children_reads({form, _meta, args}, stack) when is_list(args),
    do: reads_in(form, stack) ++ Enum.flat_map(args, &reads_in(&1, stack))

  defp children_reads({form, _meta, _}, stack), do: reads_in(form, stack)

  defp resolve_key({:__MODULE__, _, _}, [module | _]), do: module
  defp resolve_key({:__aliases__, _, parts}, _stack), do: Module.concat(parts)
  defp resolve_key([first | _], stack), do: resolve_key(first, stack)
  defp resolve_key(key, _stack) when is_atom(key), do: key
  defp resolve_key(_dynamic, _stack), do: :__dynamic__

  defp literal_key({:__aliases__, _, parts}), do: Module.concat(parts)
  defp literal_key(key), do: key

  @doc "The inert keys: set by config, read by nothing in `lib/`, and not a `@framework_keys` entry."
  @spec inert_keys(%{term() => {String.t(), pos_integer() | nil}}, MapSet.t()) :: [
          {term(), {String.t(), pos_integer()}}
        ]
  def inert_keys(set, reads) do
    if MapSet.member?(reads, :__all__) do
      []
    else
      for {key, where} <- set,
          key not in @framework_keys,
          not MapSet.member?(reads, key),
          do: {key, where}
    end
  end

  # -- AST helpers ---------------------------------------------------------------------------------

  def violation(rule, file, line, message),
    do: %{rule: rule, file: file, line: line, message: message}

  # Every node of `ast` the function maps to a list, in one pre-order walk.
  defp collect(ast, fun) do
    {_ast, acc} =
      Macro.prewalk(ast, [], fn node, acc -> {node, fun.(node) ++ acc} end)

    Enum.reverse(acc)
  end

  defp contains?(ast, pred) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn node, found? -> {node, found? or pred.(node)} end)

    found?
  end
end

defmodule Harness.Lint.SuiteHygieneTest do
  @moduledoc """
  The suite is linted for the classes of defect it has already paid for (docs/design/test-suite/lint.md):
  an assertion that reads the process environment , an async module that mutates global
  application or process environment, `@tag :tmp_dir` , a scratch path two VMs can pick alike
   and a configuration key nothing reads .

  Each rule has a seeded positive control (the scanner must flag the defect it names) and a
  negative control (it must not flag the sanctioned form), so a scanner that stopped scanning
  turns this file red instead of the suite green. Static: no compile, no database, well under a
  second.
  """
  use ExUnit.Case, async: true

  @moduletag :lint

  alias Harness.Lint.SuiteScan

  @root Path.expand("../..", __DIR__)

  defp scan(source), do: SuiteScan.scan_test_source(source, "seeded.exs")
  defp rules(source), do: source |> scan() |> Enum.map(& &1.rule) |> Enum.uniq()

  describe "the scanner finds each defect it names" do
    test "an assertion on the process environment, direct or through a variable" do
      assert [:env_peek] ==
               rules("""
               defmodule A do
                 use ExUnit.Case
                 test "x", do: refute System.get_env("OPENROUTER_API_KEY")
               end
               """)

      assert [:env_peek] ==
               rules("""
               defmodule A do
                 use ExUnit.Case
                 test "x" do
                   key = System.get_env("HARNESS_MODEL_KEY")
                   assert key == nil
                 end
               end
               """)

      assert [:env_peek] ==
               rules("""
               defmodule A do
                 use ExUnit.Case
                 test "x", do: assert_raise(RuntimeError, fn -> System.fetch_env!("DS_ARM") end)
               end
               """)
    end

    test "global state changed from an async module (and only from an async one)" do
      assert [:async_env] ==
               rules("""
               defmodule A do
                 use ExUnit.Case, async: true
                 setup do
                   Application.put_env(:harness, :edit_policy, true)
                   on_exit(fn -> Application.delete_env(:harness, :edit_policy) end)
                 end
               end
               """)

      assert [:async_env] ==
               rules("""
               defmodule A do
                 use ExUnit.Case, async: true
                 test "x", do: System.put_env("A", "b")
               end
               """)

      assert [] ==
               rules("""
               defmodule A do
                 use ExUnit.Case, async: false
                 test "x", do: Application.put_env(:harness, :edit_policy, true)
               end
               """)

      assert [] ==
               rules("""
               defmodule A do
                 use ExUnit.Case
                 test "x", do: System.put_env("A", "b")
               end
               """)
    end

    test "the tmp_dir tag in every spelling" do
      for tag <- [
            "@tag :tmp_dir",
            "@moduletag :tmp_dir",
            "@describetag :tmp_dir",
            "@tag tmp_dir: true",
            "@tag [:slow, :tmp_dir]"
          ] do
        assert [:tmp_dir_tag] ==
                 rules("""
                 defmodule A do
                   use ExUnit.Case
                   #{tag}
                   test "x", do: :ok
                 end
                 """),
               "not flagged: #{tag}"
      end

      assert [] ==
               rules("""
               defmodule A do
                 use ExUnit.Case
                 setup do
                   %{tmp_dir: Harness.TestTmp.setup_dir("x")}
                 end
               end
               """)
    end

    test "a scratch name two VMs can pick alike" do
      assert [:scratch_name] ==
               rules(~S'''
               defmodule A do
                 use ExUnit.Case
                 test "x", do: File.mkdir_p!("/tmp/kit_host_#{System.unique_integer()}")
               end
               ''')

      assert [:scratch_name] ==
               rules(~S'''
               defmodule A do
                 use ExUnit.Case
                 test "x", do: Path.join(System.tmp_dir!(), "x-#{System.unique_integer([:positive])}.jsonl")
               end
               ''')

      assert [:scratch_name] ==
               rules(~S'''
               defmodule A do
                 use ExUnit.Case
                 test "x", do: File.write!("/tmp/fixed", "")
               end
               ''')

      # the sanctioned form, and a unique integer that is not a path
      assert [] ==
               rules(~S'''
               defmodule A do
                 use ExUnit.Case
                 test "x" do
                   dir = Harness.TestTmp.dir("x")
                   key = "k-#{System.unique_integer([:positive])}"
                 end
               end
               ''')
    end

    test "a config key nothing reads , and one that is read, by name or through __MODULE__" do
      config = """
      import Config
      config :harness, Oban, testing: :manual
      config :harness, :oban, testing: :manual
      config :harness, Mod.Read, a: 1
      config :harness, :flag, true
      config :harness, one: 1, two: 2
      config :harness, Mod.Piped, b: 1
      """

      lib = """
      defmodule Mod.Read do
        def a, do: Application.get_env(:harness, __MODULE__, [])
      end

      defmodule Other do
        def oban, do: Application.get_env(:harness, :oban)
        def flag, do: Application.compile_env(:harness, [:flag, :nested], false)
        def two, do: Application.fetch_env!(:harness, :two)
        def piped, do: :harness |> Application.get_env(Mod.Piped, [])
      end
      """

      keys = SuiteScan.config_keys(config, "config.exs")
      reads = SuiteScan.read_keys([{lib, "lib.ex"}])

      assert Enum.sort(Enum.map(SuiteScan.inert_keys(keys, reads), &elem(&1, 0))) == [Oban, :one]
    end
  end

  describe "the suite as it stands" do
    test "holds every hygiene rule (env peeks, async env mutation, tmp_dir, scratch names)" do
      violations =
        for file <- SuiteScan.suite_files(@root),
            v <- SuiteScan.scan_test_source(File.read!(file), Path.relative_to(file, @root)),
            do: v

      assert violations == [], report(violations)
    end

    test "no config key is inert: every `config :harness` key is read by lib/" do
      keys =
        Path.wildcard(Path.join(@root, "config/*.exs"))
        |> Enum.sort()
        |> Enum.reduce(%{}, fn file, acc ->
          Map.merge(acc, SuiteScan.config_keys(File.read!(file), Path.relative_to(file, @root)))
        end)

      assert map_size(keys) > 10,
             "the config scan found #{map_size(keys)} keys: the scanner is not scanning"

      reads =
        Path.wildcard(Path.join(@root, "lib/**/*.ex"))
        |> Enum.map(&{File.read!(&1), Path.relative_to(&1, @root)})
        |> SuiteScan.read_keys()

      assert MapSet.member?(reads, :oban),
             "the read scan did not see application.ex's `Application.get_env(:harness, :oban)`"

      # No allowance list: the one inert key the lint ever found (`config :harness, Oban`, a dead
      # lifeline/pruner block) is wired into `:oban`, so any inert key is a failure.
      inert = SuiteScan.inert_keys(keys, reads)

      assert inert == [],
             "config keys nothing in lib/ reads (an inert key looks like configuration and does nothing):\n" <>
               Enum.map_join(inert, "\n", fn {key, {file, line}} ->
                 "  #{inspect(key)} (#{file}:#{line})"
               end)
    end
  end

  defp report(violations) do
    "the suite breaks its own hygiene rules (see Harness.Lint.SuiteScan):\n" <>
      Enum.map_join(violations, "\n", fn v ->
        "  [#{v.rule}] #{v.file}:#{v.line}: #{v.message}"
      end)
  end
end
