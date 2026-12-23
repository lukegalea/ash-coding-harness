defmodule Harness.Action.CatalogTest do
  @moduledoc """
  The command catalog's declarations: validation teaches the
  contract (bad values refused, allowed values named), the composer is
  pure (same intent => same string), policy is carried as types
  (force-push unrepresentable; destructive verbs gated by the mission
  scope), and the census projection reads the corpora's shell commands.
  """

  use ExUnit.Case, async: true

  alias Harness.Action.Catalog

  # -- the declarations --------------------------------------------------------

  test "the initial verb set is declared" do
    assert Enum.sort(Catalog.verbs()) == [
             "fs.grep",
             "fs.ls",
             "fs.rm",
             "git.clean",
             "git.commit",
             "git.diff",
             "git.log",
             "git.push",
             "git.status",
             "mix.codegen",
             "mix.compile",
             "mix.eval",
             "mix.format",
             "mix.migrate",
             "mix.test",
             "port.act",
             "port.read"
           ]

    # Every verb carries the general contract's fields.
    for name <- Catalog.verbs() do
      {:ok, decl} = Catalog.fetch(name)
      assert decl.kind in [:observation, :effect]
      assert decl.lane in [:routine, :reserved]
      assert decl.cwd in [:root, :app]
      assert is_map(decl.args) and decl.args != %{}
      assert is_boolean(decl.idempotent)
      assert is_map(decl.exit_meanings)
    end
  end

  test "the effect classes match the census's read/write split" do
    assert Catalog.effect_class("git.status") == :observation
    assert Catalog.effect_class("git.diff") == :observation
    assert Catalog.effect_class("git.log") == :observation
    assert Catalog.effect_class("fs.ls") == :observation
    assert Catalog.effect_class("fs.grep") == :observation
    assert Catalog.effect_class("git.clean") == :effect
    assert Catalog.effect_class("git.commit") == :effect
    assert Catalog.effect_class("git.push") == :effect
    assert Catalog.effect_class("mix.format") == :effect
    assert Catalog.effect_class("mix.codegen") == :effect
    assert Catalog.effect_class("mix.eval") == :effect
    assert Catalog.effect_class("mix.test") == :effect
    assert Catalog.effect_class("mix.migrate") == :effect
    assert Catalog.effect_class("fs.rm") == :effect
  end

  # -- the census's gap verbs: migrate (env as a declared value) and rm ---------

  test "mix.migrate's env is a two-value enum, composed as the prefix the shell path refused" do
    {:ok, decl} = Catalog.fetch("mix.migrate")

    {:error, message} = Catalog.validate(decl, %{"env" => "prod"})
    assert message =~ "must be one of: dev, test"

    {:ok, clean} = Catalog.validate(decl, %{"env" => "test"})
    assert {:ok, "MIX_ENV=test mix ecto.migrate"} = Catalog.compose(decl, clean)

    {:ok, none} = Catalog.validate(decl, %{})
    assert {:ok, "mix ecto.migrate"} = Catalog.compose(decl, none)
  end

  test "split_env hands the composer's NAME=value words to the environment, not the shell" do
    assert {[{"MIX_ENV", "test"}], "mix ecto.migrate"} =
             Catalog.split_env("MIX_ENV=test mix ecto.migrate")

    assert {[], "git status --short"} = Catalog.split_env("git status --short")
    # A value-looking word after the command is an argument, not an environment entry.
    assert {[], "grep A=1 f.txt"} = Catalog.split_env("grep A=1 f.txt")
  end

  test "fs.rm names literal files: trees, state and flags are unrepresentable" do
    {:ok, decl} = Catalog.fetch("fs.rm")

    assert {:ok, clean} = Catalog.validate(decl, %{"paths" => ["harness/test/tmp_a_test.exs"]})
    assert {:ok, "rm harness/test/tmp_a_test.exs"} = Catalog.compose(decl, clean)

    assert {:error, "fs.rm takes no \"recursive\"" <> _} =
             Catalog.validate(decl, %{"paths" => ["a"], "recursive" => true})

    for bad <- [".git/HEAD", ".harness/shell/cwd", "harness/.git/config", "."] do
      assert {:error, message} = Catalog.validate(decl, %{"paths" => [bad]}), bad
      assert message =~ "not deletable", bad
    end

    assert {:error, message} = Catalog.validate(decl, %{"paths" => ["harness/test/*_test.exs"]})
    assert message =~ "no globs"

    # A name that could read as a flag is separated.
    {:ok, dashed} = Catalog.validate(decl, %{"paths" => ["-rf"]})
    assert {:ok, "rm -- -rf"} = Catalog.compose(decl, dashed)
  end

  test "fs.rm is gated by the mission's write scope" do
    {:ok, decl} = Catalog.fetch("fs.rm")
    {:ok, inside} = Catalog.validate(decl, %{"paths" => ["harness/test/x_test.exs"]})
    {:ok, outside} = Catalog.validate(decl, %{"paths" => ["README.md"]})
    scope = ["harness/**"]

    assert :ok = Catalog.authorize(decl, inside, scope)
    assert {:error, message} = Catalog.authorize(decl, outside, scope)
    assert message =~ "README.md"
    assert :ok = Catalog.authorize(decl, outside, nil)
  end

  test "the census's migrate and rm shapes project; cd is obviated, not declared" do
    assert {:ok, "mix.migrate", %{"env" => "test"}} =
             Catalog.from_command("MIX_ENV=test mix ecto.migrate", ".")

    assert {:ok, "mix.migrate", %{}} = Catalog.from_command("mix ecto.migrate", "harness")

    assert {:ok, "fs.rm", %{"paths" => ["harness/test/tmp.exs"]}} =
             Catalog.from_command("rm test/tmp.exs", "harness")

    assert {:ok, "fs.rm", %{"paths" => ["a.txt", "b.txt"]}} =
             Catalog.from_command("rm a.txt b.txt", ".")

    # Flags, an unknown env, a tree: not rm / not migrate here.
    assert :error = Catalog.from_command("rm -rf test", ".")
    assert :error = Catalog.from_command("rm -f a.txt", ".")
    assert :error = Catalog.from_command("MIX_ENV=prod mix ecto.migrate", ".")
    assert :error = Catalog.from_command("rm .git/HEAD", ".")

    assert Catalog.obviated?("cd harness")
    assert Catalog.obviated?("cd ..")
    refute Catalog.obviated?("cd harness && mix test")
    refute Catalog.obviated?("cd")
    refute Catalog.obviated?("ls harness")
    assert :error = Catalog.from_command("cd harness", ".")
  end

  test "fetching an unknown verb names the verbs that exist" do
    {:error, message} = Catalog.fetch("git.rebase")

    assert message =~ "unknown verb \"git.rebase\""
    assert message =~ "git.status"
    assert message =~ "raw shell fallback"
  end

  # -- validation teaches the contract ----------------------------------------

  test "an allowed-value violation names the allowed values" do
    {:ok, decl} = Catalog.fetch("git.status")

    {:error, message} = Catalog.validate(decl, %{"mode" => "--porcelain"})
    assert message =~ "must be one of: short, porcelain"
    assert message =~ "without dashes"
  end

  test "an unknown field names the verb's fields" do
    {:ok, decl} = Catalog.fetch("git.status")

    {:error, message} = Catalog.validate(decl, %{"force" => true})
    assert message =~ ~s(git.status takes no "force")
    assert message =~ "mode"
  end

  test "a missing required field is refused with the field's doc" do
    {:ok, decl} = Catalog.fetch("git.clean")

    {:error, message} = Catalog.validate(decl, %{})
    assert message =~ "git.clean needs \"paths\""
  end

  test "a wrong type is refused, naming the type" do
    {:ok, decl} = Catalog.fetch("git.log")

    {:error, message} = Catalog.validate(decl, %{"count" => "eight"})
    assert message =~ "must be an integer"

    {:error, message} = Catalog.validate(decl, %{"count" => 1_000})
    assert message =~ "between 1 and 100"

    {:ok, decl} = Catalog.fetch("fs.grep")

    {:error, message} = Catalog.validate(decl, %{"pattern" => "x", "paths" => "lib/x.ex"})
    assert message =~ "must be a list of path strings"
  end

  test "paths are workspace-root-relative: absolute, .. and globs refused" do
    {:ok, decl} = Catalog.fetch("fs.grep")
    base = %{"pattern" => "x", "paths" => ["harness/lib"]}

    for bad <- [["/etc/passwd"], ["../outside"], ["a/../b"], ["config/*.exs"]] do
      {:error, message} = Catalog.validate(decl, %{base | "paths" => bad})
      assert message =~ "no" or message =~ "workspace-root-relative"
    end

    assert {:ok, _} = Catalog.validate(decl, base)
  end

  test "mix verbs take harness/-rooted paths, named as such" do
    {:ok, decl} = Catalog.fetch("mix.format")

    {:error, message} = Catalog.validate(decl, %{"paths" => ["lib/harness/note.ex"]})
    assert message =~ "under harness/"

    assert {:ok, _} = Catalog.validate(decl, %{"paths" => ["harness/lib/harness/note.ex"]})
  end

  test "the optional :line suffix is accepted, a malformed one refused" do
    {:ok, test_decl} = Catalog.fetch("mix.test")

    assert {:ok, _} =
             Catalog.validate(test_decl, %{"target" => "harness/test/harness/note_test.exs:12"})

    # The list-path args carry the same rule.
    {:ok, fmt_decl} = Catalog.fetch("mix.format")

    assert {:ok, _} = Catalog.validate(fmt_decl, %{"paths" => ["harness/test/x.exs:12"]})

    {:error, message} = Catalog.validate(fmt_decl, %{"paths" => ["harness/test/x.exs:twelve"]})
    assert message =~ ":<digits>"
  end

  # -- policy as types ---------------------------------------------------------

  test "force-push is unrepresentable in git.push's shape" do
    {:ok, decl} = Catalog.fetch("git.push")

    # The verb has no force field to set.
    {:error, message} = Catalog.validate(decl, %{"refspec" => "main", "force" => true})
    assert message =~ "takes no \"force\""

    # The refspec grammar admits a plain branch name only.
    for form <- ["+main", "--force", "-f", "main:other", ":main", "main!"] do
      {:error, message} = Catalog.validate(decl, %{"refspec" => form})
      assert message =~ "unrepresentable", "#{form} must be refused: #{message}"
    end

    assert {:ok, _} = Catalog.validate(decl, %{"refspec" => "main"})
    assert {:ok, _} = Catalog.validate(decl, %{"refspec" => "feature/catalog"})
  end

  test "the reserved lane is never auto-approved, with or without a mission scope" do
    {:ok, decl} = Catalog.fetch("git.push")
    assert decl.lane == :reserved

    for scope <- [nil, ["harness/**"]] do
      {:ok, clean} = Catalog.validate(decl, %{"refspec" => "main"})
      {:error, message} = Catalog.authorize(decl, clean, scope)
      assert message =~ "reserved lane"
      assert message =~ "person gate"
    end
  end

  test "the mission's write scope gates the effect verbs' paths, not the observations" do
    {:ok, clean} =
      Catalog.validate("git.clean" |> Catalog.fetch() |> elem(1), %{
        "paths" => ["harness/test/tmp.exs", "notes/scratch.txt"]
      })

    scope = ["harness/**"]

    {:error, message} = Catalog.authorize(Catalog.fetch("git.clean") |> elem(1), clean, scope)
    assert message =~ "notes/scratch.txt"
    assert message =~ "outside the mission's write scope"

    {:ok, inside} =
      Catalog.validate(Catalog.fetch("git.clean") |> elem(1), %{
        "paths" => ["harness/test/tmp.exs"]
      })

    assert :ok = Catalog.authorize(Catalog.fetch("git.clean") |> elem(1), inside, scope)

    # Observations run free under the same scope.
    {:ok, obs} =
      Catalog.validate(Catalog.fetch("git.status") |> elem(1), %{})

    assert :ok = Catalog.authorize(Catalog.fetch("git.status") |> elem(1), obs, scope)
  end

  test "an effect verb with no mission keeps the workspace as its scope" do
    {:ok, clean} =
      Catalog.validate(Catalog.fetch("git.clean") |> elem(1), %{"paths" => ["notes/x.txt"]})

    assert :ok = Catalog.authorize(Catalog.fetch("git.clean") |> elem(1), clean, nil)
  end

  test "running a test changes no file, so no scope limits it" do
    {:ok, decl} = Catalog.fetch("mix.test")
    {:ok, clean} = Catalog.validate(decl, %{"target" => "test/a_test.exs"})

    for scope <- [nil, [], ["harness/lib/**"]],
        do: assert(:ok = Catalog.authorize(decl, clean, scope))
  end

  # -- the pure composer -------------------------------------------------------

  test "the same intent composes the same string, in any key order" do
    {:ok, decl} = Catalog.fetch("fs.grep")

    a = %{
      "pattern" => "upsert_fields",
      "paths" => ["harness/lib"],
      "recursive" => true,
      "line_numbers" => true
    }

    b = %{
      "line_numbers" => true,
      "recursive" => true,
      "paths" => ["harness/lib"],
      "pattern" => "upsert_fields"
    }

    {:ok, ca} = Catalog.compose(decl, Catalog.validate(decl, a) |> elem(1))
    {:ok, cb} = Catalog.compose(decl, Catalog.validate(decl, b) |> elem(1))
    assert ca == cb
    assert ca == "grep -r -n upsert_fields harness/lib"

    # And again: pure, not stateful.
    {:ok, ca2} = Catalog.compose(decl, Catalog.validate(decl, a) |> elem(1))
    assert ca2 == ca
  end

  test "the composition survives the JSON round trip" do
    {:ok, decl} = Catalog.fetch("mix.format")

    params = %{"paths" => ["harness/lib/harness/note.ex"], "check" => true}
    {:ok, clean} = Catalog.validate(decl, params)
    {:ok, command} = Catalog.compose(decl, clean)

    round_tripped = command |> Jason.encode!() |> Jason.decode!()
    assert round_tripped == command
  end

  test "tokens needing quoting are shell-quoted so the kit re-splits to the same argv" do
    nasty = [
      {"mix.eval", %{"code" => "IO.puts(\"hi | there\")"}},
      {"mix.eval", %{"code" => "x = 'a'; String.upcase(x)"}},
      {"fs.grep", %{"pattern" => "a b|c", "paths" => ["harness/lib/harness/note.ex"]}},
      {"git.commit", %{"message" => "fix: the \"thing\" 'twice'"}}
    ]

    for {verb, params} <- nasty do
      {:ok, decl} = Catalog.fetch(verb)
      {:ok, clean} = Catalog.validate(decl, params)
      {:ok, command} = Catalog.compose(decl, clean)

      # The kit re-splits the composed string with OptionParser.split; the
      # composed command must carry exactly the intended tokens.
      assert OptionParser.split(command) == catalog_argv(decl.name, clean),
             "#{command} must re-split to the declared argv"
    end
  end

  defp catalog_argv("mix.eval", clean) do
    base = ["mix", "run"] ++ ((clean["no_start"] && ["--no-start"]) || [])
    base ++ ["-e", clean["code"]]
  end

  defp catalog_argv("fs.grep", clean) do
    ["grep"] ++
      Enum.flat_map(
        [{"recursive", "-r"}, {"line_numbers", "-n"}, {"count", "-c"}],
        fn {k, flag} -> (clean[k] && [flag]) || [] end
      ) ++
      Enum.flat_map(
        (clean["after_context"] && ["-A", Integer.to_string(clean["after_context"])]) || [],
        &[&1]
      ) ++ [clean["pattern"]] ++ clean["paths"]
  end

  defp catalog_argv("git.commit", clean) do
    ["git", "commit"] ++
      ((clean["all"] && ["-a"]) || []) ++
      ["-m", clean["message"]] ++
      ((is_list(clean["paths"]) && clean["paths"] != [] && ["--" | clean["paths"]]) || [])
  end

  # -- the census projection ---------------------------------------------------

  test "the census's dominant shells project onto the catalog" do
    assert {:ok, "git.status", %{"mode" => "short"}} =
             Catalog.from_command("git status --short", ".")

    assert {:ok, "mix.format", %{"paths" => ["harness/lib/harness/note.ex"], "check" => true}} =
             Catalog.from_command("mix format --check-formatted lib/harness/note.ex", "harness")

    assert {:ok, "fs.ls", %{}} = Catalog.from_command("ls", "harness")

    assert {:ok, "fs.ls", %{"path" => "harness/test"}} =
             Catalog.from_command("ls test", "harness")

    assert {:ok, "fs.grep", params} =
             Catalog.from_command("grep -rn \"upsert_fields\" deps/ash/lib", "harness")

    assert params["paths"] == ["harness/deps/ash/lib"]
    assert params["recursive"] and params["line_numbers"]

    assert {:ok, "git.log", %{"count" => 8, "paths" => ["harness/lib/harness/bench/suite.ex"]}} =
             Catalog.from_command("git log --oneline -8 -- lib/harness/bench/suite.ex", "harness")

    assert {:ok, "git.clean", %{"paths" => ["harness/test/tmp.exs"]}} =
             Catalog.from_command("git clean -f -- test/tmp.exs", "harness")

    assert {:ok, "mix.codegen", %{"name" => "add_note_key", "yes" => true}} =
             Catalog.from_command("mix ash.codegen add_note_key --yes", "harness")

    assert {:ok, "mix.test", %{"target" => "harness/test/harness/note_test.exs", "seed" => 0}} =
             Catalog.from_command("mix test test/harness/note_test.exs --seed 0", "harness")

    assert {:ok, "mix.eval", %{"code" => code, "no_start" => true}} =
             Catalog.from_command("mix run --no-start -e 'IO.inspect(1)'", "harness")

    assert code == "IO.inspect(1)"
  end

  test "combined short flags and attached -A project" do
    assert {:ok, "fs.grep", params} =
             Catalog.from_command("grep -rn -A4 \"identity :\" deps/ash/lib", "harness")

    assert params["after_context"] == 4

    assert {:ok, "fs.grep", params} = Catalog.from_command("grep -c pinned x.json", "harness")
    assert params["count"]
    refute params["recursive"]
  end

  test "shapes outside the catalog are :error (gap signals, not failures)" do
    for {cmd, cwd} <- [
          {"MIX_ENV=prod mix ecto.migrate", "harness"},
          {"rm -rf test/tmp", "harness"},
          # search-then-delete: the path is the unknown, so the typed form is glob + fs.rm
          {"find test -name tmp.exs -delete", "harness"},
          {"git checkout -- lib/x.ex", "harness"},
          {"sed -n 15,45p README.md", "harness"},
          {"cd harness", "."},
          {"grep -rn \"x\" config/*.exs", "harness"},
          {"mix run", "harness"}
        ] do
      assert :error = Catalog.from_command(cmd, cwd), "#{cmd} must stay outside the catalog"
    end
  end

  test "the projection round-trips: composing the projected params re-splits to the same argv" do
    cases = [
      {"git status --short", "."},
      {"git diff --stat", "."},
      {"git diff -- harness/lib/harness/note.ex", "."},
      {"git log --oneline -5 -- harness/test/harness/x_test.exs", "."},
      {"ls harness/priv/repo/migrations", "."},
      {"grep -rn -A12 \"def owner_actor\" harness/lib/harness/execution/identity.ex", "."},
      {"mix format --check-formatted lib/harness/note.ex test/harness/note_test.exs", "harness"},
      {"mix ash.codegen add_pinned_to_notes", "harness"},
      {"MIX_ENV=test mix ecto.migrate", "harness"},
      {"mix ecto.migrate", "harness"},
      {"rm harness/test/tmp_a_test.exs harness/test/tmp_b_test.exs", "."},
      {"mix test test/harness/note_test.exs:75 --seed 0", "harness"}
    ]

    for {cmd, cwd} <- cases do
      assert {:ok, verb, params} = Catalog.from_command(cmd, cwd)
      {:ok, decl} = Catalog.fetch(verb)
      {:ok, clean} = Catalog.validate(decl, params)
      {:ok, composed} = Catalog.compose(decl, clean)

      assert normalize(OptionParser.split(composed)) == normalize(OptionParser.split(cmd)),
             "compose(from_command(#{inspect(cmd)})) must re-split to the same argv (modulo " <>
               "short-flag clustering); got #{composed}"
    end
  end

  # -- the port verbs --------------------------------------------------------

  test "port.read composes the verb, its positionals and the params last" do
    {:ok, decl} = Catalog.fetch("port.read")

    {:ok, clean} =
      Catalog.validate(decl, %{
        "verb" => "ask",
        "positional" => ["CQ-1.01"],
        "params" => ~s({"as_of": "2030-01-01"})
      })

    {:ok, composed} = Catalog.compose(decl, clean)
    assert composed == ~s(bin/p2p ask CQ-1.01 '{"as_of": "2030-01-01"}')
  end

  test "port.read audits with flag positionals" do
    {:ok, decl} = Catalog.fetch("port.read")

    {:ok, clean} =
      Catalog.validate(decl, %{
        "verb" => "audit",
        "positional" => ["--subject", "https://p2p.invalid/item/D1_00010"]
      })

    {:ok, composed} = Catalog.compose(decl, clean)
    assert composed == "bin/p2p audit --subject https://p2p.invalid/item/D1_00010"
  end

  test "port.read refuses a verb outside the contract's read set" do
    {:ok, decl} = Catalog.fetch("port.read")

    {:error, message} = Catalog.validate(decl, %{"verb" => "approve"})
    assert message =~ "must be one of: ask, audit, explain, show"
  end

  test "port params must be one serialised JSON object" do
    {:ok, decl} = Catalog.fetch("port.act")

    assert {:ok, _} =
             Catalog.validate(decl, %{"verb" => "import", "params" => ~s({"slice": "s1"})})

    {:error, message} = Catalog.validate(decl, %{"verb" => "import", "params" => "not json"})
    assert message =~ "one JSON object"
  end

  test "port.act is an effect verb at the root; port.read an observation" do
    {:ok, read} = Catalog.fetch("port.read")
    {:ok, act} = Catalog.fetch("port.act")

    assert read.kind == :observation and read.cwd == :root
    assert act.kind == :effect and act.cwd == :root
    assert Catalog.effect_class(act) == :effect
  end

  # Combined short flags ("-rn") and their expansion ("-r -n") are the same
  # argv to every tool involved; the composer emits the canonical separated
  # form and the census's clusters normalize onto it.
  defp normalize(argv) when is_list(argv) do
    Enum.flat_map(argv, fn
      "-" <> letters when letters != "" -> normalize(letters)
      token -> [token]
    end)
  end

  defp normalize(letters) do
    if Regex.match?(~r/\A[a-z]+\z/, letters) do
      Enum.map(String.graphemes(letters), &("-" <> &1))
    else
      ["-" <> letters]
    end
  end
end
